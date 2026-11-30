//! Hosts SPA plugins in-process, as a PipeWire session manager does: loads a
//! plugin library, instantiates one of its factories, and supplies the log
//! and loop interfaces it asks for. The loop is a single-threaded poll(2)
//! loop that also serves the host's own descriptors and timers, because SPA
//! sources are readiness callbacks on descriptors that are not sockets.
const std = @import("std");
const linux = std.os.linux;
const c = @import("desktop-spa-support.zig");

pub const IN: u32 = 1;
pub const OUT: u32 = 4;
pub const ERR: u32 = 8;
pub const HUP: u32 = 16;

const pollfd = linux.pollfd;

pub const Callback = *const fn (data: ?*anyopaque, events: u32) void;
pub const TimerCallback = *const fn (data: ?*anyopaque) void;

/// Descriptors and timers dispatched serially by `iterate`.
pub const Loop = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    spa: c.spa_loop,
    watches: std.ArrayList(*Watch) = .empty,
    timers: std.ArrayList(Timer) = .empty,
    next_timer: u32 = 1,
    dispatching: bool = false,

    const Watch = struct {
        fd: c_int,
        events: u32,
        target: union(enum) { source: *c.spa_source, callback: struct { func: Callback, data: ?*anyopaque } },
        removed: bool = false,
    };
    const Timer = struct { id: u32, deadline: i96, func: TimerCallback, data: ?*anyopaque };

    const methods = c.spa_loop_methods{
        .version = c.SPA_VERSION_LOOP_METHODS,
        .add_source = &addSource,
        .update_source = &updateSource,
        .remove_source = &removeSource,
        .invoke = &invoke,
        .locked = &locked,
    };

    pub fn create(a: std.mem.Allocator, io: std.Io) !*Loop {
        const self = try a.create(Loop);
        self.* = .{ .allocator = a, .io = io, .spa = .{ .iface = .{ .type = "Spa:Pointer:Interface:Loop", .version = c.SPA_VERSION_LOOP, .cb = .{ .funcs = &methods, .data = null } } } };
        self.spa.iface.cb.data = self;
        return self;
    }
    pub fn destroy(self: *Loop) void {
        for (self.watches.items) |entry| self.allocator.destroy(entry);
        self.watches.deinit(self.allocator);
        self.timers.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Calls `func(data, events)` whenever `fd` reports any of `events`.
    pub fn watch(self: *Loop, fd: c_int, events: u32, func: Callback, data: ?*anyopaque) !void {
        const entry = try self.allocator.create(Watch);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .fd = fd, .events = events, .target = .{ .callback = .{ .func = func, .data = data } } };
        try self.watches.append(self.allocator, entry);
    }
    pub fn unwatch(self: *Loop, fd: c_int) void {
        for (self.watches.items) |entry| if (entry.fd == fd and entry.target == .callback) {
            entry.removed = true;
        };
        self.collect();
    }

    fn now(self: *Loop) i96 {
        return std.Io.Clock.awake.now(self.io).nanoseconds;
    }
    /// Calls `func(data)` once after `ms` milliseconds; returns an id for `cancel`.
    pub fn timeout(self: *Loop, ms: u32, func: TimerCallback, data: ?*anyopaque) u32 {
        const id = self.next_timer;
        self.next_timer +%= 1;
        if (self.next_timer == 0) self.next_timer = 1;
        self.timers.append(self.allocator, .{ .id = id, .deadline = self.now() + @as(i96, ms) * std.time.ns_per_ms, .func = func, .data = data }) catch return 0;
        return id;
    }
    pub fn cancel(self: *Loop, id: u32) void {
        for (self.timers.items, 0..) |timer, index| if (timer.id == id) {
            _ = self.timers.orderedRemove(index);
            return;
        };
    }

    /// Waits for and dispatches one round of ready descriptors and due timers.
    pub fn iterate(self: *Loop) !void {
        var fds: std.ArrayList(pollfd) = .empty;
        defer fds.deinit(self.allocator);
        var entries: std.ArrayList(*Watch) = .empty;
        defer entries.deinit(self.allocator);
        for (self.watches.items) |entry| {
            if (entry.removed) continue;
            const events = switch (entry.target) {
                .source => |source| source.mask,
                .callback => entry.events,
            };
            try fds.append(self.allocator, .{ .fd = entry.fd, .events = @intCast(events & (IN | OUT)), .revents = 0 });
            try entries.append(self.allocator, entry);
        }
        var wait: c_int = -1;
        if (self.timers.items.len > 0) {
            var earliest = self.timers.items[0].deadline;
            for (self.timers.items) |timer| earliest = @min(earliest, timer.deadline);
            const remaining = earliest - self.now();
            wait = if (remaining <= 0) 0 else @intCast(@min(@divFloor(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms), std.math.maxInt(c_int)));
        }
        var none: [1]pollfd = undefined;
        switch (linux.errno(linux.poll(if (fds.items.len == 0) &none else fds.items.ptr, fds.items.len, wait))) {
            .SUCCESS => {},
            .INTR => return,
            else => return error.PollFailed,
        }
        self.dispatching = true;
        for (fds.items, entries.items) |fd, entry| {
            if (fd.revents == 0 or entry.removed) continue;
            const events: u32 = @intCast(@as(u16, @bitCast(fd.revents)));
            switch (entry.target) {
                .source => |source| {
                    source.rmask = events;
                    if (source.func) |func| func(source);
                },
                .callback => |callback| callback.func(callback.data, events),
            }
        }
        self.dispatching = false;
        self.collect();
        // Timers added by a callback wait for the next round.
        const current = self.now();
        var index: usize = 0;
        const count = self.timers.items.len;
        var seen: usize = 0;
        while (index < self.timers.items.len and seen < count) : (seen += 1) {
            const timer = self.timers.items[index];
            if (timer.deadline > current) {
                index += 1;
                continue;
            }
            _ = self.timers.orderedRemove(index);
            timer.func(timer.data);
        }
    }
    fn collect(self: *Loop) void {
        if (self.dispatching) return;
        var index: usize = 0;
        while (index < self.watches.items.len) {
            const entry = self.watches.items[index];
            if (entry.removed) {
                _ = self.watches.orderedRemove(index);
                self.allocator.destroy(entry);
            } else index += 1;
        }
    }

    fn fromObject(object: ?*anyopaque) *Loop {
        return @ptrCast(@alignCast(object.?));
    }
    fn addSource(object: ?*anyopaque, source: *c.spa_source) callconv(.c) c_int {
        const self = fromObject(object);
        const entry = self.allocator.create(Watch) catch return -12;
        entry.* = .{ .fd = source.fd, .events = source.mask, .target = .{ .source = source } };
        self.watches.append(self.allocator, entry) catch {
            self.allocator.destroy(entry);
            return -12;
        };
        source.loop = &self.spa;
        source.priv = entry;
        return 0;
    }
    fn updateSource(_: ?*anyopaque, source: *c.spa_source) callconv(.c) c_int {
        const entry: *Watch = @ptrCast(@alignCast(source.priv orelse return -22));
        entry.events = source.mask;
        return 0;
    }
    fn removeSource(object: ?*anyopaque, source: *c.spa_source) callconv(.c) c_int {
        const self = fromObject(object);
        const entry: *Watch = @ptrCast(@alignCast(source.priv orelse return 0));
        entry.removed = true;
        source.priv = null;
        source.loop = null;
        self.collect();
        return 0;
    }
    /// Everything runs on this one thread, so invocations run immediately.
    fn invoke(_: ?*anyopaque, func: c.spa_invoke_func_t, seq: u32, data: ?*const anyopaque, size: usize, _: bool, user_data: ?*anyopaque) callconv(.c) c_int {
        const f = func orelse return 0;
        return f(null, false, seq, data, size, user_data);
    }
    fn locked(_: ?*anyopaque, func: c.spa_invoke_func_t, seq: u32, data: ?*const anyopaque, size: usize, user_data: ?*anyopaque) callconv(.c) c_int {
        const f = func orelse return 0;
        return f(null, false, seq, data, size, user_data);
    }
};

