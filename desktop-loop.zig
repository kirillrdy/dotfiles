//! The desktop's event loop, built on Zig's `std.Io` interface: timeouts, idle
//! callbacks, socket watches, Unix signals, cancellation, and background tasks,
//! dispatched serially on the thread/fiber that calls `iteration`.
//!
//! All blocking waits, sleeps, concurrency, and synchronization go through
//! `std.Io` (`Condition`, `Mutex`, `Event`, `Clock`, `Future`, `File`, and
//! `Operation.NetReceive`) so any `std.Io` backend (`Threaded`, `Evented`/
//! `Uring`, or a custom event loop) can be plugged in.
const std = @import("std");
const linux = std.os.linux;

pub const IN: u32 = 1;
pub const PRI: u32 = 2;
pub const OUT: u32 = 4;
pub const ERR: u32 = 8;
pub const HUP: u32 = 16;
pub const NVAL: u32 = 32;
pub const SIGINT: u6 = 2;
pub const SIGTERM: u6 = 15;

/// A registered callback with its context erased; returns whether to keep the source.
const Thunk = *const fn (data: ?*anyopaque, fd: c_int, conditions: u32) bool;

const FdWatcher = struct {
    id: u32,
    io: std.Io,
    fd: c_int,
    resume_event: std.Io.Event = .unset,
    future: ?std.Io.Future(void) = null,

    fn run(w: *FdWatcher) void {
        while (true) {
            var msgs = [_]std.Io.net.IncomingMessage{.init};
            var peek_buf: [1]u8 = undefined;
            const op = w.io.operate(.{ .net_receive = .{
                .socket_handle = w.fd,
                .message_buffer = &msgs,
                .data_buffer = &peek_buf,
                .flags = .{ .peek = true },
            } }) catch |err| switch (err) {
                error.Canceled => return,
            };
            const opt_err, const count = op.net_receive;
            const conditions: u32 = if (opt_err != null)
                ERR | HUP
            else if (count == 0 or msgs[0].data.len == 0)
                HUP
            else
                IN;
            w.resume_event.reset();
            enqueueReady(w.io, w.id, conditions);
            w.resume_event.wait(w.io) catch return;
        }
    }

    fn stopAndDestroy(w: *FdWatcher, io: std.Io) void {
        if (w.future) |*f| f.cancel(io);
        allocator.destroy(w);
    }
};

const Source = struct {
    id: u32,
    kind: union(enum) {
        timeout: struct { interval: std.Io.Duration, deadline: std.Io.Timestamp },
        idle,
        fd: struct { fd: c_int, watcher: *FdWatcher },
        signal: u6,
    },
    callback: Thunk,
    data: ?*anyopaque,
    removed: bool = false,
    in_call: bool = false,
};

/// Converts a context (a pointer, or `{}` for none) to and from the loop's untyped slot.
fn toData(context: anytype) ?*anyopaque {
    return switch (@typeInfo(@TypeOf(context))) {
        .void => null,
        .optional => if (context) |value| @ptrCast(@constCast(value)) else null,
        else => @ptrCast(@constCast(context)),
    };
}
fn fromData(comptime Context: type, data: ?*anyopaque) Context {
    return switch (@typeInfo(Context)) {
        .void => {},
        .optional => @ptrCast(@alignCast(data)),
        else => @ptrCast(@alignCast(data.?)),
    };
}

/// Adapts `callback(context) bool` to the loop's thunk.
fn plain(comptime Context: type, comptime callback: anytype) Thunk {
    return &struct {
        fn call(data: ?*anyopaque, _: c_int, _: u32) bool {
            return callback(fromData(Context, data));
        }
    }.call;
}

const allocator = std.heap.smp_allocator;

var mutex: std.Io.Mutex = .init;
var cond: std.Io.Condition = .init;
var sources: std.ArrayList(*Source) = .empty;
var ready_queue: std.ArrayList(Ready) = .empty;
var next_id: u32 = 1;

var signal_pending: [65]bool = @splat(false);
var signal_refs: [65]u32 = @splat(0);
var signal_total: u32 = 0;
var signal_pipe: [2]linux.fd_t = .{ -1, -1 };
var signal_write_fd: std.atomic.Value(i32) = .init(-1);
var signal_future: ?std.Io.Future(void) = null;
var signal_io: ?std.Io = null;

