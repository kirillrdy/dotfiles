//! The desktop's event loop, built on Zig's `std.Io` interface: timeouts and
//! timers, idle callbacks, socket watches, descriptor readers, listening
//! sockets, Unix signals, cancellation, and background tasks, dispatched
//! serially on the thread/fiber that calls `iteration`.
//!
//! `main` creates one `MainLoop` with its allocator and `std.Io` and passes it
//! to every component that adds sources or iterates; the compositor thread
//! runs its own.
//!
//! All blocking waits, sleeps, concurrency, and synchronization go through
//! `std.Io` (`Condition`, `Mutex`, `Event`, `Clock`, `Future`, `File`, and
//! `Operation.NetReceive`) so any `std.Io` backend (`Threaded`, `Evented`/
//! `Uring`, or a custom event loop) can be plugged in.
const std = @import("std");
const linux = std.os.linux;

/// The desktop crashes on allocation failure: callers whose only error is
/// OutOfMemory write `catch |err| oom(err)`, which fails to compile if the
/// call can fail any other way.
pub fn oom(_: error{OutOfMemory}) noreturn {
    @panic("out of memory");
}

/// A string stored inline; values longer than `capacity` bytes are cut at a character.
pub fn Text(comptime capacity: usize) type {
    return struct {
        buffer: [capacity]u8 = undefined,
        len: usize = 0,

        pub fn slice(self: *const @This()) []const u8 {
            return self.buffer[0..self.len];
        }
        pub fn set(self: *@This(), value: []const u8) void {
            self.len = @min(value.len, capacity);
            while (self.len < value.len and self.len > 0 and value[self.len] & 0xc0 == 0x80) self.len -= 1;
            @memcpy(self.buffer[0..self.len], value[0..self.len]);
        }
        pub fn print(self: *@This(), comptime format: []const u8, args: anytype) ![]const u8 {
            self.len = (try std.fmt.bufPrint(&self.buffer, format, args)).len;
            return self.slice();
        }
    };
}

const Thunk = *const fn (data: ?*anyopaque, source: *Source, conditions: u32) bool;

const FdWatcher = struct {
    id: u32,
    loop: *MainLoop,
    fd: linux.fd_t,
    mode: enum { socket, reader, listener },
    buffer: []align(8) u8 = &.{},
    len: usize = 0,
    accepted: linux.fd_t = -1,
    resume_event: std.Io.Event = .unset,
    future: ?std.Io.Future(void) = null,

    fn run(w: *FdWatcher) void {
        const io = w.loop.io;
        while (true) {
            const conditions = w.wait() orelse return;
            w.resume_event.reset();
            w.loop.mutex.lockUncancelable(io);
            w.loop.ready_queue.append(w.loop.allocator, .{ .id = w.id, .conditions = conditions }) catch |err| oom(err);
            w.loop.cond.signal(io);
            w.loop.mutex.unlock(io);
            w.resume_event.wait(io) catch return;
        }
    }

    fn wait(w: *FdWatcher) ?u32 {
        const io = w.loop.io;
        switch (w.mode) {
            .socket => {
                var message = [_]std.Io.net.IncomingMessage{.init};
                var byte: [1]u8 = undefined;
                const result = io.operate(.{ .net_receive = .{
                    .socket_handle = w.fd,
                    .message_buffer = &message,
                    .data_buffer = &byte,
                    .flags = .{ .peek = true },
                } }) catch return null;
                const failure, const count = result.net_receive;
                return if (failure != null) std.posix.POLL.ERR | std.posix.POLL.HUP else if (count == 0 or message[0].data.len == 0) std.posix.POLL.HUP else std.posix.POLL.IN;
            },
            .reader => {
                var data = [_][]u8{w.buffer};
                const file: std.Io.File = .{ .handle = w.fd, .flags = .{ .nonblocking = false } };
                w.len = file.readStreaming(io, &data) catch |err| return switch (err) {
                    error.Canceled => null,
                    error.EndOfStream => std.posix.POLL.HUP,
                    else => std.posix.POLL.ERR,
                };
                return std.posix.POLL.IN;
            },
            .listener => {
                var server: std.Io.net.Server = .{ .socket = .{ .handle = w.fd, .address = undefined }, .options = {} };
                const stream = server.accept(io) catch |err| return switch (err) {
                    error.Canceled => null,
                    else => std.posix.POLL.ERR,
                };
                w.accepted = stream.socket.handle;
                return std.posix.POLL.IN;
            },
        }
    }
};

