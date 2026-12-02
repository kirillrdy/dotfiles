//! Shared backlight discovery and asynchronous, session-authorized brightness changes.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const mainloop = @import("desktop-loop.zig");
const dbus = @import("dbus");
// Test builds account for service state and asynchronous callback allocations.

pub const Device = struct {
    name: [256:0]u8 = @splat(0),
    current: u32,
    maximum: u32,
    priority: u8 = 0,
    pub fn percent(self: Device) f64 {
        return @as(f64, @floatFromInt(self.current)) / @as(f64, @floatFromInt(self.maximum)) * 100;
    }
    pub fn level(self: Device, percent_value: f64) !u32 {
        if (!std.math.isFinite(percent_value)) return error.InvalidBrightness;
        const percent_clamped = std.math.clamp(percent_value, 1, 100);
        return @max(1, @as(u32, @intFromFloat(@round(percent_clamped * @as(f64, @floatFromInt(self.maximum)) / 100))));
    }
};
pub const Action = union(enum) { read, set: f64, step: i16 };
pub const Result = union(enum) { value: Device, failure: anyerror };
pub const Callback = *const fn (?*anyopaque, Result) void;

pub const Backend = struct {
    // Tests supply an isolated sysfs tree. Writes always go through logind, never this path.
    root: [:0]const u8 = "/sys/class/backlight",
    fn attribute(self: Backend, io: std.Io, name: []const u8, field: []const u8, buffer: []u8) ![]const u8 {
        var path: [4096]u8 = undefined;
        const file_path = try std.fmt.bufPrint(&path, "{s}/{s}/{s}", .{ self.root, name, field });
        var file = std.Io.Dir.cwd().openFile(io, file_path, .{ .follow_symlinks = false }) catch return error.BacklightUnavailable;
        defer file.close(io);
        var bufs = [_][]u8{buffer};
        const size = file.readStreaming(io, &bufs) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return error.InvalidBacklight,
        };
        if (size == buffer.len) return error.InvalidBacklight;
        return std.mem.trim(u8, buffer[0..size], " \t\r\n");
    }
    pub fn readDevice(self: Backend, io: std.Io, name: []const u8) !Device {
        if (!validName(name)) return error.InvalidDeviceName;
        var buffer: [64]u8 = undefined;
        const maximum = std.fmt.parseInt(u32, try self.attribute(io, name, "max_brightness", &buffer), 10) catch return error.InvalidBacklight;
        const current = std.fmt.parseInt(u32, try self.attribute(io, name, "brightness", &buffer), 10) catch return error.InvalidBacklight;
        if (maximum == 0 or current > maximum) return error.InvalidBacklight;
        const kind = self.attribute(io, name, "type", &buffer) catch "";
        var device = Device{ .current = current, .maximum = maximum, .priority = if (std.mem.eql(u8, kind, "firmware")) 3 else if (std.mem.eql(u8, kind, "platform")) 2 else if (std.mem.eql(u8, kind, "raw")) 1 else 0 };
        @memcpy(device.name[0..name.len], name);
        return device;
    }
    pub fn discover(self: Backend, io: std.Io) !Device {
        var dir = std.Io.Dir.cwd().openDir(io, self.root, .{ .iterate = true }) catch return error.NoBacklight;
        defer dir.close(io);
        var iterator = dir.iterate();
        var selected: ?Device = null;
        while (iterator.next(io) catch null) |entry| {
            const name = entry.name;
            if (!validName(name)) continue;
            const device = self.readDevice(io, name) catch continue;
            if (selected == null or device.priority > selected.?.priority or (device.priority == selected.?.priority and std.mem.order(u8, name, std.mem.sliceTo(&selected.?.name, 0)) == .lt)) selected = device;
        }
        return selected orelse error.NoBacklight;
    }
    pub fn start(self: Backend, environ: *Environment, a: std.mem.Allocator, action: Action, cancel: *mainloop.Cancellable, callback: Callback, context: ?*anyopaque) void {
        const job = a.create(Job) catch @panic("out of memory");
        job.* = .{ .allocator = a, .environ = environ, .backend = self, .action = action, .cancel = cancel, .callback = callback, .context = context };
        _ = cancel.ref();
        job.read();
    }
};
fn validName(name: []const u8) bool {
    return name.len > 0 and name.len < 256 and name[0] != '.' and std.mem.indexOfScalar(u8, name, '/') == null and std.mem.indexOfScalar(u8, name, 0) == null and std.unicode.utf8ValidateSlice(name);
}
const Job = struct {
    allocator: std.mem.Allocator,
    environ: *Environment,
    backend: Backend,
    action: Action,
    cancel: *mainloop.Cancellable,
    callback: Callback,
    context: ?*anyopaque,
    device: Device = undefined,
    failure: ?anyerror = null,
    written: bool = false,
    fn read(self: *Job) void {
        self.cancel.loop.background(self, readWork, readDone);
    }
    fn readWork(self: *Job) void {
        self.device = (if (self.written) self.backend.readDevice(self.cancel.loop.io, std.mem.sliceTo(&self.device.name, 0)) else self.backend.discover(self.cancel.loop.io)) catch |err| {
            self.failure = err;
            return;
        };
    }
    fn readDone(self: *Job) void {
        if (self.failure) |err| return self.finish(.{ .failure = err });
        if (self.written or self.action == .read) return self.finish(.{ .value = self.device });
        const percent = switch (self.action) {
            .read => unreachable,
            .set => |value| value,
            .step => |delta| std.math.clamp(self.device.percent() + @as(f64, @floatFromInt(delta)), 5, 100),
        };
        const level = self.device.level(percent) catch |err| return self.finish(.{ .failure = err });
        const name: []const u8 = std.mem.sliceTo(&self.device.name, 0);
        @import("desktop-dbus-loop.zig").request(self.allocator, self.cancel.loop.io, self.environ, self.cancel.loop, .system, .{ .destination = "org.freedesktop.login1", .path = "/org/freedesktop/login1/session/auto", .interface = "org.freedesktop.login1.Session", .member = "SetBrightness" }, .{ "backlight", name, level }, 2000, self.cancel, &writeDone, self);
    }
    fn writeDone(data: ?*anyopaque, reply: dbus.Reply) void {
        const self: *Job = @ptrCast(@alignCast(data));
        switch (reply) {
            .ok => {
                self.written = true;
                self.read();
            },
            .failed => |failure| {
                const cancelled = self.cancel.isCancelled();
                if (!cancelled) std.log.warn("backlight: {s}: {s}", .{ failure.name, failure.text });
                self.finish(.{ .failure = if (cancelled) error.Cancelled else error.SetBrightnessFailed });
            },
        }
    }
    fn finish(self: *Job, result: Result) void {
        self.callback(self.context, result);
        self.cancel.unref();
        self.allocator.destroy(self);
    }
};

test "brightness rounding, limits and invalid numbers" {
    const device = Device{ .current = 80, .maximum = 400 };
    try std.testing.expectEqual(@as(f64, 20), device.percent());
    try std.testing.expectEqual(@as(u32, 4), try device.level(0));
    try std.testing.expectEqual(@as(u32, 400), try device.level(1000));
    try std.testing.expectEqual(@as(u32, 134), try device.level(33.5));
    try std.testing.expectEqual(@as(u32, 1), try (Device{ .current = 1, .maximum = 2 }).level(1));
    try std.testing.expectError(error.InvalidBrightness, device.level(std.math.nan(f64)));
    try std.testing.expectError(error.InvalidBrightness, device.level(std.math.inf(f64)));
    for ([_][]const u8{ "", "..", "../intel", "intel/brightness", ".hidden" }) |name| try std.testing.expect(!validName(name));
}