fn enqueueReady(io: std.Io, id: u32, conditions: u32) void {
    mutex.lockUncancelable(io);
    ready_queue.append(allocator, .{ .id = id, .conditions = conditions }) catch {};
    cond.signal(io);
    mutex.unlock(io);
}

fn add(io: std.Io, source: Source) u32 {
    const owned = allocator.create(Source) catch @panic("out of memory");
    mutex.lockUncancelable(io);
    owned.* = source;
    owned.id = next_id;
    next_id +%= 1;
    if (next_id == 0) next_id = 1;
    sources.append(allocator, owned) catch @panic("out of memory");
    cond.signal(io);
    mutex.unlock(io);
    return owned.id;
}

/// Calls `callback(context)` every `ms` milliseconds until it returns false.
pub fn timeout(io: std.Io, ms: u32, context: anytype, comptime callback: anytype) u32 {
    const interval = std.Io.Duration.fromMilliseconds(@intCast(ms));
    const deadline = std.Io.Clock.awake.now(io).addDuration(interval);
    return add(io, .{ .id = 0, .kind = .{ .timeout = .{ .interval = interval, .deadline = deadline } }, .callback = plain(@TypeOf(context), callback), .data = toData(context) });
}

pub fn timeoutSeconds(io: std.Io, seconds: u32, context: anytype, comptime callback: anytype) u32 {
    return timeout(io, seconds *| 1000, context, callback);
}

/// Calls `callback(context)` whenever nothing else is ready, until it returns false.
pub fn idle(io: std.Io, context: anytype, comptime callback: anytype) u32 {
    return add(io, .{ .id = 0, .kind = .idle, .callback = plain(@TypeOf(context), callback), .data = toData(context) });
}

/// Calls `callback(context, fd, conditions)` when blocking socket `fd` becomes
/// readable, or reports an error or hangup, until it returns false.
pub fn watch(io: std.Io, fd: c_int, _: u32, context: anytype, comptime callback: anytype) u32 {
    const Context = @TypeOf(context);
    const thunk = &struct {
        fn call(data: ?*anyopaque, descriptor: c_int, conditions: u32) bool {
            return callback(fromData(Context, data), descriptor, conditions);
        }
    }.call;
    const watcher = allocator.create(FdWatcher) catch @panic("out of memory");
    const owned = allocator.create(Source) catch @panic("out of memory");
    mutex.lockUncancelable(io);
    const id = next_id;
    next_id +%= 1;
    if (next_id == 0) next_id = 1;
    watcher.* = .{ .id = id, .io = io, .fd = fd };
    owned.* = .{ .id = id, .kind = .{ .fd = .{ .fd = fd, .watcher = watcher } }, .callback = thunk, .data = toData(context) };
    sources.append(allocator, owned) catch @panic("out of memory");
    watcher.future = io.concurrent(FdWatcher.run, .{watcher}) catch @panic("std.Io concurrency unavailable");
    cond.signal(io);
    mutex.unlock(io);
    return id;
}

fn signalReader(io: std.Io, read_fd: linux.fd_t) void {
    const file: std.Io.File = .{ .handle = read_fd, .flags = .{ .nonblocking = false } };
    var buf: [16]u8 = undefined;
    while (true) {
        var bufs = [_][]u8{&buf};
        const op = io.operate(.{ .file_read_streaming = .{ .file = file, .data = &bufs } }) catch |err| switch (err) {
            error.Canceled => return,
        };
        const n = op.file_read_streaming catch return;
        if (n == 0) return;
        mutex.lockUncancelable(io);
        for (buf[0..n]) |sig| {
            if (sig < signal_pending.len) signal_pending[sig] = true;
        }
        cond.signal(io);
        mutex.unlock(io);
    }
}

