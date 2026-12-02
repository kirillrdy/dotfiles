//! Standalone notification service for private headless D-Bus/input tests.
const std = @import("std");
const Environment = @import("desktop").env.Environment;
const desktop = @import("desktop");
const mainloop = @import("desktop").mainloop;
var running = true;
fn quit(_: void) bool {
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
    var resources: desktop.Resources = .init(init.gpa, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    const service = try desktop.notifications.Service.create(init.gpa, init.io, environ, loop, &resources);
    defer service.destroy();
    const signal = loop.signal(mainloop.SIGTERM, {}, quit);
    defer _ = loop.remove(signal);
    while (running) _ = loop.iteration(true);
}
