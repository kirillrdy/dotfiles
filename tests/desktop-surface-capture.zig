//! Read compositor output pixels independently of the native rendering client.
const std = @import("std");
const linux = std.os.linux;
const sc = @import("../desktop-screenshot.zig");
const mainloop = @import("desktop-loop");
pub const Frame = struct {
    bytes: []u8,
    width: u32,
    height: u32,
    stride: u32,
    pub fn deinit(self: Frame) void {
        std.testing.allocator.free(self.bytes);
    }
    pub fn pixel(self: Frame, x: u32, y: u32) u32 {
        const offset = @as(usize, y) * self.stride + @as(usize, x) * 4;
        return std.mem.readInt(u32, self.bytes[offset..][0..4], @import("builtin").cpu.arch.endian()) & 0xffffff;
    }
};
pub fn capture(environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop) !Frame {
    const client = try @import("../desktop-surface.zig").Client.create(std.testing.allocator, std.testing.io, environ, loop, .{}, null, false);
    defer client.destroy();
    var frame: sc.FrameCapture = .{ .io = std.testing.io, .shm = client.shm.? };
    defer frame.deinit();
    try frame.start(client, client.outputs.items[0].proxy, false);
    while (!frame.done and !frame.failed) try client.connection.dispatch();
    try std.testing.expect(!frame.failed and frame.mapped != null);
    return .{ .bytes = try std.testing.allocator.dupe(u8, frame.mapped.?.memory[0..frame.mapped.?.size]), .width = frame.width, .height = frame.height, .stride = frame.stride };
}
pub fn pump(loop: *mainloop.MainLoop) void {
    for (0..20) |_| {
        while (loop.iteration(false)) {}
        _ = linux.poll(&.{}, 0, 10);
    }
}