/// Calls `callback(context)` on the loop after the process receives `signum`.
pub fn signal(io: std.Io, signum: u6, context: anytype, comptime callback: anytype) u32 {
    mutex.lockUncancelable(io);
    signal_refs[signum] += 1;
    signal_total += 1;
    const first_for_sig = signal_refs[signum] == 1;
    const start_reader = signal_total == 1;
    if (start_reader) {
        var pipe: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) == .SUCCESS) {
            const flags = linux.fcntl(pipe[1], linux.F.GETFL, 0);
            _ = linux.fcntl(pipe[1], linux.F.SETFL, flags | @as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
            signal_pipe = pipe;
            signal_write_fd.store(pipe[1], .release);
            signal_io = io;
            signal_future = io.concurrent(signalReader, .{ io, pipe[0] }) catch null;
        }
    }
    mutex.unlock(io);
    if (first_for_sig) {
        var action: linux.Sigaction = .{ .handler = .{ .handler = &caught }, .mask = linux.sigemptyset(), .flags = linux.SA.RESTART | linux.SA.NOCLDSTOP };
        _ = linux.sigaction(@fromBackingInt(@intCast(signum)), &action, null);
    }
    return add(io, .{ .id = 0, .kind = .{ .signal = signum }, .callback = plain(@TypeOf(context), callback), .data = toData(context) });
}

fn caught(sig: linux.SIG) callconv(.c) void {
    const fd = signal_write_fd.load(.acquire);
    if (fd >= 0) {
        const byte: u8 = @intCast(@backingInt(sig));
        _ = linux.write(fd, std.mem.asBytes(&byte), 1);
    }
}

const SignalCleanup = struct {
    restore: ?u6 = null,
    future: ?std.Io.Future(void) = null,
    io: ?std.Io = null,
    pipe: [2]linux.fd_t = .{ -1, -1 },

    fn finish(self: *SignalCleanup) void {
        if (self.restore) |signum| restoreSignal(signum);
        if (self.future) |*f| f.cancel(self.io.?);
        if (self.pipe[0] >= 0) _ = linux.close(self.pipe[0]);
        if (self.pipe[1] >= 0) _ = linux.close(self.pipe[1]);
    }
};

/// Drops a signal watch reference under `mutex`; returns cleanup to perform unlocked.
fn releaseSignalLocked(signum: u6) SignalCleanup {
    var cleanup: SignalCleanup = .{};
    signal_refs[signum] -= 1;
    signal_total -= 1;
    if (signal_refs[signum] == 0) cleanup.restore = signum;
    if (signal_total == 0) {
        signal_write_fd.store(-1, .release);
        cleanup.future = signal_future;
        cleanup.io = signal_io;
        cleanup.pipe = signal_pipe;
        signal_future = null;
        signal_io = null;
        signal_pipe = .{ -1, -1 };
    }
    return cleanup;
}

fn restoreSignal(signum: u6) void {
    var action: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(@fromBackingInt(@intCast(signum)), &action, null);
}

/// Removes a source; returns whether it existed. Safe from inside its own callback.
pub fn remove(io: std.Io, id: u32) bool {
    mutex.lockUncancelable(io);
    const index = for (sources.items, 0..) |source, i| {
        if (source.id == id and !source.removed) break i;
    } else {
        mutex.unlock(io);
        return false;
    };
    const source = sources.items[index];
    source.removed = true;
    var sig_cleanup = if (source.kind == .signal) releaseSignalLocked(source.kind.signal) else SignalCleanup{};
    var watcher: ?*FdWatcher = null;
    var destroy_source = false;
    if (!source.in_call) {
        _ = sources.swapRemove(index);
        if (source.kind == .fd) watcher = source.kind.fd.watcher;
        destroy_source = true;
    }
    cond.signal(io);
    mutex.unlock(io);
    sig_cleanup.finish();
    if (watcher) |w| w.stopAndDestroy(io);
    if (destroy_source) allocator.destroy(source);
    return true;
}

const Ready = struct { id: u32, conditions: u32 = 0 };

fn collectReadyLocked(now: std.Io.Timestamp, ready: *std.ArrayList(Ready)) void {
    if (ready_queue.items.len > 0) {
        ready.appendSlice(allocator, ready_queue.items) catch {};
        ready_queue.clearRetainingCapacity();
    }
    var fired: [65]bool = @splat(false);
    for (&fired, 0..) |*flag, signum| {
        flag.* = signal_pending[signum];
        signal_pending[signum] = false;
    }
    for (sources.items) |source| {
        if (source.removed or source.in_call) continue;
        switch (source.kind) {
            .timeout => |value| if (value.deadline.nanoseconds <= now.nanoseconds) ready.append(allocator, .{ .id = source.id }) catch {},
            .signal => |signum| if (fired[signum]) ready.append(allocator, .{ .id = source.id }) catch {},
            else => {},
        }
    }
    // Idle callbacks have the lowest priority.
    if (ready.items.len == 0) for (sources.items) |source| {
        if (source.kind == .idle and !source.removed and !source.in_call) ready.append(allocator, .{ .id = source.id }) catch {};
    };
}