/// Plugin messages, written to standard error for the journal.
pub const Log = struct {
    spa: c.spa_log,

    const methods = c.spa_log_methods{
        .version = c.SPA_VERSION_LOG_METHODS,
        .log = &logFormat,
        .logv = &logList,
        .logt = &logTopicFormat,
        .logtv = &logTopicList,
        .topic_init = &topicInit,
    };

    pub fn init(level: c_uint) Log {
        return .{ .spa = .{ .iface = .{ .type = "Spa:Pointer:Interface:Log", .version = c.SPA_VERSION_LOG, .cb = .{ .funcs = &methods, .data = null } }, .level = level } };
    }

    fn write(level: c_uint, format: [*:0]const u8, arguments: ?*anyopaque) void {
        var buffer: [1024]u8 = undefined;
        const len = formatPrintf(&buffer, buffer.len, format, arguments);
        const text = buffer[0..len];
        const label = switch (level) {
            c.SPA_LOG_LEVEL_ERROR => "error",
            c.SPA_LOG_LEVEL_WARN => "warning",
            c.SPA_LOG_LEVEL_INFO => "info",
            else => "debug",
        };
        std.debug.print("spa {s}: {s}\n", .{ label, std.mem.trimEnd(u8, text, "\n") });
    }
    fn logFormat(_: ?*anyopaque, level: c_uint, _: ?[*:0]const u8, _: c_int, _: ?[*:0]const u8, format: [*:0]const u8, ...) callconv(.c) void {
        var arguments = @cVaStart();
        defer @cVaEnd(&arguments);
        write(level, format, @ptrCast(&arguments));
    }
    fn logList(_: ?*anyopaque, level: c_uint, _: ?[*:0]const u8, _: c_int, _: ?[*:0]const u8, format: [*:0]const u8, arguments: ?*anyopaque) callconv(.c) void {
        write(level, format, arguments);
    }
    fn logTopicFormat(_: ?*anyopaque, level: c_uint, _: ?*const c.spa_log_topic, _: ?[*:0]const u8, _: c_int, _: ?[*:0]const u8, format: [*:0]const u8, ...) callconv(.c) void {
        var arguments = @cVaStart();
        defer @cVaEnd(&arguments);
        write(level, format, @ptrCast(&arguments));
    }
    fn logTopicList(_: ?*anyopaque, level: c_uint, _: ?*const c.spa_log_topic, _: ?[*:0]const u8, _: c_int, _: ?[*:0]const u8, format: [*:0]const u8, arguments: ?*anyopaque) callconv(.c) void {
        write(level, format, arguments);
    }
    /// Topics follow the log's level.
    fn topicInit(_: ?*anyopaque, _: *c.spa_log_topic) callconv(.c) void {}
};

