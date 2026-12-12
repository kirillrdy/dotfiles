//! Native capture background; consent is exercised with real Wayland input.
const std = @import("std");
const desktop = @import("desktop");
const mainloop = desktop.mainloop;
const wire = desktop.window.wire;
const fixture_util = @import("fixture-util.zig");
var background: ?*wire.Client = null;
var color = [3]f64{ 1, 0, 0 };
fn draw(_: ?*anyopaque, target: wire.Pixels) void {
    var pixel: u32 = 0xff000000;
    for (color, [_]u5{ 16, 8, 0 }) |value, shift| pixel |= @as(u32, @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255))) << shift;
    @memset(target.pixels, pixel);
}
fn added(_: ?*anyopaque, output: *wire.Output) void {
    const surface = wire.Surface.createPixels(output, .{ .namespace = "capture-fixture", .layer = 0, .anchors = wire.top | wire.bottom | wire.left | wire.right }, &draw, null) catch @panic("background allocation");
    surface.show() catch @panic("background surface");
}
const dbus = desktop.dbus;
const dbus_loop = desktop.dbus_loop;
var bus: ?*dbus_loop.Source = null;
fn method(data: ?*anyopaque, message: *const dbus.Message) void {
    const resources: *desktop.Resources = @ptrCast(@alignCast(data.?));
    const connection = bus.?.connection;
    const args = message.read(struct { f64, f64, f64 }) catch return connection.replyError(message, "org.freedesktop.DBus.Error.InvalidArgs", "Expected (ddd)") catch {};
    color = .{ args[0], args[1], args[2] };
    if (background == null) {
        background = wire.Client.create(resources.allocator, resources.io, resources.environ, bus.?.loop, .{ .added = &added }, null) catch @panic("background client");
        background.?.start() catch @panic("background dispatch");
    }
    for (background.?.surfaces.items) |surface| surface.redraw();
    connection.reply(message, .{}) catch {};
}
pub fn main(ctx: fixture_util.Context) !void {
    var allocator: std.heap.DebugAllocator(.{}) = .init;
    defer if (allocator.deinit() == .leak) @panic("portal allocation leak");
    // The portal shares this connection, so tests reach the fixture at the portal's unique name.
    var resources: desktop.Resources = .init(allocator.allocator(), ctx.io, ctx.environ);
    defer resources.deinit();
    defer desktop.window.deinit(ctx.loop);
    const source = try dbus_loop.acquire(allocator.allocator(), ctx.io, ctx.environ, ctx.loop, .session);
    bus = source;
    defer dbus_loop.release(source);
    var introspection = try dbus.Introspection.parse(allocator.allocator(), "<node><interface name='org.dotfiles.CaptureFixture'><method name='Color'><arg type='d' direction='in'/><arg type='d' direction='in'/><arg type='d' direction='in'/></method></interface></node>");
    defer introspection.deinit();
    const registration = if (ctx.environ.get("DESKTOP_PORTAL_FIXTURE_CAPTURE") != null) try source.connection.exportObject("/org/dotfiles/CaptureFixture", &introspection.interfaces[0], &method, null, &resources) else 0;
    defer {
        if (registration != 0) source.connection.unregister(registration);
    }
    defer if (background) |client| client.destroy();
    const service = try desktop.portal.Service.create(allocator.allocator(), ctx.io, ctx.environ, ctx.loop, &resources, source.connection, null);
    defer service.destroy();
    var running = true;
    const term = ctx.loop.signal(mainloop.SIGTERM, &running, stop);
    const interrupt = ctx.loop.signal(mainloop.SIGINT, &running, stop);
    defer {
        _ = ctx.loop.remove(term);
        _ = ctx.loop.remove(interrupt);
    }
    while (running and !source.connection.closed) _ = ctx.loop.iteration(true);
}
fn stop(running: *bool) bool {
    running.* = false;
    return true;
}
