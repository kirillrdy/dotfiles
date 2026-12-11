//! Direct sysfs backlight discovery, reading, and brightness changes.
const std = @import("std");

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

pub const Backend = struct {
    // Tests supply an isolated sysfs tree; the desktop uses /sys/class/backlight.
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

    fn readDevice(self: Backend, io: std.Io, name: []const u8) !Device {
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

    pub fn read(self: Backend, io: std.Io) !Device {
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

    fn writeLevel(self: Backend, io: std.Io, device: Device, level: u32) !Device {
        const name = std.mem.sliceTo(&device.name, 0);
        var path: [4096]u8 = undefined;
        const file_path = try std.fmt.bufPrint(&path, "{s}/{s}/brightness", .{ self.root, name });
        var file = std.Io.Dir.cwd().openFile(io, file_path, .{ .mode = .write_only, .follow_symlinks = false }) catch return error.SetBrightnessFailed;
        defer file.close(io);
        // Truncate regular files (test fixtures) while ignoring errors on sysfs attributes.
        file.setLength(io, 0) catch {};
        var text: [32]u8 = undefined;
        const value = try std.fmt.bufPrint(&text, "{d}\n", .{level});
        file.writeStreamingAll(io, value) catch return error.SetBrightnessFailed;
        return self.readDevice(io, name);
    }

    pub fn set(self: Backend, io: std.Io, percent: f64) !Device {
        const device = try self.read(io);
        return self.writeLevel(io, device, try device.level(percent));
    }

    pub fn step(self: Backend, io: std.Io, delta: i16) !Device {
        const device = try self.read(io);
        const target = std.math.clamp(device.percent() + @as(f64, @floatFromInt(delta)), 5, 100);
        return self.writeLevel(io, device, try device.level(target));
    }
};

fn validName(name: []const u8) bool {
    return name.len > 0 and name.len < 256 and name[0] != '.' and std.mem.indexOfScalar(u8, name, '/') == null and std.mem.indexOfScalar(u8, name, 0) == null and std.unicode.utf8ValidateSlice(name);
}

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
