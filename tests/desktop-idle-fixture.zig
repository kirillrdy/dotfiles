//! The session's idle service with the compositor in the same process, as in the session.
const std = @import("std");
const desktop = @import("desktop");
const idle = desktop.idle;
const fixture_util = @import("fixture-util.zig");
var service_ptr: ?*idle.Service = null;
var audio_inhibited = false;
/// The lock screen's fixture password.
fn authenticate(_: [*:0]const u8, password: [*:0]const u8) bool {
    const success = std.mem.eql(u8, std.mem.span(password), "fixture-password");
    std.debug.print("fixture-auth: {s}\n", .{if (success) "accepted" else "rejected"});
    return success;
}
fn toggleAudio(_: void) bool {
    audio_inhibited = !audio_inhibited;
    if (service_ptr) |service| service.setAudioInhibited(audio_inhibited);
    return true;
}
pub fn main(ctx: fixture_util.Context) !void {
    const session = ctx.args.len == 3 and std.mem.eql(u8, ctx.args[2], "--session");
    if (ctx.args.len != 2 and !session) return error.ExpectedTimeout;
    var resources: desktop.Resources = .init(ctx.gpa, std.heap.page_allocator, ctx.io, ctx.environ);
    defer resources.deinit();
    const compositor = try desktop.compositor.Handle.start(ctx.gpa, ctx.io, ctx.environ, ctx.loop, &resources, .headless);
    defer {
        compositor.stop();
        while (ctx.loop.iteration(false)) {}
    }
    // The checks drive input and the lock screen through this display.
    std.debug.print("display: {s}\n", .{ctx.environ.get("WAYLAND_DISPLAY").?});
    const service = try idle.Service.create(ctx.gpa, ctx.io, ctx.environ, ctx.loop, &resources, .{
        .timeout_ms = try std.fmt.parseInt(u32, ctx.args[1], 10),
        .authenticator = authenticate,
        .session_inhibit = session,
    });
    service_ptr = service;
    const usr1 = ctx.loop.signal(@as(c_int, @intCast(@backingInt(std.posix.SIG.USR1))), {}, toggleAudio);
    defer _ = ctx.loop.remove(usr1);
    fixture_util.runUntilTerm(ctx.loop);
    service_ptr = null;
    service.destroy();
    while (ctx.loop.iteration(false)) {}
}
