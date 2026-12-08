//! The desktop's event loop, built on Zig's `std.Io` interface: timeouts and
//! timers, idle callbacks, socket watches, descriptor readers, listening
//! sockets, Unix signals, cancellation, and background tasks, dispatched
//! serially on the thread/fiber that calls `iteration`.
//!
//! `main` creates one `MainLoop` with its allocator and `std.Io` and passes it
//! to every component that adds sources or iterates; the compositor thread
//! and the audio session each run their own.
//!
//! All blocking waits, sleeps, concurrency, and synchronization go through
//! `std.Io` (`Condition`, `Mutex`, `Event`, `Clock`, `Future`, `File`, and
//! `Operation.NetReceive`) so any `std.Io` backend (`Threaded`, `Evented`/
//! `Uring`, or a custom event loop) can be plugged in.
const std = @import("std");
const fdio = @import("desktop-fd");
const linux = std.os.linux;

pub const IN = fdio.IN;
pub const OUT = fdio.OUT;
pub const ERR = fdio.ERR;
pub const HUP = fdio.HUP;
pub const SIGINT: u6 = 2;
pub const SIGTERM: u6 = 15;

/// A registered callback with its context erased; returns whether to keep the source.
const Thunk = *const fn (data: ?*anyopaque, source: *Source, conditions: u32) bool;

/// The task serving a descriptor: it waits through `io`, hands what happened
/// to the loop, and waits again only after the callback has run.
const FdWatcher = struct {
    id: u32,
    loop: *MainLoop,
    fd: c_int,
    /// Sockets are peeked, so their owners read them; readers are read here
    /// into `buffer`; listeners accept into `accepted`.
    mode: enum { socket, reader, listener },
    buffer: []align(8) u8 = &.{},
    len: usize = 0,
    accepted: c_int = -1,
    resume_event: std.Io.Event = .unset,
    future: ?std.Io.Future(void) = null,

    fn run(w: *FdWatcher) void {
        const io = w.loop.io;
        while (true) {
            const conditions = w.wait() orelse return;
            w.resume_event.reset();
            w.loop.enqueueReady(w.id, conditions);
            w.resume_event.wait(io) catch return;
        }
    }

    /// Waits for the descriptor; null once cancelled.
    fn wait(w: *FdWatcher) ?u32 {
        const io = w.loop.io;
        switch (w.mode) {
            .socket => return (fdio.peekSocket(io, w.fd, .none) catch return null).?.events(),
            .reader => {
                var data = [_][]u8{w.buffer};
                const result = io.operate(.{ .file_read_streaming = .{ .file = fdio.blockingFile(w.fd), .data = &data } }) catch return null;
                w.len = result.file_read_streaming catch |err| return switch (err) {
                    error.EndOfStream => HUP,
                    else => ERR,
                };
                return IN;
            },
            .listener => {
                var server: std.Io.net.Server = .{ .socket = .{ .handle = w.fd, .address = undefined }, .options = {} };
                const stream = server.accept(io) catch |err| return switch (err) {
                    error.Canceled => null,
                    else => ERR,
                };
                w.accepted = stream.socket.handle;
                return IN;
            },
        }
    }

    fn stopAndDestroy(w: *FdWatcher, loop: *MainLoop) void {
        if (w.future) |*f| f.cancel(loop.io);
        if (w.accepted >= 0) _ = linux.close(w.accepted);
        loop.allocator.free(w.buffer);
        loop.allocator.destroy(w);
    }
};

const Source = struct {
    id: u32,
    kind: union(enum) {
        /// One-shot timers have no interval, and no deadline until armed.
        timeout: struct { interval: ?std.Io.Duration, deadline: ?std.Io.Timestamp },
        idle,
        fd: struct { fd: c_int, watcher: *FdWatcher },
        signal: u6,
    },
    callback: Thunk,
    data: ?*anyopaque,
    removed: bool = false,
    in_call: bool = false,
    last_iter: u64 = 0,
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
        fn call(data: ?*anyopaque, _: *Source, _: u32) bool {
            return callback(fromData(Context, data));
        }
    }.call;
}

/// The write end of the signal pipe of the loop that watches signals, or -1.
/// A signal handler gets no context argument, so this one descriptor is the
/// only process-wide state: an atomic is all `caught` may touch while staying
/// async-signal-safe. One loop at a time may watch signals.
var signal_write_fd: std.atomic.Value(i32) = .init(-1);

