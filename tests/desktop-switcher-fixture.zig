//! Native Wayland windows for private compositor tests.
const std = @import("std");
const desktop = @import("desktop");
const wire = desktop.window.wire;
const fixture_util = @import("fixture-util.zig");

const State = struct {
    io: std.Io,
    title: [:0]const u8,
    surface: ?*wire.Surface = null,
    frame: u32 = 0,
    closed: bool = false,

    fn paint(self: *State, pixels: wire.Pixels) void {
        @memset(pixels.pixels, 0xff245b98 +% self.frame);
    }
    fn close(self: *State) void {
        self.closed = true;
    }
    fn focus(self: *State, _: *wire.Surface, active: bool) void {
        if (active) @import("fixture-util.zig").printOut(self.io, "{d} {s}\n", .{ std.Io.Clock.awake.now(self.io).toMicroseconds(), self.title });
    }
    fn animate(self: *State) bool {
        self.frame +%= 0x00030507;
        if (self.surface) |surface| surface.redraw();
        return true;
    }
};

pub fn main(ctx: fixture_util.Context) !void {
    if (ctx.args.len != 3) return error.InvalidArguments;
    var state: State = .{ .io = ctx.io, .title = ctx.args[2] };
    const client = try wire.Client.createInteractive(ctx.gpa, ctx.io, ctx.environ, ctx.loop, .{}, &state);
    defer client.destroy();
    if (client.outputs.items.len == 0) return error.NoOutputs;
    const surface = try wire.Surface.createPixels(client.outputs.items[0], .{ .namespace = ctx.args[1], .title = ctx.args[2], .role = .toplevel, .width = 640, .height = 420, .interactive = true, .cursor = .arrow }, desktop.mainloop.erase(State.paint), &state);
    state.surface = surface;
    surface.input = .{ .focus = desktop.mainloop.erase(State.focus) };
    surface.close = desktop.mainloop.erase(State.close);
    const timer = if (ctx.environ.get("DESKTOP_FIXTURE_ANIMATE") != null) ctx.loop.timeout(100, &state, State.animate) else 0;
    defer if (timer != 0) {
        _ = ctx.loop.remove(timer);
    };
    try client.start();
    try surface.show();
    while (!state.closed) _ = ctx.loop.iteration(true);
}