/// Formats a C printf format string and va_list into `buffer` without libc.
fn formatPrintf(buffer: [*]u8, cap: usize, format: [*:0]const u8, raw_args: ?*anyopaque) callconv(.c) usize {
    var writer: std.Io.Writer = .fixed(buffer[0..cap]);
    const fmt = std.mem.span(format);
    const va_ptr: ?*std.builtin.VaList = if (raw_args) |p| @ptrCast(@alignCast(p)) else null;
    var i: usize = 0;
    while (i < fmt.len) {
        if (fmt[i] != '%') {
            writer.writeByte(fmt[i]) catch break;
            i += 1;
            continue;
        }
        i += 1;
        if (i >= fmt.len) break;
        if (fmt[i] == '%') {
            writer.writeByte('%') catch break;
            i += 1;
            continue;
        }
        // Flags
        while (i < fmt.len and (fmt[i] == '-' or fmt[i] == '+' or fmt[i] == ' ' or fmt[i] == '#' or fmt[i] == '0')) : (i += 1) {}
        // Width
        if (i < fmt.len and fmt[i] == '*') {
            if (va_ptr) |va| _ = @cVaArg(va, c_int);
            i += 1;
        } else {
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {}
        }
        // Precision
        var precision: ?usize = null;
        if (i < fmt.len and fmt[i] == '.') {
            i += 1;
            if (i < fmt.len and fmt[i] == '*') {
                if (va_ptr) |va| {
                    const p = @cVaArg(va, c_int);
                    if (p >= 0) precision = @intCast(p);
                }
                i += 1;
            } else {
                var p: usize = 0;
                while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
                    p = p * 10 + (fmt[i] - '0');
                }
                precision = p;
            }
        }
        // Length modifier
        const Length = enum { default, long, long_long, size };
        var length: Length = .default;
        if (i < fmt.len) {
            switch (fmt[i]) {
                'h' => {
                    i += 1;
                    if (i < fmt.len and fmt[i] == 'h') i += 1;
                },
                'l' => {
                    i += 1;
                    if (i < fmt.len and fmt[i] == 'l') {
                        length = .long_long;
                        i += 1;
                    } else {
                        length = .long;
                    }
                },
                'z', 't', 'j' => {
                    length = .size;
                    i += 1;
                },
                else => {},
            }
        }
        if (i >= fmt.len) break;
        const spec = fmt[i];
        i += 1;
        const va = va_ptr orelse continue;
        switch (spec) {
            's' => {
                const ptr = @cVaArg(va, ?[*:0]const u8);
                const text: []const u8 = if (ptr) |s| std.mem.span(s) else "(null)";
                const slice = if (precision) |p| text[0..@min(p, text.len)] else text;
                writer.writeAll(slice) catch break;
            },
            'c' => {
                const ch: u8 = @truncate(@as(c_uint, @bitCast(@cVaArg(va, c_int))));
                writer.writeByte(ch) catch break;
            },
            'd', 'i' => {
                const val: i64 = switch (length) {
                    .default => @cVaArg(va, c_int),
                    .long => @cVaArg(va, c_long),
                    .long_long => @cVaArg(va, c_longlong),
                    .size => @cVaArg(va, isize),
                };
                writer.print("{d}", .{val}) catch break;
            },
            'u' => {
                const val: u64 = switch (length) {
                    .default => @cVaArg(va, c_uint),
                    .long => @cVaArg(va, c_ulong),
                    .long_long => @cVaArg(va, c_ulonglong),
                    .size => @cVaArg(va, usize),
                };
                writer.print("{d}", .{val}) catch break;
            },
            'x' => {
                const val: u64 = switch (length) {
                    .default => @cVaArg(va, c_uint),
                    .long => @cVaArg(va, c_ulong),
                    .long_long => @cVaArg(va, c_ulonglong),
                    .size => @cVaArg(va, usize),
                };
                writer.print("{x}", .{val}) catch break;
            },
            'X' => {
                const val: u64 = switch (length) {
                    .default => @cVaArg(va, c_uint),
                    .long => @cVaArg(va, c_ulong),
                    .long_long => @cVaArg(va, c_ulonglong),
                    .size => @cVaArg(va, usize),
                };
                writer.print("{X}", .{val}) catch break;
            },
            'o' => {
                const val: u64 = switch (length) {
                    .default => @cVaArg(va, c_uint),
                    .long => @cVaArg(va, c_ulong),
                    .long_long => @cVaArg(va, c_ulonglong),
                    .size => @cVaArg(va, usize),
                };
                writer.print("{o}", .{val}) catch break;
            },
            'p' => {
                const ptr = @cVaArg(va, ?*const anyopaque);
                writer.print("0x{x}", .{@intFromPtr(ptr)}) catch break;
            },
            'f', 'F', 'g', 'G', 'e', 'E' => {
                const val = @cVaArg(va, f64);
                writer.print("{d:.3}", .{val}) catch break;
            },
            else => {
                writer.writeByte('%') catch break;
                writer.writeByte(spec) catch break;
            },
        }
    }
    return writer.buffered().len;
}

