//! Default audio devices through PipeWire metadata, without a client plugin.
const std = @import("std");

const Device = struct { name: []const u8 };
fn decode(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Device) {
    // Metadata comes from another client; bound parser allocations.
    if (bytes.len > 64 * 1024) return error.InvalidDefaultDevice;
    return std.json.parseFromSlice(Device, allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}
pub fn encode(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const json = try std.json.Stringify.valueAlloc(allocator, Device{ .name = name }, .{});
    defer allocator.free(json);
    return allocator.dupe(u8, json);
}

pub const Defaults = struct {
    output: ?[]u8 = null,
    input: ?[]u8 = null,
    pub fn deinit(self: *Defaults, allocator: std.mem.Allocator) void {
        if (self.output) |value| allocator.free(value);
        if (self.input) |value| allocator.free(value);
        self.* = .{};
    }
    pub fn name(self: *const Defaults, output: bool) ?[]const u8 {
        return if (output) self.output else self.input;
    }
    pub fn update(self: *Defaults, allocator: std.mem.Allocator, subject: u32, key: ?[]const u8, kind: ?[]const u8, json: ?[]const u8) bool {
        if (subject != 0) return false;
        if (key == null) {
            const changed = self.output != null or self.input != null;
            self.deinit(allocator);
            return changed;
        }
        const target = if (std.mem.eql(u8, key.?, "default.audio.sink")) &self.output else if (std.mem.eql(u8, key.?, "default.audio.source")) &self.input else return false;
        var replacement: ?[]u8 = null;
        if (json != null and kind != null and std.mem.eql(u8, kind.?, "Spa:String:JSON")) {
            if (decode(allocator, json.?)) |device| {
                defer device.deinit();
                replacement = allocator.dupe(u8, device.value.name) catch return false;
            } else |_| {}
        }
        if (target.* != null and replacement != null and std.mem.eql(u8, target.*.?, replacement.?)) {
            allocator.free(replacement.?);
            return false;
        }
        const changed = target.* != null or replacement != null;
        if (target.*) |old| allocator.free(old);
        target.* = replacement;
        return changed;
    }
};

test "default device metadata handles escaping, unknown fields and invalid names" {
    const allocator = std.testing.allocator;
    const name = "speakers \"USB\" \\ output\n日本語";
    const json = try encode(allocator, name);
    defer allocator.free(json);
    const device = try decode(allocator, json);
    defer device.deinit();
    try std.testing.expectEqualStrings(name, device.value.name);
    const extra = try decode(allocator, "{\"other\":42,\"name\":\"sink\"}");
    defer extra.deinit();
    try std.testing.expectEqualStrings("sink", extra.value.name);
    try std.testing.expectError(error.MissingField, decode(allocator, "{}"));
    try std.testing.expectError(error.UnexpectedToken, decode(allocator, "{\"name\":42}"));
    try std.testing.expectError(error.InvalidDefaultDevice, decode(allocator, &@as([65537]u8, @splat(' '))));
}

test "metadata updates replace and clear only the selected default" {
    const allocator = std.testing.allocator;
    var defaults: Defaults = .{};
    defer defaults.deinit(allocator);
    try std.testing.expect(defaults.update(allocator, 0, "default.audio.sink", "Spa:String:JSON", "{\"name\":\"speakers\"}"));
    try std.testing.expect(defaults.update(allocator, 0, "default.audio.source", "Spa:String:JSON", "{\"name\":\"mic\"}"));
    try std.testing.expect(!defaults.update(allocator, 1, null, null, null));
    try std.testing.expect(!defaults.update(allocator, 0, "default.audio.sink", "Spa:String:JSON", "{\"name\":\"speakers\"}"));
    try std.testing.expect(defaults.update(allocator, 0, "default.audio.sink", "wrong", "{}"));
    try std.testing.expect(defaults.name(true) == null);
    try std.testing.expectEqualStrings("mic", defaults.name(false).?);
    try std.testing.expect(defaults.update(allocator, 0, null, null, null));
    try std.testing.expect(defaults.name(false) == null);
}