/// Waits for and dispatches ready sources once; returns whether any callback ran.
pub fn iteration(io: std.Io, may_block: bool) bool {
    var ready: std.ArrayList(Ready) = .empty;
    defer ready.deinit(allocator);

    mutex.lockUncancelable(io);
    collectReadyLocked(std.Io.Clock.awake.now(io), &ready);
    if (ready.items.len == 0 and may_block) {
        var earliest: ?std.Io.Timestamp = null;
        for (sources.items) |source| {
            if (source.removed or source.in_call) continue;
            if (source.kind == .timeout) {
                const d = source.kind.timeout.deadline;
                if (earliest == null or d.nanoseconds < earliest.?.nanoseconds) earliest = d;
            }
        }
        if (earliest) |deadline| {
            cond.waitTimeout(io, &mutex, .{ .deadline = .{ .raw = deadline, .clock = .awake } }) catch {};
        } else {
            cond.wait(io, &mutex) catch {};
        }
        collectReadyLocked(std.Io.Clock.awake.now(io), &ready);
    }
    mutex.unlock(io);

    var dispatched = false;
    for (ready.items) |item| {
        if (dispatch(io, item)) dispatched = true;
    }
    return dispatched;
}

fn dispatch(io: std.Io, item: Ready) bool {
    mutex.lockUncancelable(io);
    const source = for (sources.items) |candidate| {
        if (candidate.id == item.id) break candidate;
    } else {
        mutex.unlock(io);
        return false;
    };
    if (source.removed or source.in_call) {
        mutex.unlock(io);
        return false;
    }
    source.in_call = true;
    mutex.unlock(io);

    const keep = source.callback(source.data, if (source.kind == .fd) source.kind.fd.fd else -1, item.conditions);

    mutex.lockUncancelable(io);
    source.in_call = false;
    var sig_cleanup: SignalCleanup = .{};
    var watcher_to_stop: ?*FdWatcher = null;
    var watcher_to_resume: ?*FdWatcher = null;
    var destroy_source = false;
    if (source.removed or !keep) {
        if (!source.removed and source.kind == .signal) sig_cleanup = releaseSignalLocked(source.kind.signal);
        source.removed = true;
        for (sources.items, 0..) |candidate, i| if (candidate == source) {
            _ = sources.swapRemove(i);
            break;
        };
        if (source.kind == .fd) watcher_to_stop = source.kind.fd.watcher;
        destroy_source = true;
    } else switch (source.kind) {
        .timeout => |*t| t.deadline = std.Io.Clock.awake.now(io).addDuration(t.interval),
        .fd => |f| watcher_to_resume = f.watcher,
        else => {},
    }
    mutex.unlock(io);

    sig_cleanup.finish();
    if (watcher_to_resume) |w| w.resume_event.set(io);
    if (watcher_to_stop) |w| w.stopAndDestroy(io);
    if (destroy_source) allocator.destroy(source);
    return true;
}

