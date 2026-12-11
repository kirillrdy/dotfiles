//! Standalone notification service for private headless D-Bus/input tests.
const std = @import("std");
const desktop = @import("desktop");
const fixture_util = @import("fixture-util.zig");
pub fn main(ctx: fixture_util.Context) !void {
    var resources: desktop.Resources = .init(ctx.gpa, std.heap.page_allocator, ctx.io, ctx.environ);
    defer resources.deinit();
    const service = try desktop.notifications.Service.create(ctx.gpa, ctx.io, ctx.environ, ctx.loop, &resources);
    defer service.destroy();
    fixture_util.runUntilTerm(ctx.loop);
}
