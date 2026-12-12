//! Asynchronous logind actions. Result messages are valid for the callback only.
const std = @import("std");
const mainloop = @import("desktop-loop");
const dbus = @import("dbus");
const dbus_loop = @import("desktop-dbus-loop.zig");
const name = "org.freedesktop.login1";
const path = "/org/freedesktop/login1";
const manager = name ++ ".Manager";

pub const Action = enum { @"suspend", reboot, poweroff, logout };
pub const Result = union(enum) { success, cancelled, failure: []const u8 };
pub const Callback = *const fn (?*anyopaque, Result) void;

pub fn perform(environ: *const std.process.Environ.Map, allocator: std.mem.Allocator, loop: *mainloop.MainLoop, action: Action, callback: Callback, data: ?*anyopaque) ?*Job {
    const job = allocator.create(Job) catch {
        callback(data, .{ .failure = "Could not allocate session action" });
        return null;
    };
    job.* = .{ .allocator = allocator, .environ = environ, .loop = loop, .action = action, .callback = callback, .data = data };
    if (action == .logout) {
        if (environ.get("XDG_SESSION_ID")) |id| {
            if (id.len != 0) job.session_id = allocator.dupe(u8, id) catch {
                allocator.destroy(job);
                callback(data, .{ .failure = "Could not allocate session ID" });
                return null;
            };
        }
    }
    // Connect from the main loop, so a cancellation right after `perform` sends nothing.
    job.idle = loop.idle(job, Job.start);
    return job;
}

pub const Job = struct {
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    action: Action,
    idle: u32 = 0,
    cancelled: bool = false,
    callback: Callback,
    data: ?*anyopaque,
    source: ?*dbus_loop.Source = null,
    serial: u32 = 0,
    session_id: ?[]u8 = null,
    stage: enum { capability, session, action } = .capability,
    message: [512]u8 = @splat(0),

    pub fn cancel(self: *Job) void {
        if (self.cancelled) return;
        self.cancelled = true;
        if (self.idle != 0) _ = self.loop.remove(self.idle);
        self.idle = self.loop.idle(self, finishCancelled);
    }
    fn finish(self: *Job, result: Result) void {
        if (self.idle != 0) _ = self.loop.remove(self.idle);
        if (self.source) |source| {
            source.connection.cancel(self.serial);
            dbus_loop.release(source);
        }
        self.callback(self.data, result);
        if (self.session_id) |id| self.allocator.free(id);
        self.allocator.destroy(self);
    }
    fn fail(self: *Job, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.message, format, args) catch "Session action failed";
        self.finish(.{ .failure = text });
    }
    fn finishCancelled(self: *Job) bool {
        self.idle = 0;
        self.finish(.cancelled);
        return false;
    }
    fn start(self: *Job) bool {
        self.idle = 0;
        self.source = dbus_loop.acquire(self.allocator, self.loop.io, self.environ, self.loop, .system) catch |err| {
            self.fail("Could not connect to the system bus: {s}", .{@errorName(err)});
            return false;
        };
        if (self.action == .logout) {
            if (self.session_id) |id| {
                self.stage = .action;
                self.call(path, manager, "TerminateSession", .{@as([]const u8, id)}, 5000);
            } else {
                self.stage = .session;
                self.call(path, manager, "GetSessionByPID", .{@as(u32, @intCast(std.os.linux.getpid()))}, 5000);
            }
        } else {
            self.call(path, manager, switch (self.action) {
                .@"suspend" => "CanSuspend",
                .reboot => "CanReboot",
                .poweroff => "CanPowerOff",
                .logout => unreachable,
            }, .{}, 5000);
        }
        return false;
    }
    fn call(self: *Job, object: []const u8, interface: []const u8, method: []const u8, args: anytype, timeout: u32) void {
        const connection = self.source.?.connection;
        self.serial = connection.call(.{ .destination = name, .path = object, .interface = interface, .member = method }, args, timeout, &replied, self) catch |err| {
            self.fail("Could not call {s}: {s}", .{ method, @errorName(err) });
            return;
        };
    }
    fn replied(ptr: ?*anyopaque, reply: dbus.Reply) void {
        const self: *Job = @ptrCast(@alignCast(ptr));
        const message = switch (reply) {
            .ok => |value| value,
            .failed => |failure| return self.fail("{s}: {s}", .{ failure.name, failure.text }),
        };
        if (self.cancelled) return self.finish(.cancelled);
        switch (self.stage) {
            .action => self.finish(.success),
            .session => {
                const session = message.read(struct { dbus.ObjectPath }) catch return self.fail("Unexpected reply to GetSessionByPID", .{});
                self.stage = .action;
                self.call(session[0].value, name ++ ".Session", "Terminate", .{}, 5000);
            },
            .capability => {
                const value = message.read(struct { []const u8 }) catch return self.fail("Unexpected reply to the capability query", .{});
                const capability = value[0];
                if (!std.mem.eql(u8, capability, "yes") and !std.mem.eql(u8, capability, "challenge")) {
                    self.finish(.{ .failure = if (std.mem.eql(u8, capability, "na")) "This power action is not supported" else if (std.mem.eql(u8, capability, "no")) "This power action is not permitted" else "This power action is inhibited or unavailable" });
                    return;
                }
                self.stage = .action;
                self.call(path, manager, switch (self.action) {
                    .@"suspend" => "Suspend",
                    .reboot => "Reboot",
                    .poweroff => "PowerOff",
                    .logout => unreachable,
                }, .{true}, 120000);
            },
        }
    }
};
