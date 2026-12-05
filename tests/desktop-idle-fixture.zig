//! The session's idle service with the compositor in the same process, as in the session.
const std = @import("std");
const desktop = @import("desktop");
const Environment = desktop.env.Environment;
const mainloop = desktop.mainloop;
const idle = desktop.idle;
var stopping = false;
var service_ptr: ?*idle.Service = null;
var audio_inhibited = false;
fn stop(_: void) bool {
    stopping = true;
    return true;
}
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
pub fn main(init: std.process.Init) !void {
    var process_environment: Environment = .init(init.gpa, init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var fixture_loop: mainloop.MainLoop = .init(init.gpa, init.io);
    defer fixture_loop.deinit();
    const loop = &fixture_loop;
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const args = try init.minimal.args.toSlice(arena.allocator());
    const session = args.len == 3 and std.mem.eql(u8, args[2], "--session");
    if (args.len != 2 and !session) return error.ExpectedTimeout;
    var resources: desktop.Resources = .init(init.gpa, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    const compositor = try desktop.compositor.Handle.start(init.gpa, init.io, environ, loop, &resources, .headless);
    defer {
        compositor.stop();
        while (loop.iteration(false)) {}
    }
    // The checks drive input and the lock screen through this display.
    std.debug.print("display: {s}\n", .{environ.get("WAYLAND_DISPLAY").?});
    const service = try idle.Service.create(init.gpa, init.io, environ, loop, &resources, .{
        .timeout_ms = try std.fmt.parseInt(u32, args[1], 10),
        .authenticator = authenticate,
        .session_inhibit = session,
    });
    service_ptr = service;
    const term = loop.signal(mainloop.SIGTERM, {}, stop);
    defer _ = loop.remove(term);
    const usr1 = loop.signal(@as(c_int, @intCast(@backingInt(std.posix.SIG.USR1))), {}, toggleAudio);
    defer _ = loop.remove(usr1);
    while (!stopping) _ = loop.iteration(true);
    service_ptr = null;
    service.destroy();
    while (loop.iteration(false)) {}
}
