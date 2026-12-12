//! What the audio session remembers between runs: the default devices the
//! user chose, most recent first, and the volume and mute of each device
//! route. Stored as `key=value` lines in $XDG_STATE_HOME/desktop-audio/state.
const std = @import("std");

pub const Kind = enum {
    sink,
    source,
    pub fn key(self: Kind) []const u8 {
        return switch (self) {
            .sink => "default.configured.audio.sink",
            .source => "default.configured.audio.source",
        };
    }
};

pub const Route = struct { mute: bool, volumes: []f32 };

/// Remembered defaults beyond the current one, per kind.
const history_limit = 16;

pub const State = struct {
    allocator: std.mem.Allocator,
    /// Chosen node names, most recent first.
    defaults: [2]std.ArrayList([]u8) = .{ .empty, .empty },
    routes: std.StringArrayHashMapUnmanaged(Route) = .empty,

    pub fn deinit(self: *State) void {
        for (&self.defaults) |*list| {
            for (list.items) |name| self.allocator.free(name);
            list.deinit(self.allocator);
        }
        for (self.routes.keys(), self.routes.values()) |key, entry| {
            self.allocator.free(key);
            self.allocator.free(entry.volumes);
        }
        self.routes.deinit(self.allocator);
    }

    pub fn chosen(self: *const State, kind: Kind) []const []const u8 {
        return @ptrCast(self.defaults[@backingInt(kind)].items);
    }
    /// Records `name` as the newest choice; returns whether anything changed.
    pub fn choose(self: *State, kind: Kind, name: []const u8) !bool {
        const list = &self.defaults[@backingInt(kind)];
        if (list.items.len > 0 and std.mem.eql(u8, list.items[0], name)) return false;
        for (list.items, 0..) |existing, index| if (std.mem.eql(u8, existing, name)) {
            const moved = list.orderedRemove(index);
            try list.insert(self.allocator, 0, moved);
            return true;
        };
        const copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(copy);
        try list.insert(self.allocator, 0, copy);
        while (list.items.len > history_limit) self.allocator.free(list.pop().?);
        return true;
    }
    pub fn route(self: *const State, key: []const u8) ?Route {
        return self.routes.get(key);
    }
    /// Stores a route's levels; returns whether they differ from the stored ones.
    pub fn setRoute(self: *State, key: []const u8, mute: bool, volumes: []const f32) !bool {
        if (self.routes.getPtr(key)) |existing| {
            if (existing.mute == mute and std.mem.eql(f32, existing.volumes, volumes)) return false;
            const copy = try self.allocator.dupe(f32, volumes);
            self.allocator.free(existing.volumes);
            existing.* = .{ .mute = mute, .volumes = copy };
            return true;
        }
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        const copy = try self.allocator.dupe(f32, volumes);
        errdefer self.allocator.free(copy);
        try self.routes.put(self.allocator, owned_key, .{ .mute = mute, .volumes = copy });
        return true;
    }

    /// Reads this module's own format.
    pub fn parse(self: *State, text: []const u8) !void {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            const key = line[0..equals];
            const value = line[equals + 1 ..];
            if (value.len == 0) continue;
            inline for (.{ Kind.sink, Kind.source }) |kind| {
                if (std.mem.eql(u8, key, kind.key())) {
                    const list = &self.defaults[@backingInt(kind)];
                    if (list.items.len < history_limit) try list.append(self.allocator, try self.allocator.dupe(u8, value));
                }
            }
            if (std.mem.startsWith(u8, key, "route.")) {
                var fields = std.mem.tokenizeScalar(u8, value, ' ');
                const mute = std.mem.eql(u8, fields.next() orelse continue, "mute");
                var volumes: [64]f32 = undefined;
                var count: usize = 0;
                while (fields.next()) |field| {
                    if (count == volumes.len) break;
                    const volume = std.fmt.parseFloat(f32, field) catch break;
                    if (!std.math.isFinite(volume) or volume < 0) break;
                    volumes[count] = volume;
                    count += 1;
                }
                _ = try self.setRoute(key["route.".len..], mute, volumes[0..count]);
            }
        }
    }
    pub fn serialize(self: *const State, writer: *std.Io.Writer) !void {
        inline for (.{ Kind.sink, Kind.source }) |kind| {
            for (self.chosen(kind)) |name| try writer.print("{s}={s}\n", .{ kind.key(), name });
        }
        for (self.routes.keys(), self.routes.values()) |key, value| {
            try writer.print("route.{s}={s}", .{ key, if (value.mute) "mute" else "on" });
            for (value.volumes) |volume| try writer.print(" {d}", .{volume});
            try writer.writeByte('\n');
        }
    }
};

test "choices move to the front without duplicates and survive a round trip" {
    const allocator = std.testing.allocator;
    var state = State{ .allocator = allocator };
    defer state.deinit();
    try std.testing.expect(try state.choose(.sink, "speakers"));
    try std.testing.expect(try state.choose(.sink, "headphones"));
    try std.testing.expect(!try state.choose(.sink, "headphones"));
    try std.testing.expect(try state.choose(.sink, "speakers"));
    try std.testing.expectEqual(@as(usize, 2), state.chosen(.sink).len);
    try std.testing.expectEqualStrings("speakers", state.chosen(.sink)[0]);
    try std.testing.expect(try state.setRoute("alsa_card.x:output:analog-output-speaker", false, &.{ 0.25, 0.5 }));
    try std.testing.expect(!try state.setRoute("alsa_card.x:output:analog-output-speaker", false, &.{ 0.25, 0.5 }));
    try std.testing.expect(try state.setRoute("alsa_card.x:input:analog-input-mic", true, &.{1}));

    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try state.serialize(&writer);
    var copy = State{ .allocator = allocator };
    defer copy.deinit();
    try copy.parse(writer.buffered());
    try std.testing.expectEqualStrings("speakers", copy.chosen(.sink)[0]);
    try std.testing.expectEqualStrings("headphones", copy.chosen(.sink)[1]);
    const speaker = copy.route("alsa_card.x:output:analog-output-speaker").?;
    try std.testing.expect(!speaker.mute);
    try std.testing.expectEqualSlices(f32, &.{ 0.25, 0.5 }, speaker.volumes);
    try std.testing.expect(copy.route("alsa_card.x:input:analog-input-mic").?.mute);
}