/// A reference-counted cancellation flag with callbacks: callbacks run on the
/// cancelling thread, and connecting to a cancelled one runs the callback at once.
pub const Cancellable = struct {
    io: std.Io,
    refs: std.atomic.Value(u32) = .init(1),
    cancelled: std.atomic.Value(bool) = .init(false),
    /// Guarded by `handler_mutex`.
    handlers: std.ArrayList(Entry) = .empty,
    /// Run once the last reference goes away; guarded by `handler_mutex`.
    finalizers: std.ArrayList(Entry) = .empty,

    const Entry = struct { id: u64, call: *const fn (?*anyopaque) void, data: ?*anyopaque };

    var handler_mutex: std.Io.Mutex = .init;
    var next_handler: u64 = 1;

    pub fn create(io: std.Io) *Cancellable {
        const self = allocator.create(Cancellable) catch @panic("out of memory");
        self.* = .{ .io = io };
        return self;
    }

    pub fn ref(self: *Cancellable) *Cancellable {
        _ = self.refs.fetchAdd(1, .acq_rel);
        return self;
    }

    pub fn unref(self: *Cancellable) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        for (self.finalizers.items) |entry| entry.call(entry.data);
        self.finalizers.deinit(allocator);
        self.handlers.deinit(allocator);
        allocator.destroy(self);
    }

    pub fn isCancelled(self: *const Cancellable) bool {
        return self.cancelled.load(.acquire);
    }

    pub fn cancel(self: *Cancellable) void {
        if (self.cancelled.swap(true, .acq_rel)) return;
        _ = self.ref();
        defer self.unref();
        handler_mutex.lockUncancelable(self.io);
        const copy = allocator.dupe(Entry, self.handlers.items) catch &.{};
        handler_mutex.unlock(self.io);
        defer allocator.free(copy);
        for (copy) |entry| entry.call(entry.data);
    }

    /// Calls `handler(context)` on cancellation, or now when already
    /// cancelled, in which case 0 is returned.
    pub fn connect(self: *Cancellable, context: anytype, comptime handler: anytype) u64 {
        if (self.isCancelled()) {
            handler(context);
            return 0;
        }
        return self.listen(context, handler);
    }

    /// Calls `handler(context)` on a later cancellation only.
    pub fn listen(self: *Cancellable, context: anytype, comptime handler: anytype) u64 {
        handler_mutex.lockUncancelable(self.io);
        defer handler_mutex.unlock(self.io);
        const id = next_handler;
        next_handler += 1;
        self.handlers.append(allocator, makeEntry(id, context, handler)) catch @panic("out of memory");
        return id;
    }

    pub fn disconnect(self: *Cancellable, id: u64) void {
        if (id == 0) return;
        handler_mutex.lockUncancelable(self.io);
        defer handler_mutex.unlock(self.io);
        for (self.handlers.items, 0..) |item, i| if (item.id == id) {
            _ = self.handlers.orderedRemove(i);
            return;
        };
    }

    /// Calls `callback(context)` when the last reference is released; used by
    /// lifecycle tests to observe that a cancellable is freed.
    pub fn onFinalize(self: *Cancellable, context: anytype, comptime callback: anytype) void {
        handler_mutex.lockUncancelable(self.io);
        defer handler_mutex.unlock(self.io);
        self.finalizers.append(allocator, makeEntry(0, context, callback)) catch @panic("out of memory");
    }

    fn makeEntry(id: u64, context: anytype, comptime callback: anytype) Entry {
        const Context = @TypeOf(context);
        return .{ .id = id, .data = toData(context), .call = &struct {
            fn call(data: ?*anyopaque) void {
                callback(fromData(Context, data));
            }
        }.call };
    }
};

/// Runs `work(context)` concurrently via `std.Io`, then `done(context, result)`
/// on the loop; `done(context)` when `work` returns nothing.
pub fn background(io: std.Io, context: anytype, comptime work: anytype, comptime done: anytype) void {
    const Context = @TypeOf(context);
    const Result = @typeInfo(@TypeOf(work)).@"fn".return_type.?;
    const Job = struct {
        io: std.Io,
        context: Context,
        result: Result = undefined,
        future: ?std.Io.Future(void) = null,
        started: std.Io.Event = .unset,

        fn run(job: *@This()) void {
            job.result = work(job.context);
            job.started.waitUncancelable(job.io);
            _ = timeout(job.io, 0, job, complete);
        }
        fn complete(job: *@This()) bool {
            if (job.future) |*f| f.await(job.io);
            defer allocator.destroy(job);
            if (Result == void) done(job.context) else done(job.context, job.result);
            return false;
        }
    };
    const job = allocator.create(Job) catch @panic("out of memory");
    job.* = .{ .io = io, .context = context };
    if (io.concurrent(Job.run, .{job})) |future| {
        job.future = future;
        job.started.set(io);
    } else |_| {
        // Without concurrency, run inline and still complete on the loop.
        job.started.set(io);
        Job.run(job);
    }
}