const Source = struct {
    id: u32,
    kind: union(enum) {
        timeout: struct { interval: ?std.Io.Duration, deadline: ?std.Io.Timestamp },
        idle,
        fd: struct { fd: linux.fd_t, watcher: *FdWatcher },
        signal: u6,
    },
    callback: Thunk,
    data: ?*anyopaque,
    /// Where the owner of a one-shot source keeps its id; zeroed as it fires.
    slot: ?*u32 = null,
    removed: bool = false,
    in_call: bool = false,
    last_iter: u64 = 0,
};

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

fn plain(comptime Context: type, comptime callback: anytype) Thunk {
    return &struct {
        fn call(data: ?*anyopaque, _: *Source, _: u32) bool {
            return callback(fromData(Context, data));
        }
    }.call;
}

fn once(comptime Context: type, comptime callback: anytype) Thunk {
    return &struct {
        fn call(data: ?*anyopaque, source: *Source, _: u32) bool {
            source.slot.?.* = 0;
            callback(fromData(Context, data));
            return false;
        }
    }.call;
}

pub fn erase(comptime callback: anytype) @TypeOf(&Erased(callback).call) {
    return &Erased(callback).call;
}
fn Erased(comptime callback: anytype) type {
    const info = @typeInfo(@TypeOf(callback)).@"fn";
    const C = info.param_types[0].?;
    const P = info.param_types[1..];
    const R = info.return_type.?;
    return switch (P.len) {
        0 => struct {
            fn call(d: ?*anyopaque) R {
                return callback(fromData(C, d));
            }
        },
        1 => struct {
            fn call(d: ?*anyopaque, a: P[0].?) R {
                return callback(fromData(C, d), a);
            }
        },
        2 => struct {
            fn call(d: ?*anyopaque, a: P[0].?, b: P[1].?) R {
                return callback(fromData(C, d), a, b);
            }
        },
        3 => struct {
            fn call(d: ?*anyopaque, a: P[0].?, b: P[1].?, c: P[2].?) R {
                return callback(fromData(C, d), a, b, c);
            }
        },
        4 => struct {
            fn call(d: ?*anyopaque, a: P[0].?, b: P[1].?, c: P[2].?, e: P[3].?) R {
                return callback(fromData(C, d), a, b, c, e);
            }
        },
        5 => struct {
            fn call(d: ?*anyopaque, a: P[0].?, b: P[1].?, c: P[2].?, e: P[3].?, f: P[4].?) R {
                return callback(fromData(C, d), a, b, c, e, f);
            }
        },
        else => @compileError("erase: too many callback arguments"),
    };
}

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
    shared: std.StringHashMapUnmanaged(*anyopaque) = .empty,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) MainLoop {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn getShared(self: *MainLoop, comptime T: type, comptime key: []const u8) ?*T {
        const value = self.shared.get(key) orelse return null;
        return @ptrCast(@alignCast(value));
    }

    pub fn setShared(self: *MainLoop, comptime key: []const u8, value: anytype) !void {
        try self.shared.put(self.allocator, key, @ptrCast(value));
    }

    pub fn removeShared(self: *MainLoop, comptime key: []const u8) void {
        _ = self.shared.remove(key);
    }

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

    fn nextIdLocked(self: *MainLoop) u32 {
        const id = self.next_id;
        self.next_id +%= 1;
        if (self.next_id == 0) self.next_id = 1;
        return id;
    }

    fn add(self: *MainLoop, source: Source) u32 {
        const owned = self.allocator.create(Source) catch |err| oom(err);
        self.mutex.lockUncancelable(self.io);
        owned.* = source;
        owned.id = self.nextIdLocked();
        self.sources.append(self.allocator, owned) catch |err| oom(err);
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);
        return owned.id;
    }

    pub fn timeout(self: *MainLoop, ms: u32, context: anytype, comptime callback: anytype) u32 {
        const interval = std.Io.Duration.fromMilliseconds(@intCast(ms));
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(interval);
        return self.add(.{ .id = 0, .kind = .{ .timeout = .{ .interval = interval, .deadline = deadline } }, .callback = plain(@TypeOf(context), callback), .data = toData(context) });
    }

    /// Calls `callback` once after `ms`, replacing what `id` held.
    pub fn after(self: *MainLoop, id: *u32, ms: u32, context: anytype, comptime callback: anytype) void {
        self.cancel(id);
        const deadline = std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(@intCast(ms)));
        id.* = self.add(.{ .id = 0, .kind = .{ .timeout = .{ .interval = null, .deadline = deadline } }, .callback = once(@TypeOf(context), callback), .data = toData(context), .slot = id });
    }

    /// Calls `callback` once when the loop is idle, unless `id` is already pending.
    pub fn later(self: *MainLoop, id: *u32, context: anytype, comptime callback: anytype) void {
        if (id.* == 0) id.* = self.add(.{ .id = 0, .kind = .idle, .callback = once(@TypeOf(context), callback), .data = toData(context), .slot = id });
    }

    pub fn timer(self: *MainLoop, context: anytype, comptime callback: anytype) u32 {
        const thunk = &struct {
            fn call(data: ?*anyopaque, _: *Source, _: u32) bool {
                callback(fromData(@TypeOf(context), data));
                return true;
            }
        }.call;
        return self.add(.{ .id = 0, .kind = .{ .timeout = .{ .interval = null, .deadline = null } }, .callback = thunk, .data = toData(context) });
    }

    pub fn arm(self: *MainLoop, id: u32, ms: u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const source = self.findLocked(id) orelse return;
        source.kind.timeout.deadline = if (ms == 0) null else std.Io.Clock.awake.now(self.io).addDuration(.fromMilliseconds(ms));
        self.cond.signal(self.io);
    }

    fn findLocked(self: *MainLoop, id: u32) ?*Source {
        for (self.sources.items) |source| if (source.id == id and !source.removed) return source;
        return null;
    }

    pub fn idle(self: *MainLoop, context: anytype, comptime callback: anytype) u32 {
        return self.add(.{ .id = 0, .kind = .idle, .callback = plain(@TypeOf(context), callback), .data = toData(context) });
    }

    pub fn watch(self: *MainLoop, fd: linux.fd_t, context: anytype, comptime callback: anytype) u32 {
        const thunk = &struct {
            fn call(data: ?*anyopaque, source: *Source, conditions: u32) bool {
                return callback(fromData(@TypeOf(context), data), source.kind.fd.fd, conditions);
            }
        }.call;
        return self.addWatcher(.{ .id = 0, .loop = self, .fd = fd, .mode = .socket }, 0, thunk, toData(context));
    }

    pub fn read(self: *MainLoop, fd: linux.fd_t, capacity: usize, context: anytype, comptime callback: anytype) u32 {
        const thunk = &struct {
            fn call(data: ?*anyopaque, source: *Source, conditions: u32) bool {
                const w = source.kind.fd.watcher;
                return callback(fromData(@TypeOf(context), data), w.buffer[0..if (conditions & std.posix.POLL.IN != 0) w.len else 0], conditions);
            }
        }.call;
        return self.addWatcher(.{ .id = 0, .loop = self, .fd = fd, .mode = .reader }, capacity, thunk, toData(context));
    }

    pub fn accept(self: *MainLoop, fd: linux.fd_t, context: anytype, comptime callback: anytype) u32 {
        const thunk = &struct {
            fn call(data: ?*anyopaque, source: *Source, conditions: u32) bool {
                if (conditions & std.posix.POLL.IN == 0) return true;
                const w = source.kind.fd.watcher;
                defer w.accepted = -1;
                return callback(fromData(@TypeOf(context), data), w.accepted);
            }
        }.call;
        return self.addWatcher(.{ .id = 0, .loop = self, .fd = fd, .mode = .listener }, 0, thunk, toData(context));
    }

    fn addWatcher(self: *MainLoop, template: FdWatcher, capacity: usize, thunk: Thunk, data: ?*anyopaque) u32 {
        const flags = linux.fcntl(template.fd, linux.F.GETFL, 0);
        if (linux.errno(flags) == .SUCCESS) _ = linux.fcntl(template.fd, linux.F.SETFL, flags & ~@as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))));
        const watcher = self.allocator.create(FdWatcher) catch |err| oom(err);
        watcher.* = template;
        watcher.buffer = self.allocator.alignedAlloc(u8, .@"8", capacity) catch |err| oom(err);
        const owned = self.allocator.create(Source) catch |err| oom(err);
        self.mutex.lockUncancelable(self.io);
        const id = self.nextIdLocked();
        watcher.id = id;
        owned.* = .{ .id = id, .kind = .{ .fd = .{ .fd = template.fd, .watcher = watcher } }, .callback = thunk, .data = data };
        self.sources.append(self.allocator, owned) catch |err| oom(err);
        watcher.future = self.io.concurrent(FdWatcher.run, .{watcher}) catch @panic("std.Io concurrency unavailable");
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);
        return id;
    }

    fn signalReader(self: *MainLoop, read_fd: linux.fd_t) void {
        const io = self.io;
        const file = std.Io.File{ .handle = read_fd, .flags = .{ .nonblocking = false } };
        var buf: [16]u8 = undefined;
        while (true) {
            var bufs = [_][]u8{&buf};
            const n = file.readStreaming(io, &bufs) catch return;
            if (n == 0) return;
            self.mutex.lockUncancelable(io);
            for (buf[0..n]) |sig| {
                if (sig < self.signal_pending.len) self.signal_pending[sig] = true;
            }
            self.cond.signal(io);
            self.mutex.unlock(io);
        }
    }

    pub fn signal(self: *MainLoop, sig: std.posix.SIG, context: anytype, comptime callback: anytype) u32 {
        const signum: u6 = @intCast(@backingInt(sig));
        self.mutex.lockUncancelable(self.io);
        self.signal_refs[signum] += 1;
        self.signal_total += 1;
        const first_for_sig = self.signal_refs[signum] == 1;
        const start_reader = self.signal_total == 1;
        if (start_reader) {
            var pipe: [2]linux.fd_t = undefined;
            if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) == .SUCCESS) {
                _ = linux.fcntl(pipe[1], linux.F.SETFL, @as(u32, @bitCast(linux.O{ .NONBLOCK = true })));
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

    pub fn remove(self: *MainLoop, id: u32) bool {
        self.mutex.lockUncancelable(self.io);
        const source = self.findLocked(id) orelse {
            self.mutex.unlock(self.io);
            return false;
        };
        var detached = self.detachLocked(source);
        self.cond.signal(self.io);
        self.mutex.unlock(self.io);
        detached.finish(self);
        return true;
    }

    /// Removes the source an owner keeps in `id`, if any, and forgets it.
    pub fn cancel(self: *MainLoop, id: *u32) void {
        if (id.* != 0) _ = self.remove(id.*);
        id.* = 0;
    }

    fn detachLocked(self: *MainLoop, source: *Source) Detached {
        var detached: Detached = .{};
        if (!source.removed) {
            source.removed = true;
            if (source.kind == .signal) {
                const signum = source.kind.signal;
                self.signal_refs[signum] -= 1;
                self.signal_total -= 1;
                if (self.signal_refs[signum] == 0) detached.signal.restore = signum;
                if (self.signal_total == 0) {
                    if (self.signal_pipe[1] >= 0) _ = signal_write_fd.cmpxchgStrong(self.signal_pipe[1], -1, .acq_rel, .acquire);
                    detached.signal.future = self.signal_future;
                    detached.signal.pipe = self.signal_pipe;
                    self.signal_future = null;
                    self.signal_pipe = .{ -1, -1 };
                }
            }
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

    fn popNextReadyLocked(self: *MainLoop, now: std.Io.Timestamp, seq: u64, allow_idle: bool) ?Claimed {
        if (std.mem.indexOfScalar(bool, &self.signal_pending, true) != null) {
            for (self.sources.items) |source| {
                if (!source.removed and source.kind == .signal and self.signal_pending[source.kind.signal]) {
                    self.ready_queue.append(self.allocator, .{ .id = source.id }) catch |err| oom(err);
                }
            }
            @memset(&self.signal_pending, false);
        }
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
            .fd => |f| f.watcher.resume_event.set(self.io),
            else => {},
        }
        self.mutex.unlock(self.io);
        detached.finish(self);
    }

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
        const job = self.allocator.create(Job) catch |err| oom(err);
        job.* = .{ .loop = self, .context = context };
        if (self.io.concurrent(Job.run, .{job})) |future| {
            job.future = future;
            job.started.set(self.io);
        } else |_| {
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
        if (self.restore) |signum| {
            var action: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
            _ = linux.sigaction(@fromBackingInt(@intCast(signum)), &action, null);
        }
        if (self.future) |*f| f.cancel(io);
        if (self.pipe[0] >= 0) std.Io.File.close(.{ .handle = self.pipe[0], .flags = .{ .nonblocking = false } }, io);
        if (self.pipe[1] >= 0) std.Io.File.close(.{ .handle = self.pipe[1], .flags = .{ .nonblocking = false } }, io);
    }
};

const Detached = struct {
    signal: SignalCleanup = .{},
    watcher: ?*FdWatcher = null,
    source: ?*Source = null,

    fn finish(self: *Detached, loop: *MainLoop) void {
        self.signal.finish(loop.io);
        if (self.watcher) |w| {
            if (w.future) |*f| f.cancel(loop.io);
            if (w.accepted >= 0) std.Io.File.close(.{ .handle = w.accepted, .flags = .{ .nonblocking = false } }, loop.io);
            loop.allocator.free(w.buffer);
            loop.allocator.destroy(w);
        }
        if (self.source) |source| loop.allocator.destroy(source);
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
            if (!self.nested) {
                self.nested = true;
                _ = self.loop.iteration(false);
            }
            return false;
        }
        fn readable(self: *@This(), fd: linux.fd_t, conditions: u32) bool {
            var byte: [8]u8 = undefined;
            var data = [_][]u8{&byte};
            const stream: std.Io.net.Stream = .{ .socket = .{ .handle = fd, .address = undefined } };
            _ = stream.read(self.loop.io, &data) catch {};
            std.debug.assert(conditions & std.posix.POLL.IN != 0);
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
    defer std.Io.File.close(.{ .handle = pair[0], .flags = .{ .nonblocking = false } }, loop.io);
    defer std.Io.File.close(.{ .handle = pair[1], .flags = .{ .nonblocking = false } }, loop.io);
    const reader = loop.watch(pair[0], &state, State.readable);
    try std.Io.File.writeStreamingAll(.{ .handle = pair[1], .flags = .{ .nonblocking = false } }, io, "x");
    while (state.ticks < 3 or state.reads == 0 or state.idles == 0) _ = loop.iteration(true);
    try std.testing.expectEqual(@as(u32, 1), state.idles);
    try std.testing.expect(loop.remove(reader));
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
        finished: bool = false,
        result: bool = false,
        input: u32 = 42,
        fn onSignal(self: *@This()) bool {
            self.signalled = true;
            return true;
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
    const id = loop.signal(.USR1, &flags, Flags.onSignal);
    _ = linux.kill(linux.getpid(), .USR1);
    while (!flags.signalled) _ = loop.iteration(true);
    try std.testing.expect(loop.remove(id));

    loop.background(&flags, Flags.work, Flags.done);
    while (!flags.finished) _ = loop.iteration(true);
    try std.testing.expect(flags.result);
}

test "event loop on std.Io.Threaded" {
    var loop: MainLoop = .init(std.testing.allocator, std.testing.io);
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
        std.Io.File.close(.{ .handle = pair_a[0], .flags = .{ .nonblocking = false } }, std.testing.io);
        std.Io.File.close(.{ .handle = pair_a[1], .flags = .{ .nonblocking = false } }, std.testing.io);
    }
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair_b));
    defer {
        std.Io.File.close(.{ .handle = pair_b[0], .flags = .{ .nonblocking = false } }, std.testing.io);
        std.Io.File.close(.{ .handle = pair_b[1], .flags = .{ .nonblocking = false } }, std.testing.io);
    }

    const State = struct {
        loop: *MainLoop,
        got_a: bool = false,
        got_b: bool = false,

        fn onA(self: *@This(), fd: linux.fd_t, _: u32) bool {
            var byte: [1]u8 = undefined;
            var data = [_][]u8{&byte};
            const stream: std.Io.net.Stream = .{ .socket = .{ .handle = fd, .address = undefined } };
            _ = stream.read(self.loop.io, &data) catch {};
            self.got_a = true;
            while (!self.got_b) _ = self.loop.iteration(true);
            return false;
        }

        fn onB(self: *@This(), fd: linux.fd_t, _: u32) bool {
            var byte: [1]u8 = undefined;
            var data = [_][]u8{&byte};
            const stream: std.Io.net.Stream = .{ .socket = .{ .handle = fd, .address = undefined } };
            _ = stream.read(self.loop.io, &data) catch {};
            self.got_b = true;
            return false;
        }
    };

    var state: State = .{ .loop = &loop };
    _ = loop.watch(pair_a[0], &state, State.onA);
    _ = loop.watch(pair_b[0], &state, State.onB);
    try std.Io.File.writeStreamingAll(.{ .handle = pair_a[1], .flags = .{ .nonblocking = false } }, io, "a");
    try std.Io.File.writeStreamingAll(.{ .handle = pair_b[1], .flags = .{ .nonblocking = false } }, io, "b");
    io.sleep(.fromMilliseconds(20), .awake) catch {};

    while (!state.got_a or !state.got_b) _ = loop.iteration(true);
    try std.testing.expect(state.got_a);
    try std.testing.expect(state.got_b);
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
}

