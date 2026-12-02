//! Native Wayland windows for private compositor tests.
const std = @import("std");
const Environment = @import("desktop").env.Environment;
const desktop = @import("desktop");
const mainloop = @import("desktop").mainloop;
const wire = desktop.window.wire;

const State = struct {
    io: std.Io,
    title: [:0]const u8,
    surface: ?*wire.Surface = null,
    frame: u32 = 0,
    closed: bool = false,

    fn output(_: ?*anyopaque, _: *wire.Output) void {}
    fn paint(ptr: ?*anyopaque, pixels: wire.Pixels) void {
        const self: *State = @ptrCast(@alignCast(ptr));
        @memset(pixels.pixels, 0xff245b98 +% self.frame);
    }
    fn close(ptr: ?*anyopaque) void {
        @as(*State, @ptrCast(@alignCast(ptr))).closed = true;
    }
    fn focus(ptr: ?*anyopaque, _: *wire.Surface, active: bool) void {
        const self: *State = @ptrCast(@alignCast(ptr));
        if (active) @import("fixture-util.zig").printOut(self.io, "{d} {s}\n", .{ std.Io.Clock.awake.now(self.io).toMicroseconds(), self.title });
    }
    fn animate(self: *State) bool {
        self.frame +%= 0x00030507;
        if (self.surface) |surface| surface.redraw();
        return true;
    }
};

pub fn main(init: std.process.Init) !void {
    var process_environment: Environment = .init(init.gpa, init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var fixture_loop: mainloop.MainLoop = .init(init.gpa, init.io);
    defer fixture_loop.deinit();
    const loop = &fixture_loop;
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 3) return error.InvalidArguments;
    var state: State = .{ .io = init.io, .title = args[2] };
    const client = try wire.Client.createInteractive(init.gpa, init.io, environ, loop, .{ .added = &State.output, .removed = &State.output }, &state);
    defer client.destroy();
    if (client.outputs.items.len == 0) return error.NoOutputs;
    const surface = try wire.Surface.createPixels(client.outputs.items[0], .{ .namespace = args[1], .title = args[2], .role = .toplevel, .width = 640, .height = 420, .interactive = true, .cursor = .arrow }, &State.paint, &state);
    state.surface = surface;
    surface.input = .{ .focus = &State.focus };
    surface.close = &State.close;
    const timer = if (environ.get("DESKTOP_FIXTURE_ANIMATE") != null) loop.timeout(100, &state, State.animate) else 0;
    defer if (timer != 0) {
        _ = loop.remove(timer);
    };
    try client.start();
    try surface.show();
    while (!state.closed) _ = loop.iteration(true);
}