/// A loaded plugin library. It stays loaded for the life of the process.
pub const Plugin = struct {
    library: std.DynLib,
    enumerate: *const fn (*?*const c.spa_handle_factory, *u32) callconv(.c) c_int,

    pub fn open(path: [:0]const u8) !Plugin {
        var library = std.DynLib.openZ(path) catch return error.PluginUnavailable;
        errdefer library.close();
        const enumerate = library.lookup(*const fn (*?*const c.spa_handle_factory, *u32) callconv(.c) c_int, "spa_handle_factory_enum") orelse return error.PluginUnavailable;
        return .{ .library = library, .enumerate = enumerate };
    }
    pub fn factory(self: *const Plugin, name: []const u8) ?*const c.spa_handle_factory {
        var index: u32 = 0;
        while (true) {
            var found: ?*const c.spa_handle_factory = null;
            if (self.enumerate(&found, &index) <= 0) return null;
            const candidate = found orelse continue;
            if (std.mem.eql(u8, std.mem.span(candidate.name), name)) return candidate;
        }
    }
};

/// Builds a spa_dict over NUL-terminated pairs that outlive it.
pub fn dict(items: []const c.spa_dict_item) c.spa_dict {
    return .{ .flags = 0, .n_items = @intCast(items.len), .items = if (items.len == 0) null else items.ptr };
}
pub fn lookup(d: ?*const c.spa_dict, key: []const u8) ?[:0]const u8 {
    const value = d orelse return null;
    const items = value.items orelse return null;
    for (items[0..value.n_items]) |item| if (std.mem.eql(u8, std.mem.span(item.key), key)) {
        return if (item.value) |text| std.mem.span(text) else null;
    };
    return null;
}

