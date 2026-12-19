//! Drives a native D-Bus connection from a MainLoop.
//!
//! Owners may destroy a source from inside any of its callbacks; teardown is
//! then deferred until the connection has finished dispatching.
const std = @import("std");
const mainloop = @import("desktop-loop");
const dbus = @import("dbus");

pub const Source = struct {
    allocator: std.mem.Allocator,
    loop: *mainloop.MainLoop,
    connection: *dbus.Connection,
    watch: u32 = 0,
    timer: u32 = 0,
    backlog: u32 = 0,
    busy: u32 = 0,
    refs: u32 = 1,
    dying: bool = false,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, bus: dbus.Bus) !*Source {
        const connection = try dbus.Connection.open(allocator, io, environ, bus);
        errdefer connection.close();
        const self = try allocator.create(Source);
        self.* = .{ .allocator = allocator, .loop = loop, .connection = connection };
        connection.on_schedule = mainloop.erase(scheduled);
        connection.on_backlog = mainloop.erase(backlogged);
        connection.schedule_context = self;
        self.watch = loop.watch(connection.getFd(), self, readable);
        return self;
    }

    pub fn destroy(self: *Source) void {
        if (self.busy > 0) {
            self.dying = true;
            return;
        }
        self.finalize();
    }
    fn finalize(self: *Source) void {
        self.loop.cancel(&self.watch);
        self.loop.cancel(&self.timer);
        self.loop.cancel(&self.backlog);
        self.connection.close();
        self.allocator.destroy(self);
    }

    fn readable(self: *Source, _: i32, condition: u32) bool {
        self.busy += 1;
        var keep = condition & (std.posix.POLL.ERR | std.posix.POLL.HUP) == 0;
        self.connection.readAndDispatch() catch {
            keep = false;
        };
        if (!keep) {
            self.watch = 0;
            self.connection.disconnect();
        }
        return self.leave() and keep;
    }

    fn backlogged(self: *Source) void {
        if (self.backlog == 0 and !self.dying) self.loop.later(&self.backlog, self, drain);
    }
    fn drain(self: *Source) void {
        self.busy += 1;
        self.connection.dispatchPending() catch self.connection.disconnect();
        _ = self.leave();
    }
    fn scheduled(self: *Source) void {
        if (!self.dying) self.arm();
    }
    fn leave(self: *Source) bool {
        self.busy -= 1;
        if (self.dying) {
            self.finalize();
            return false;
        }
        self.arm();
        return true;
    }
    fn arm(self: *Source) void {
        self.loop.cancel(&self.timer);
        const remaining = self.connection.nextTimeout() orelse return;
        self.loop.after(&self.timer, @intCast(@min(remaining + 1, std.math.maxInt(u32))), self, expired);
    }
    fn expired(self: *Source) void {
        self.busy += 1;
        _ = self.connection.expire();
        _ = self.leave();
    }
};

fn sharedKey(comptime bus: dbus.Bus) []const u8 {
    return "desktop-dbus-loop." ++ @tagName(bus);
}

pub fn acquire(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, bus: dbus.Bus) !*Source {
    switch (bus) {
        inline else => |known| {
            const key = comptime sharedKey(known);
            if (loop.getShared(Source, key)) |source| if (!source.connection.closed) {
                source.refs += 1;
                return source;
            };
            const source = try Source.open(allocator, io, environ, loop, bus);
            errdefer source.destroy();
            try loop.setShared(key, source);
            return source;
        },
    }
}
pub fn release(source: *Source) void {
    source.refs -= 1;
    if (source.refs > 0) return;
    inline for (comptime std.enums.values(dbus.Bus)) |bus| {
        const key = comptime sharedKey(bus);
        if (source.loop.getShared(Source, key) == source) source.loop.removeShared(key);
    }
    source.destroy();
}