const Ready = struct { id: u32, conditions: u32 = 0 };
const Claimed = struct { source: *Source, conditions: u32 = 0 };

pub const MainLoop = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    sources: std.ArrayList(*Source) = .empty,
    ready_queue: std.ArrayList(Ready) = .empty,
    next_id: u32 = 1,
    iteration_seq: u64 = 0,

    signal_pending: [65]bool = @splat(false),
    signal_refs: [65]u32 = @splat(0),
    signal_total: u32 = 0,
    signal_pipe: [2]linux.fd_t = .{ -1, -1 },
    signal_future: ?std.Io.Future(void) = null,
    /// Objects that the components running on this loop share, such as one
    /// connection per D-Bus bus, by key. Used from the loop's thread only;
    /// the module that stores an entry also removes it.
    shared: std.StringHashMapUnmanaged(*anyopaque) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) MainLoop {
        return .{ .allocator = allocator, .io = io };
    }

    /// The shared object stored under `key`, or null.
    pub fn getShared(self: *MainLoop, comptime T: type, comptime key: []const u8) ?*T {
        const value = self.shared.get(key) orelse return null;
        return @ptrCast(@alignCast(value));
    }

    /// Stores `value` under `key`.
    pub fn setShared(self: *MainLoop, comptime key: []const u8, value: *anyopaque) error{OutOfMemory}!void {
        try self.shared.put(self.allocator, key, value);
    }

    /// Removes the entry under `key`, if any.
    pub fn removeShared(self: *MainLoop, comptime key: []const u8) void {
        _ = self.shared.remove(key);
    }

    /// Removes every source still registered, then frees the loop's lists.
    pub fn deinit(self: *MainLoop) void {
        while (true) {
            self.mutex.lockUncancelable(self.io);
            const source = for (self.sources.items) |source| {
                if (!source.in_call) break source;
            } else {
                self.mutex.unlock(self.io);
                break;
            };
            var detached = self.detachLocked(source);
            self.mutex.unlock(self.io);
            detached.finish(self);
        }
        self.shared.deinit(self.allocator);
        self.sources.deinit(self.allocator);
        self.ready_queue.deinit(self.allocator);
        self.* = undefined;
    }

    fn enqueueReady(self: *MainLoop, id: u32, conditions: u32) void {
        self.mutex.lockUncancelable(self.io);
        self.ready_queue.append(self.allocator, .{ .id = id, .conditions = conditions }) catch {};
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);
    }

    fn nextIdLocked(self: *MainLoop) u32 {
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        return id;
    }

    fn add(self: *MainLoop, source: Source) u32 {
        const owned = self.allocator.create(Source) catch @panic("out of memory");
        self.mutex.lockUncancelable(self.io);
        owned.* = source;
        owned.id = self.nextIdLocked();
        self.sources.append(self.allocator, owned) catch @panic("out of memory");
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);
        return owned.id;
    }

    /// Calls `callback(context)` every `ms` milliseconds until it returns false.
    pub fn timeout(self: *MainLoop, ms: u32, context: anytype, comptime callback: anytype) u32 {
        const interval = std.Io.Duration.fromMilliseconds(@intCast(ms));
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(interval);
        return self.add(.{ .id = 0, .kind = .{ .timeout = .{ .interval = interval, .deadline = deadline } }, .callback = plain(@TypeOf(context), callback), .data = toData(context) });
    }

    pub fn timeoutSeconds(self: *MainLoop, seconds: u32, context: anytype, comptime callback: anytype) u32 {
        return self.timeout(seconds *| 1000, context, callback);
    }

    /// A one-shot timer calling `callback(context)` each time it is `arm`ed
    /// and due, until removed.
    pub fn timer(self: *MainLoop, context: anytype, comptime callback: anytype) u32 {
        const thunk = &struct {
            fn call(data: ?*anyopaque, _: *Source, _: u32) bool {
                callback(fromData(@TypeOf(context), data));
                return true;
            }
        }.call;
        return self.add(.{ .id = 0, .kind = .{ .timeout = .{ .interval = null, .deadline = null } }, .callback = thunk, .data = toData(context) });
    }

    /// Fires timer `id` once after `ms` milliseconds, replacing an earlier
    /// arming; 0 disarms it.
    pub fn arm(self: *MainLoop, id: u32, ms: u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const source = self.findLocked(id) orelse return;
        source.kind.timeout.deadline = if (ms == 0) null else std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(ms));
        self.cond.signal(self.io);
    }

    /// Whether timer `id` is armed.
    pub fn armed(self: *MainLoop, id: u32) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const source = self.findLocked(id) orelse return false;
        return source.kind.timeout.deadline != null;
    }

    fn findLocked(self: *MainLoop, id: u32) ?*Source {
        for (self.sources.items) |source| if (source.id == id and !source.removed) return source;
        return null;
    }

    /// Calls `callback(context)` whenever nothing else is ready, until it returns false.
    pub fn idle(self: *MainLoop, context: anytype, comptime callback: anytype) u32 {
        return self.add(.{ .id = 0, .kind = .idle, .callback = plain(@TypeOf(context), callback), .data = toData(context) });
    }

    /// Calls `callback(context, fd, conditions)` when socket `fd` becomes
    /// readable, or reports an error or hangup, until it returns false. `fd`
    /// is switched to blocking mode, so its owner reads it with MSG_DONTWAIT.
    pub fn watch(self: *MainLoop, fd: c_int, context: anytype, comptime callback: anytype) u32 {
        const thunk = &struct {
            fn call(data: ?*anyopaque, source: *Source, conditions: u32) bool {
                return callback(fromData(@TypeOf(context), data), source.kind.fd.fd, conditions);
            }
        }.call;
        return self.addWatcher(.{ .id = 0, .loop = self, .fd = fd, .mode = .socket }, 0, thunk, toData(context));
    }

    /// Reads `fd` (a device, eventfd, pipe or inotify descriptor) and calls
    /// `callback(context, bytes, IN)` with each read of up to `capacity`
    /// bytes, or `callback(context, &.{}, HUP or ERR)` once reading ends or
    /// fails, until it returns false. Nothing else may read `fd`.
    pub fn read(self: *MainLoop, fd: c_int, capacity: usize, context: anytype, comptime callback: anytype) u32 {
        const thunk = &struct {
            fn call(data: ?*anyopaque, source: *Source, conditions: u32) bool {
                const w = source.kind.fd.watcher;
                return callback(fromData(@TypeOf(context), data), w.buffer[0..if (conditions & IN != 0) w.len else 0], conditions);
            }
        }.call;
        return self.addWatcher(.{ .id = 0, .loop = self, .fd = fd, .mode = .reader }, capacity, thunk, toData(context));
    }

    /// Accepts connections on listening socket `fd` and calls
    /// `callback(context, connection)`, which takes ownership of each, until
    /// it returns false.
    pub fn accept(self: *MainLoop, fd: c_int, context: anytype, comptime callback: anytype) u32 {
        const thunk = &struct {
            fn call(data: ?*anyopaque, source: *Source, conditions: u32) bool {
                if (conditions & IN == 0) return true;
                const w = source.kind.fd.watcher;
                defer w.accepted = -1;
                return callback(fromData(@TypeOf(context), data), w.accepted);
            }
        }.call;
        return self.addWatcher(.{ .id = 0, .loop = self, .fd = fd, .mode = .listener }, 0, thunk, toData(context));
    }

    fn addWatcher(self: *MainLoop, template: FdWatcher, capacity: usize, thunk: Thunk, data: ?*anyopaque) u32 {
        // `std.Io` operations wait by blocking; owners reading sockets pass MSG_DONTWAIT.
        fdio.setNonblocking(template.fd, false) catch {};
        const watcher = self.allocator.create(FdWatcher) catch @panic("out of memory");
        watcher.* = template;
        watcher.buffer = self.allocator.alignedAlloc(u8, .@"8", capacity) catch @panic("out of memory");
        const owned = self.allocator.create(Source) catch @panic("out of memory");
        self.mutex.lockUncancelable(self.io);
        const id = self.nextIdLocked();
        watcher.id = id;
        owned.* = .{ .id = id, .kind = .{ .fd = .{ .fd = template.fd, .watcher = watcher } }, .callback = thunk, .data = data };
        self.sources.append(self.allocator, owned) catch @panic("out of memory");
        watcher.future = self.io.concurrent(FdWatcher.run, .{watcher}) catch @panic("std.Io concurrency unavailable");
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);
        return id;
    }

    fn signalReader(self: *MainLoop, read_fd: linux.fd_t) void {
        const io = self.io;
        const file = fdio.blockingFile(read_fd);
        var buf: [16]u8 = undefined;
        while (true) {
            var bufs = [_][]u8{&buf};
            const op = io.operate(.{ .file_read_streaming = .{ .file = file, .data = &bufs } }) catch |err| switch (err) {
                error.Canceled => return,
            };
            const n = op.file_read_streaming catch return;
            if (n == 0) return;
            self.mutex.lockUncancelable(io);
            for (buf[0..n]) |sig| {
                if (sig < self.signal_pending.len) self.signal_pending[sig] = true;
            }
            self.cond.signal(io);
            self.mutex.unlock(io);
        }
    }

    /// Calls `callback(context)` on the loop after the process receives `signum`.
    pub fn signal(self: *MainLoop, signum: u6, context: anytype, comptime callback: anytype) u32 {
        self.mutex.lockUncancelable(self.io);
        self.signal_refs[signum] += 1;
        self.signal_total += 1;
        const first_for_sig = self.signal_refs[signum] == 1;
        const start_reader = self.signal_total == 1;
        if (start_reader) {
            var pipe: [2]linux.fd_t = undefined;
            if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) == .SUCCESS) {
                fdio.setNonblocking(pipe[1], true) catch {};
                self.signal_pipe = pipe;
                if (signal_write_fd.cmpxchgStrong(-1, pipe[1], .acq_rel, .acquire) != null) @panic("another loop already watches signals");
                self.signal_future = self.io.concurrent(signalReader, .{ self, pipe[0] }) catch null;
            }
        }
        self.mutex.unlock(self.io);
        if (first_for_sig) {
            var action: linux.Sigaction = .{ .handler = .{ .handler = &caught }, .mask = linux.sigemptyset(), .flags = linux.SA.RESTART | linux.SA.NOCLDSTOP };
            _ = linux.sigaction(@fromBackingInt(@intCast(signum)), &action, null);
        }
        return self.add(.{ .id = 0, .kind = .{ .signal = signum }, .callback = plain(@TypeOf(context), callback), .data = toData(context) });
    }

    /// Drops a signal watch reference under `mutex`; returns cleanup to perform unlocked.
    fn releaseSignalLocked(self: *MainLoop, signum: u6) SignalCleanup {
        var cleanup: SignalCleanup = .{};
        self.signal_refs[signum] -= 1;
        self.signal_total -= 1;
        if (self.signal_refs[signum] == 0) cleanup.restore = signum;
        if (self.signal_total == 0) {
            if (self.signal_pipe[1] >= 0) _ = signal_write_fd.cmpxchgStrong(self.signal_pipe[1], -1, .acq_rel, .acquire);
            cleanup.future = self.signal_future;
            cleanup.pipe = self.signal_pipe;
            self.signal_future = null;
            self.signal_pipe = .{ -1, -1 };
        }
        return cleanup;
    }

    /// Removes a source; returns whether it existed. Safe from inside its own callback.
    pub fn remove(self: *MainLoop, id: u32) bool {
        self.mutex.lockUncancelable(self.io);
        const source = for (self.sources.items) |source| {
            if (source.id == id and !source.removed) break source;
        } else {
            self.mutex.unlock(self.io);
            return false;
        };
        var detached = self.detachLocked(source);
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);
        detached.finish(self);
        return true;
    }

    /// Marks `source` removed under `mutex`, and unlinks it unless its callback
    /// is running; `finishDispatch` detaches it again once the callback returns.
    fn detachLocked(self: *MainLoop, source: *Source) Detached {
        var detached: Detached = .{};
        if (!source.removed) {
            source.removed = true;
            if (source.kind == .signal) detached.signal = self.releaseSignalLocked(source.kind.signal);
        }
        if (source.in_call) return detached;
        for (self.sources.items, 0..) |candidate, i| if (candidate == source) {
            _ = self.sources.swapRemove(i);
            break;
        };
        if (source.kind == .fd) detached.watcher = source.kind.fd.watcher;
        detached.source = source;
        return detached;
    }

    fn drainSignalsLocked(self: *MainLoop) void {
        if (std.mem.indexOfScalar(bool, &self.signal_pending, true) == null) return;
        for (self.sources.items) |source| {
            if (!source.removed and source.kind == .signal and self.signal_pending[source.kind.signal]) {
                self.ready_queue.append(self.allocator, .{ .id = source.id }) catch {};
            }
        }
        @memset(&self.signal_pending, false);
    }

    /// Pops one ready source from the shared queues and marks it `in_call` while
    /// holding `mutex`. Leaving other ready entries in `ready_queue` ensures nested
    /// `iteration()` calls inside a callback can still see and dispatch them.
    fn popNextReadyLocked(self: *MainLoop, now: std.Io.Timestamp, seq: u64, allow_idle: bool) ?Claimed {
        self.drainSignalsLocked();
        var i: usize = 0;
        while (i < self.ready_queue.items.len) {
            const item = self.ready_queue.items[i];
            const source = for (self.sources.items) |candidate| {
                if (candidate.id == item.id) break candidate;
            } else {
                _ = self.ready_queue.orderedRemove(i);
                continue;
            };
            if (source.removed) {
                _ = self.ready_queue.orderedRemove(i);
                continue;
            }
            if (source.in_call) {
                i += 1;
                continue;
            }
            _ = self.ready_queue.orderedRemove(i);
            source.in_call = true;
            source.last_iter = seq;
            return .{ .source = source, .conditions = item.conditions };
        }
        for (self.sources.items) |source| {
            if (source.removed or source.in_call or source.last_iter == seq) continue;
            if (source.kind != .timeout) continue;
            const t = &source.kind.timeout;
            const deadline = t.deadline orelse continue;
            if (deadline.nanoseconds <= now.nanoseconds) {
                // A one-shot timer is disarmed before its callback, which may arm it again.
                if (t.interval == null) t.deadline = null;
                source.in_call = true;
                source.last_iter = seq;
                return .{ .source = source };
            }
        }
        if (allow_idle) {
            for (self.sources.items) |source| {
                if (source.kind == .idle and !source.removed and !source.in_call and source.last_iter != seq) {
                    source.in_call = true;
                    source.last_iter = seq;
                    return .{ .source = source };
                }
            }
        }
        return null;
    }

    /// Waits for and dispatches ready sources once; returns whether any callback ran.
    pub fn iteration(self: *MainLoop, may_block: bool) bool {
        const io = self.io;
        self.mutex.lockUncancelable(io);
        self.iteration_seq +%= 1;
        if (self.iteration_seq == 0) self.iteration_seq = 1;
        const seq = self.iteration_seq;

        var now = std.Io.Clock.awake.now(io);
        var next = self.popNextReadyLocked(now, seq, true);
        if (next == null and may_block) {
            var earliest: ?std.Io.Timestamp = null;
            for (self.sources.items) |source| {
                if (source.removed or source.in_call) continue;
                if (source.kind == .timeout) if (source.kind.timeout.deadline) |d| {
                    if (earliest == null or d.nanoseconds < earliest.?.nanoseconds) earliest = d;
                };
            }
            if (earliest) |deadline| {
                self.cond.waitTimeout(io, &self.mutex, .{ .deadline = .{ .raw = deadline, .clock = .awake } }) catch {};
            } else {
                self.cond.wait(io, &self.mutex) catch {};
            }
            now = std.Io.Clock.awake.now(io);
            next = self.popNextReadyLocked(now, seq, true);
        }

        var dispatched = false;
        while (next) |item| {
            const was_idle = item.source.kind == .idle;
            self.mutex.unlock(io);
            self.finishDispatch(item.source, item.conditions);
            dispatched = true;
            self.mutex.lockUncancelable(io);
            next = self.popNextReadyLocked(now, seq, was_idle);
        }
        self.mutex.unlock(io);
        return dispatched;
    }

    fn finishDispatch(self: *MainLoop, source: *Source, conditions: u32) void {
        const keep = source.callback(source.data, source, conditions);

        self.mutex.lockUncancelable(self.io);
        source.in_call = false;
        var detached: Detached = .{};
        if (source.removed or !keep) {
            detached = self.detachLocked(source);
        } else switch (source.kind) {
            .timeout => |*t| if (t.interval) |interval| {
                t.deadline = std.Io.Clock.awake.now(self.io).addDuration(interval);
            },
            // Signal the watcher while still holding `mutex` so a concurrent `remove()`
            // cannot observe `!source.in_call` and destroy the watcher before `set(io)`.
            .fd => |f| f.watcher.resume_event.set(self.io),
            else => {},
        }
        self.mutex.unlock(self.io);
        detached.finish(self);
    }

    /// Runs `work(context)` concurrently via `std.Io`, then `done(context, result)`
    /// on the loop; `done(context)` when `work` returns nothing.
    pub fn background(self: *MainLoop, context: anytype, comptime work: anytype, comptime done: anytype) void {
        const Context = @TypeOf(context);
        const Result = @typeInfo(@TypeOf(work)).@"fn".return_type.?;
        const Job = struct {
            loop: *MainLoop,
            context: Context,
            result: Result = undefined,
            future: ?std.Io.Future(void) = null,
            started: std.Io.Event = .unset,

            fn run(job: *@This()) void {
                job.result = work(job.context);
                job.started.waitUncancelable(job.loop.io);
                _ = job.loop.timeout(0, job, complete);
            }
            fn complete(job: *@This()) bool {
                if (job.future) |*f| f.await(job.loop.io);
                defer job.loop.allocator.destroy(job);
                if (Result == void) done(job.context) else done(job.context, job.result);
                return false;
            }
        };
        const job = self.allocator.create(Job) catch @panic("out of memory");
        job.* = .{ .loop = self, .context = context };
        if (self.io.concurrent(Job.run, .{job})) |future| {
            job.future = future;
            job.started.set(self.io);
        } else |_| {
            // Without concurrency, run inline and still complete on the loop.
            job.started.set(self.io);
            Job.run(job);
        }
    }
};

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
    pipe: [2]linux.fd_t = .{ -1, -1 },

    fn finish(self: *SignalCleanup, io: std.Io) void {
        if (self.restore) |signum| restoreSignal(signum);
        if (self.future) |*f| f.cancel(io);
        if (self.pipe[0] >= 0) _ = linux.close(self.pipe[0]);
        if (self.pipe[1] >= 0) _ = linux.close(self.pipe[1]);
    }
};

