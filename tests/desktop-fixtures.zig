//! Multi-call dispatcher for isolated desktop test fixtures.
const std = @import("std");
const desktop = @import("desktop");
const fixture_util = @import("fixture-util.zig");

const Entry = struct {
    name: []const u8,
    run: *const fn (fixture_util.Context) anyerror!void,
};

const entries = [_]Entry{
    .{ .name = "desktop-decoration-fixture", .run = @import("desktop-decoration-fixture.zig").main },
    .{ .name = "desktop-window-fixture", .run = @import("desktop-window-fixture.zig").main },
    .{ .name = "desktop-secrets-fixture", .run = @import("desktop-secrets-fixture.zig").main },
    .{ .name = "desktop-portal-fixture", .run = @import("desktop-portal-fixture.zig").main },
    .{ .name = "desktop-portal-chooser-fixture", .run = @import("desktop-portal-chooser-fixture.zig").main },
    .{ .name = "desktop-portal-video-fixture", .run = @import("desktop-portal-video-fixture.zig").main },
    .{ .name = "desktop-pointer-fixture", .run = @import("desktop-pointer-fixture.zig").main },
    .{ .name = "desktop-battery-fixture", .run = @import("desktop-battery-fixture.zig").main },
    .{ .name = "desktop-audio-fixture", .run = @import("desktop-audio-fixture.zig").main },
    .{ .name = "desktop-backlight-fixture", .run = @import("desktop-backlight-fixture.zig").main },
    .{ .name = "desktop-network-fixture", .run = @import("desktop-network-fixture.zig").main },
    .{ .name = "desktop-idle-fixture", .run = @import("desktop-idle-fixture.zig").main },
    .{ .name = "desktop-lock-fixture", .run = @import("desktop-lock-fixture.zig").main },
    .{ .name = "desktop-apps-fixture", .run = @import("desktop-apps-fixture.zig").main },
    .{ .name = "desktop-dash-fixture", .run = @import("desktop-dash-fixture.zig").main },
    .{ .name = "desktop-widgets-fixture", .run = @import("desktop-widgets-fixture.zig").main },
    .{ .name = "desktop-switcher-fixture", .run = @import("desktop-switcher-fixture.zig").main },
    .{ .name = "desktop-settings-fixture", .run = @import("desktop-settings-fixture.zig").main },
    .{ .name = "desktop-askpass-fixture", .run = @import("desktop-askpass-fixture.zig").main },
    .{ .name = "desktop-screenshot-fixture", .run = @import("desktop-screenshot-fixture.zig").main },
    .{ .name = "desktop-command-fixture", .run = @import("desktop-command-fixture.zig").main },
    .{ .name = "desktop-notifications-fixture", .run = @import("desktop-notifications-fixture.zig").main },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 2 and std.mem.eql(u8, args[1], "--list")) {
        for (entries) |entry| fixture_util.printOut(init.io, "{s}\n", .{entry.name});
        return;
    }
    const prog = if (args.len > 0) std.fs.path.basename(args[0]) else "";
    var environment: desktop.env.Environment = .init(init.gpa, init.minimal.environ);
    defer environment.deinit();
    var loop: desktop.mainloop.MainLoop = .init(init.gpa, init.io);
    defer loop.deinit();
    const ctx: fixture_util.Context = .{ .gpa = init.gpa, .io = init.io, .arena = arena, .environ = &environment, .loop = &loop, .args = args };
    inline for (entries) |entry| {
        if (std.mem.eql(u8, prog, entry.name)) return entry.run(ctx);
    }
    return error.UnknownFixture;
}