pub fn request(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, bus: dbus.Bus, target: dbus.Connection.Call, args: anytype, timeout_ms: u32, handler: dbus.ReplyHandler, context: ?*anyopaque) ?*Request {
    const self = allocator.create(Request) catch {
        handler(context, .{ .failed = .{ .name = "org.freedesktop.DBus.Error.NoMemory", .text = "Out of memory" } });
        return null;
    };
    self.* = .{ .allocator = allocator, .loop = loop, .handler = handler, .context = context };
    const source = Source.open(allocator, io, environ, loop, bus) catch {
        self.later(.unreachable_bus);
        return self;
    };
    self.source = source;
    self.serial = source.connection.call(target, args, timeout_ms, mainloop.erase(Request.replied), self) catch {
        self.later(.send_failed);
        return self;
    };
    return self;
}

pub const Request = struct {
    allocator: std.mem.Allocator,
    loop: *mainloop.MainLoop,
    handler: dbus.ReplyHandler,
    context: ?*anyopaque,
    source: ?*Source = null,
    serial: u32 = 0,
    idle: u32 = 0,
    outcome: enum { cancelled, unreachable_bus, send_failed } = .cancelled,

    pub fn cancel(self: *Request) void {
        self.loop.cancel(&self.idle);
        self.later(.cancelled);
    }

    fn later(self: *Request, outcome: @TypeOf(self.outcome)) void {
        self.outcome = outcome;
        self.loop.later(&self.idle, self, deferred);
    }
    fn deferred(self: *Request) void {
        self.finish(.{ .failed = switch (self.outcome) {
            .cancelled => .{ .name = "Cancelled", .text = "The request was cancelled" },
            .unreachable_bus => .{ .name = "org.freedesktop.DBus.Error.NoServer", .text = "Could not connect to the message bus" },
            .send_failed => .{ .name = "org.freedesktop.DBus.Error.Disconnected", .text = "Could not send the request" },
        } });
    }
    fn replied(self: *Request, reply: dbus.Reply) void {
        self.serial = 0;
        if (self.idle != 0) return;
        self.finish(reply);
    }
    fn finish(self: *Request, reply: dbus.Reply) void {
        self.loop.cancel(&self.idle);
        if (self.source) |source| {
            if (self.serial != 0) source.connection.cancel(self.serial);
            source.destroy();
        }
        self.handler(self.context, reply);
        self.allocator.destroy(self);
    }
};

pub fn ignore(_: ?*anyopaque, _: dbus.Reply) void {}

pub fn notify(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, app_name: []const u8, icon: []const u8, summary: []const u8, body: []const u8, urgency: ?u8) void {
    const Hints = dbus.Dict([]const u8, dbus.Value);
    const entries = [_]Hints.Entry{.{ .key = "urgency", .value = .{ .byte = urgency orelse 1 } }};
    const hints: Hints = .{ .entries = if (urgency != null) &entries else &.{} };
    _ = request(allocator, io, environ, loop, .session, .{ .destination = "org.freedesktop.Notifications", .path = "/org/freedesktop/Notifications", .interface = "org.freedesktop.Notifications", .member = "Notify" }, .{ app_name, @as(u32, 0), icon, summary, body, @as([]const []const u8, &.{}), hints, @as(i32, -1) }, 3000, &ignore, null);
}

pub fn commandXml(comptime name: []const u8) []const u8 {
    return "<node><interface name='" ++ name ++ "'><method name='Command'><arg type='as' direction='in'/></method></interface></node>";
}
pub fn forwardCommand(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, name: []const u8, path: []const u8, args: []const []const u8) error{ NoSessionBus, SessionNotRunning }!void {
    const connection = dbus.Connection.open(allocator, io, environ, .session) catch return error.NoSessionBus;
    defer connection.close();
    const result = connection.callBlockingRaw(.{ .destination = name, .path = path, .interface = name, .member = "Command", .no_auto_start = true }, .{args}, 120000) catch return error.NoSessionBus;
    defer result.deinit();
    const reply = result.message();
    if (reply.kind != .@"error") return;
    const error_name = reply.error_name orelse "";
    if (std.mem.eql(u8, error_name, "org.freedesktop.DBus.Error.ServiceUnknown") or std.mem.eql(u8, error_name, "org.freedesktop.DBus.Error.NameHasNoOwner")) return error.SessionNotRunning;
    std.debug.print("desktop-zig: {s}\n", .{reply.errorText()});
    std.process.exit(1);
}
