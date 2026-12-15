//! Environment, loop and resources for unit tests, initialized in place.
const std = @import("std");
const MainLoop = @import("desktop-loop").MainLoop;
const Resources = @import("desktop-resources.zig").Resources;

pub const Env = struct {
    map: std.process.Environ.Map,
    loop: MainLoop,
    resources: Resources,

    pub fn init(self: *Env) !void {
        self.map = try std.testing.environ.createMap(std.testing.allocator);
        self.loop = .init(std.testing.allocator, std.testing.io);
        self.resources = .init(std.testing.allocator, std.testing.io, &self.map);
    }
    pub fn deinit(self: *Env) void {
        self.resources.deinit();
        self.loop.deinit();
        self.map.deinit();
    }
};