/// A device instantiated from a plugin factory, with one listener.
pub const Device = struct {
    allocator: std.mem.Allocator,
    memory: []align(16) u8,
    handle: *c.spa_handle,
    device: *c.spa_device,
    hook: c.spa_hook = std.mem.zeroes(c.spa_hook),
    listening: bool = false,

    pub fn create(a: std.mem.Allocator, factory: *const c.spa_handle_factory, info: *const c.spa_dict, support: []const c.spa_support) !*Device {
        const size = factory.get_size.?(factory, info);
        const memory = try a.alignedAlloc(u8, .@"16", @max(size, @sizeOf(c.spa_handle)));
        errdefer a.free(memory);
        @memset(memory, 0);
        const handle: *c.spa_handle = @ptrCast(memory.ptr);
        if (factory.init.?(factory, handle, info, support.ptr, @intCast(support.len)) < 0) return error.DeviceUnavailable;
        errdefer _ = handle.clear.?(handle);
        var iface: ?*anyopaque = null;
        if (handle.get_interface.?(handle, "Spa:Pointer:Interface:Device", &iface) < 0 or iface == null) return error.DeviceUnavailable;
        const self = try a.create(Device);
        self.* = .{ .allocator = a, .memory = memory, .handle = handle, .device = @ptrCast(@alignCast(iface.?)) };
        return self;
    }
    pub fn destroy(self: *Device) void {
        if (self.listening) {
            // spa_hook_remove
            if (self.hook.link.prev) |prev| prev.next = self.hook.link.next;
            if (self.hook.link.next) |next| next.prev = self.hook.link.prev;
            if (self.hook.removed) |removed| removed(&self.hook);
        }
        _ = self.handle.clear.?(self.handle);
        self.allocator.free(self.memory);
        self.allocator.destroy(self);
    }
    fn methods(self: *Device) *const c.spa_device_methods {
        return @ptrCast(@alignCast(self.device.iface.cb.funcs.?));
    }
    /// Registers the listener; the device reports its current state through it at once.
    pub fn listen(self: *Device, events: *const c.spa_device_events, data: ?*anyopaque) !void {
        if (self.methods().add_listener.?(self.device.iface.cb.data, &self.hook, events, data) < 0) return error.DeviceUnavailable;
        self.listening = true;
    }
    pub fn sync(self: *Device, seq: c_int) c_int {
        return self.methods().sync.?(self.device.iface.cb.data, seq);
    }
    pub fn enumParams(self: *Device, seq: c_int, id: u32, index: u32, max: u32, filter: ?*const c.spa_pod) c_int {
        return self.methods().enum_params.?(self.device.iface.cb.data, seq, id, index, max, filter);
    }
    pub fn setParam(self: *Device, id: u32, flags: u32, param: ?*const c.spa_pod) c_int {
        return self.methods().set_param.?(self.device.iface.cb.data, id, flags, param);
    }
};