fn restoreSignal(signum: u6) void {
    var action: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(@fromBackingInt(@intCast(signum)), &action, null);
}

/// What tearing a source down leaves to do once `mutex` is released.
const Detached = struct {
    signal: SignalCleanup = .{},
    watcher: ?*FdWatcher = null,
    source: ?*Source = null,

    fn finish(self: *Detached, loop: *MainLoop) void {
        self.signal.finish(loop.io);
        if (self.watcher) |w| w.stopAndDestroy(loop);
        if (self.source) |source| loop.allocator.destroy(source);
    }
};

/// A reference-counted cancellation flag with callbacks: callbacks run on the
/// cancelling thread, and connecting to a cancelled one runs the callback at once.
pub const Cancellable = struct {
    loop: *MainLoop,
    refs: std.atomic.Value(u32) = .init(1),
    cancelled: std.atomic.Value(bool) = .init(false),
    handler_mutex: std.Io.Mutex = .init,
    /// Guarded by `handler_mutex`.
    next_handler: u64 = 1,
    /// Guarded by `handler_mutex`.
    handlers: std.ArrayList(Entry) = .empty,
    /// Run once the last reference goes away; guarded by `handler_mutex`.
    finalizers: std.ArrayList(Entry) = .empty,

    const Entry = struct { id: u64, call: *const fn (?*anyopaque) void, data: ?*anyopaque };

    pub fn create(loop: *MainLoop) *Cancellable {
        const self = loop.allocator.create(Cancellable) catch @panic("out of memory");
        self.* = .{ .loop = loop };
        return self;
    }

    pub fn ref(self: *Cancellable) *Cancellable {
        _ = self.refs.fetchAdd(1, .acq_rel);
        return self;
    }

    pub fn unref(self: *Cancellable) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const allocator = self.loop.allocator;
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
        const io = self.loop.io;
        const allocator = self.loop.allocator;
        self.handler_mutex.lockUncancelable(io);
        const copy = allocator.dupe(Entry, self.handlers.items) catch &.{};
        self.handler_mutex.unlock(io);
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
        self.handler_mutex.lockUncancelable(self.loop.io);
        defer self.handler_mutex.unlock(self.loop.io);
        const id = self.next_handler;
        self.next_handler += 1;
        self.handlers.append(self.loop.allocator, makeEntry(id, context, handler)) catch @panic("out of memory");
        return id;
    }

    pub fn disconnect(self: *Cancellable, id: u64) void {
        if (id == 0) return;
        self.handler_mutex.lockUncancelable(self.loop.io);
        defer self.handler_mutex.unlock(self.loop.io);
        for (self.handlers.items, 0..) |item, i| if (item.id == id) {
            _ = self.handlers.orderedRemove(i);
            return;
        };
    }

    /// Calls `callback(context)` when the last reference is released; used by
    /// lifecycle tests to observe that a cancellable is freed.
    pub fn onFinalize(self: *Cancellable, context: anytype, comptime callback: anytype) void {
        self.handler_mutex.lockUncancelable(self.loop.io);
        defer self.handler_mutex.unlock(self.loop.io);
        self.finalizers.append(self.loop.allocator, makeEntry(0, context, callback)) catch @panic("out of memory");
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

fn exerciseLoop(loop: *MainLoop) !void {
    const io = loop.io;
    const State = struct {
        loop: *MainLoop,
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
                _ = self.loop.iteration(false);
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
    var state: State = .{ .loop = loop };
    _ = loop.timeout(5, &state, State.tick);
    _ = loop.idle(&state, State.idled);
    const doomed = loop.timeout(1, {}, State.never);
    try std.testing.expect(loop.remove(doomed));
    try std.testing.expect(!loop.remove(doomed));
    var pair: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
    defer _ = linux.close(pair[0]);
    defer _ = linux.close(pair[1]);
    const reader = loop.watch(pair[0], &state, State.readable);
    _ = linux.write(pair[1], "x", 1);
    while (state.ticks < 3 or state.reads == 0 or state.idles == 0) _ = loop.iteration(true);
    try std.testing.expectEqual(@as(u32, 1), state.idles);
    try std.testing.expect(loop.remove(reader));
    // Sources added from another concurrent task wake a blocked iteration.
    const Wake = struct {
        fn fire(flag: *bool) bool {
            flag.* = true;
            return false;
        }
        fn later(task_loop: *MainLoop, flag: *bool) void {
            task_loop.io.sleep(.fromMilliseconds(20), .awake) catch {};
            _ = task_loop.idle(flag, fire);
        }
    };
    var woken = false;
    var wake_future = try io.concurrent(Wake.later, .{ loop, &woken });
    while (!woken) _ = loop.iteration(true);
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
    const id = loop.signal(@intCast(@backingInt(linux.SIG.USR1)), &flags, Flags.onSignal);
    _ = linux.kill(linux.getpid(), .USR1);
    while (!flags.signalled) _ = loop.iteration(true);
    try std.testing.expect(loop.remove(id));

    const cancellable = Cancellable.create(loop);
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

    loop.background(&flags, Flags.work, Flags.done);
    while (!flags.finished) _ = loop.iteration(true);
    try std.testing.expect(flags.result);
}

test "event loop on std.Io.Threaded" {
    var loop: MainLoop = .init(std.testing.allocator, std.testing.io);
    defer loop.deinit();
    try exerciseLoop(&loop);
}

test "event loop on independent std.Io.Threaded instance" {
    var threaded: std.Io.Threaded = .init(std.heap.smp_allocator, .{});
    defer threaded.deinit();
    var loop: MainLoop = .init(std.testing.allocator, threaded.io());
    defer loop.deinit();
    try exerciseLoop(&loop);
}

test "nested iteration dispatches another ready socket from the same batch" {
    var loop: MainLoop = .init(std.testing.allocator, std.testing.io);
    defer loop.deinit();
    const io = loop.io;
    var pair_a: [2]linux.fd_t = undefined;
    var pair_b: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair_a));
    defer {
        _ = linux.close(pair_a[0]);
        _ = linux.close(pair_a[1]);
    }
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair_b));
    defer {
        _ = linux.close(pair_b[0]);
        _ = linux.close(pair_b[1]);
    }

    const State = struct {
        loop: *MainLoop,
        got_a: bool = false,
        got_b: bool = false,
        nested_saw_b: bool = false,

        fn onA(self: *@This(), fd: c_int, _: u32) bool {
            var byte: [1]u8 = undefined;
            _ = linux.recvfrom(fd, &byte, 1, 0, null, null);
            self.got_a = true;
            // Enter a nested loop waiting for socket B, which was already ready in the same batch.
            while (!self.got_b) _ = self.loop.iteration(true);
            self.nested_saw_b = true;
            return false;
        }

        fn onB(self: *@This(), fd: c_int, _: u32) bool {
            var byte: [1]u8 = undefined;
            _ = linux.recvfrom(fd, &byte, 1, 0, null, null);
            self.got_b = true;
            return false;
        }
    };

    var state: State = .{ .loop = &loop };
    _ = loop.watch(pair_a[0], &state, State.onA);
    _ = loop.watch(pair_b[0], &state, State.onB);
    // Make both sockets readable before calling iteration so both land in ready_queue.
    _ = linux.write(pair_a[1], "a", 1);
    _ = linux.write(pair_b[1], "b", 1);
    io.sleep(.fromMilliseconds(20), .awake) catch {};

    while (!state.got_a or !state.got_b) _ = loop.iteration(true);
    try std.testing.expect(state.got_a);
    try std.testing.expect(state.got_b);
    // Whichever order they fired, neither hung; if A fired first, nested loop saw B.
}

