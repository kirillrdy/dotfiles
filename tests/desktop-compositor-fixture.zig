//! End-to-end probe for workspace and window control.
const std = @import("std");
const Environment = @import("desktop").env.Environment;
const d = @import("desktop");
const mainloop = @import("desktop").mainloop;
const capture = d.capture;
fn changed(data: ?*anyopaque) void {
    const count: *usize = @ptrCast(@alignCast(data.?));
    count.* += 1;
}
pub fn main(init: std.process.Init) !void {
    var process_environment: Environment = .init(init.gpa, init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var fixture_loop: mainloop.MainLoop = .init(init.gpa, init.io);
    defer fixture_loop.deinit();
    const loop = &fixture_loop;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.ExpectedOperation;
    var changes: usize = 0;
    var resources: d.Resources = .init(init.gpa, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    const native = try d.window.wire.Client.create(init.gpa, init.io, environ, loop, .{}, null);
    defer native.destroy();
    const client = try capture.Client.create(native, &resources, &changes, &changed);
    defer client.destroy();
    client.refreshBeforeShow();
    if (native.failed) return error.Disconnected;
    if (std.mem.eql(u8, args[1], "workspace")) {
        client.switchWorkspace(try std.fmt.parseInt(u32, args[2], 10));
    } else if (args.len > 2) {
        var found = false;
        for (client.windows.items) |window| {
            if (window.title == null or !std.mem.eql(u8, std.mem.span(window.title), args[2])) continue;
            found = true;
            if (std.mem.eql(u8, args[1], "move")) client.move(window, try std.fmt.parseInt(u32, args[3], 10)) else if (std.mem.eql(u8, args[1], "activate")) client.activate(window) else if (std.mem.eql(u8, args[1], "close")) client.close(window);
            break;
        }
        if (!found) return error.WindowNotFound;
    }
    client.refreshBeforeShow();
    if (native.failed) return error.Disconnected;
    @import("fixture-util.zig").printOut(init.io, "workspace {d}/{d}\n", .{ client.current, client.count });
    for (client.windows.items) |window| @import("fixture-util.zig").printOut(init.io, "window {s} workspace {d} size {d}x{d}\n", .{ std.mem.span(window.title), window.workspace, @as(u32, @intFromFloat(window.geometry.w)), @as(u32, @intFromFloat(window.geometry.h)) });
}
