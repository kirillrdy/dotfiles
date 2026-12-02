//! Runs only against a private test bus and an unprivileged fake helper.
const std = @import("std");
const Environment = @import("desktop").env.Environment;
const linux = std.os.linux;
const polkit = @import("desktop").polkit;
const mainloop = @import("desktop").mainloop;
var running = true;
fn stop(_: void) bool {
    running = false;
    return true;
}
pub fn main(init: std.process.Init) !void {
    var process_environment: Environment = .init(init.gpa, init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var fixture_loop: mainloop.MainLoop = .init(init.gpa, init.io);
    defer fixture_loop.deinit();
    const loop = &fixture_loop;
    var debug: std.heap.DebugAllocator(.{}) = .init;
    defer std.debug.assert(debug.deinit() == .ok);
    const a = debug.allocator();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const args = try init.minimal.args.toSlice(arena.allocator());
    if (args.len < 2) return error.ExpectedPrivateSocket;
    const endpoint = try arena.allocator().dupeSentinel(u8, args[1], 0);
    var resources: @import("desktop").Resources = .init(a, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    var service = try polkit.Service.initWithOptions(a, init.io, environ, loop, &resources, .{
        .socket_path = endpoint,
        .peer_uid = if (args.len == 3) try std.fmt.parseInt(u32, args[2], 10) else linux.getuid(),
    });
    defer service.deinit();
    const signal = loop.signal(mainloop.SIGTERM, {}, stop);
    defer _ = loop.remove(signal);
    while (running) _ = loop.iteration(true);
}