test "a timer disarmed or removed by an earlier due timer does not fire" {
    var loop: MainLoop = .init(std.testing.allocator, std.testing.io);
    defer loop.deinit();
    const Counts = struct {
        loop: *MainLoop,
        fired: [3]u32 = @splat(0),
        timers: [3]u32 = undefined,
        fn first(self: *@This()) void {
            self.fired[0] += 1;
            // Both others are due in the same iteration; one is disarmed, one removed.
            self.loop.arm(self.timers[1], 0);
            _ = self.loop.remove(self.timers[2]);
        }
        fn second(self: *@This()) void {
            self.fired[1] += 1;
        }
        fn third(self: *@This()) void {
            self.fired[2] += 1;
        }
    };
    var counts: Counts = .{ .loop = &loop };
    counts.timers = .{ loop.timer(&counts, Counts.first), loop.timer(&counts, Counts.second), loop.timer(&counts, Counts.third) };
    for (counts.timers) |id| loop.arm(id, 1);
    while (counts.fired[0] == 0) _ = loop.iteration(true);
    _ = loop.iteration(false);
    try std.testing.expectEqual([3]u32{ 1, 0, 0 }, counts.fired);
    try std.testing.expect(!loop.armed(counts.timers[1]));
}

test "readers get each read and listeners hand over connections" {
    var loop: MainLoop = .init(std.testing.allocator, std.testing.io);
    defer loop.deinit();
    const State = struct {
        got: [8]u8 = undefined,
        len: usize = 0,
        ended: bool = false,
        connection: c_int = -1,
        fn readable(self: *@This(), bytes: []const u8, conditions: u32) bool {
            if (conditions & IN == 0) {
                self.ended = true;
                return false;
            }
            @memcpy(self.got[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
            return true;
        }
        fn accepted(self: *@This(), fd: c_int) bool {
            self.connection = fd;
            return false;
        }
    };
    var state: State = .{};
    var pipe: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })));
    defer _ = linux.close(pipe[0]);
    _ = loop.read(pipe[0], 8, &state, State.readable);
    _ = linux.write(pipe[1], "hey", 3);
    _ = linux.close(pipe[1]);
    while (!state.ended) _ = loop.iteration(true);
    try std.testing.expectEqualStrings("hey", state.got[0..state.len]);

    var path_buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "/tmp/desktop-loop-test-{d}", .{linux.getpid()});
    const address = try std.Io.net.UnixAddress.init(path);
    var server = try address.listen(std.testing.io, .{});
    defer server.deinit(std.testing.io);
    defer std.Io.Dir.cwd().deleteFile(std.testing.io, path) catch {};
    _ = loop.accept(server.socket.handle, &state, State.accepted);
    const client = try address.connect(std.testing.io);
    defer client.close(std.testing.io);
    while (state.connection < 0) _ = loop.iteration(true);
    _ = linux.close(state.connection);
}