/// The bytes of a POD, header included.
pub fn podBytes(pod: *const c.spa_pod) []const u8 {
    const bytes: [*]const u8 = @ptrCast(pod);
    return bytes[0 .. 8 + @as(usize, pod.size)];
}

test "loop timers fire in deadline order and can be cancelled" {
    const a = std.testing.allocator;
    const loop = try Loop.create(a, std.testing.io);
    defer loop.destroy();
    const Recorder = struct {
        var order: [4]u8 = undefined;
        var count: usize = 0;
        fn first(_: ?*anyopaque) void {
            order[count] = 1;
            count += 1;
        }
        fn second(_: ?*anyopaque) void {
            order[count] = 2;
            count += 1;
        }
    };
    Recorder.count = 0;
    _ = loop.timeout(5, Recorder.second, null);
    _ = loop.timeout(0, Recorder.first, null);
    const cancelled = loop.timeout(0, Recorder.second, null);
    loop.cancel(cancelled);
    while (Recorder.count < 2) try loop.iterate();
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, Recorder.order[0..2]);
}

test "SPA sources report readiness through the loop interface" {
    const a = std.testing.allocator;
    const loop = try Loop.create(a, std.testing.io);
    defer loop.destroy();
    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), std.os.linux.pipe(&fds));
    defer for (fds) |fd| {
        _ = std.os.linux.close(fd);
    };
    const Handler = struct {
        fn ready(source: *c.spa_source) callconv(.c) void {
            const hits: *u32 = @ptrCast(@alignCast(source.data.?));
            hits.* += 1;
        }
    };
    var hits: u32 = 0;
    var source = c.spa_source{ .loop = null, .func = &Handler.ready, .data = &hits, .fd = fds[0], .mask = IN, .rmask = 0, .priv = null };
    const loop_methods: *const c.spa_loop_methods = @ptrCast(@alignCast(loop.spa.iface.cb.funcs.?));
    try std.testing.expectEqual(@as(c_int, 0), loop_methods.add_source.?(loop.spa.iface.cb.data, &source));
    _ = std.os.linux.write(fds[1], "x", 1);
    try loop.iterate();
    try std.testing.expectEqual(@as(u32, 1), hits);
    try std.testing.expectEqual(IN, source.rmask & IN);
    try std.testing.expectEqual(@as(c_int, 0), loop_methods.remove_source.?(loop.spa.iface.cb.data, &source));
    try std.testing.expectEqual(@as(usize, 0), loop.watches.items.len);
}

test "SPA log formats printf messages without libc vsnprintf" {
    const Helper = struct {
        fn call(buf: [*]u8, cap: usize, fmt: [*:0]const u8, ...) callconv(.c) usize {
            var va = @cVaStart();
            defer @cVaEnd(&va);
            return formatPrintf(buf, cap, fmt, @ptrCast(&va));
        }
    };
    var buf: [256]u8 = undefined;
    const len = Helper.call(&buf, buf.len, "card %s #%d (0x%x, %zu, %.*s) %%", @as([*:0]const u8, "hw:0"), @as(c_int, -3), @as(c_uint, 0x2a), @as(usize, 99), @as(c_int, 4), @as([*:0]const u8, "abcdef"));
    try std.testing.expectEqualStrings("card hw:0 #-3 (0x2a, 99, abcd) %", buf[0..len]);
}