fn exerciseLoop(io: std.Io) !void {
    const State = struct {
        io: std.Io,
        ticks: u32 = 0,
        idles: u32 = 0,
        reads: u32 = 0,
        nested: bool = false,
        fn tick(self: *@This()) bool {
            self.ticks += 1;
            return self.ticks < 3;
        }
        fn idled(self: *@This()) bool {
            self.idles += 1;
            // A nested iteration must not dispatch this source again.
            if (!self.nested) {
                self.nested = true;
                _ = iteration(self.io, false);
            }
            return false;
        }
        fn readable(self: *@This(), fd: c_int, conditions: u32) bool {
            var byte: [8]u8 = undefined;
            _ = linux.recvfrom(fd, &byte, byte.len, linux.MSG.DONTWAIT, null, null);
            std.debug.assert(conditions & IN != 0);
            self.reads += 1;
            return true;
        }
        fn never(_: void) bool {
            unreachable;
        }
    };
    var state: State = .{ .io = io };
    _ = timeout(io, 5, &state, State.tick);
    _ = idle(io, &state, State.idled);
    const doomed = timeout(io, 1, {}, State.never);
    try std.testing.expect(remove(io, doomed));
    try std.testing.expect(!remove(io, doomed));
    var pair: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
    defer _ = linux.close(pair[0]);
    defer _ = linux.close(pair[1]);
    const reader = watch(io, pair[0], IN, &state, State.readable);
    _ = linux.write(pair[1], "x", 1);
    while (state.ticks < 3 or state.reads == 0 or state.idles == 0) _ = iteration(io, true);
    try std.testing.expectEqual(@as(u32, 1), state.idles);
    try std.testing.expect(remove(io, reader));
    // Sources added from another concurrent task wake a blocked iteration.
    const Wake = struct {
        fn fire(flag: *bool) bool {
            flag.* = true;
            return false;
        }
        fn later(task_io: std.Io, flag: *bool) void {
            task_io.sleep(.fromMilliseconds(20), .awake) catch {};
            _ = idle(task_io, flag, fire);
        }
    };
    var woken = false;
    var wake_future = try io.concurrent(Wake.later, .{ io, &woken });
    while (!woken) _ = iteration(io, true);
    wake_future.await(io);

    const Flags = struct {
        signalled: bool = false,
        cancelled: u32 = 0,
        finalized: bool = false,
        finished: bool = false,
        result: bool = false,
        input: u32 = 42,
        fn onSignal(self: *@This()) bool {
            self.signalled = true;
            return true;
        }
        fn onCancel(self: *@This()) void {
            self.cancelled += 1;
        }
        fn onFinalize(self: *@This()) void {
            self.finalized = true;
        }
        fn work(self: *@This()) bool {
            return self.input == 42;
        }
        fn done(self: *@This(), result: bool) void {
            self.result = result;
            self.finished = true;
        }
    };
    var flags: Flags = .{};
    const id = signal(io, @intCast(@backingInt(linux.SIG.USR1)), &flags, Flags.onSignal);
    _ = linux.kill(linux.getpid(), .USR1);
    while (!flags.signalled) _ = iteration(io, true);
    try std.testing.expect(remove(io, id));

    const cancellable = Cancellable.create(io);
    cancellable.onFinalize(&flags, Flags.onFinalize);
    _ = cancellable.connect(&flags, Flags.onCancel);
    const gone = cancellable.connect(&flags, Flags.onCancel);
    cancellable.disconnect(gone);
    cancellable.cancel();
    cancellable.cancel();
    try std.testing.expectEqual(@as(u32, 1), flags.cancelled);
    try std.testing.expectEqual(@as(u64, 0), cancellable.connect(&flags, Flags.onCancel));
    try std.testing.expectEqual(@as(u32, 2), flags.cancelled);
    cancellable.unref();
    try std.testing.expect(flags.finalized);

    background(io, &flags, Flags.work, Flags.done);
    while (!flags.finished) _ = iteration(io, true);
    try std.testing.expect(flags.result);
}

test "event loop on std.Io.Threaded" {
    try exerciseLoop(std.testing.io);
}

test "event loop on independent std.Io.Threaded instance" {
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    try exerciseLoop(threaded.io());
}
