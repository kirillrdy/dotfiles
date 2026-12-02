//! Standalone notification service for private headless D-Bus/input tests.
const std = @import("std");
const desktop = @import("desktop");
const mainloop = @import("desktop").mainloop;
var running = true;
fn quit(_: void) bool {
    running = false;
    return true;
}
pub fn main(init: std.process.Init) !void {
    var resources: desktop.Resources = .init(init.gpa, std.heap.page_allocator, init.io);
    defer resources.deinit();
    const service = try desktop.notifications.Service.create(init.gpa, init.io, &resources);
    defer service.destroy();
    const signal = mainloop.signal(init.io, mainloop.SIGTERM, {}, quit);
    defer _ = mainloop.remove(init.io, signal);
    while (running) _ = mainloop.iteration(init.io, true);
}