test "readers get each read and listeners hand over connections" {
    var loop: MainLoop = .init(std.testing.allocator, std.testing.io);
    defer loop.deinit();
    const State = struct {
        got: [8]u8 = undefined,
        len: usize = 0,
        ended: bool = false,
        connection: linux.fd_t = -1,
        fn readable(self: *@This(), bytes: []const u8, conditions: u32) bool {
            if (conditions & std.posix.POLL.IN == 0) {
                self.ended = true;
                return false;
            }
            @memcpy(self.got[self.len..][0..bytes.len], bytes);
            self.len += bytes.len;
            return true;
        }
        fn accepted(self: *@This(), fd: linux.fd_t) bool {
            self.connection = fd;
            return false;
        }
    };
    var state: State = .{};
    var pipe: [2]linux.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })));
    defer std.Io.File.close(.{ .handle = pipe[0], .flags = .{ .nonblocking = false } }, std.testing.io);
    _ = loop.read(pipe[0], 8, &state, State.readable);
    try std.Io.File.writeStreamingAll(.{ .handle = pipe[1], .flags = .{ .nonblocking = false } }, std.testing.io, "hey");
    std.Io.File.close(.{ .handle = pipe[1], .flags = .{ .nonblocking = false } }, std.testing.io);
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
    std.Io.File.close(.{ .handle = state.connection, .flags = .{ .nonblocking = false } }, std.testing.io);
}
