//! Read compositor output pixels independently of the native rendering client.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const linux = std.os.linux;
const sc = @import("../desktop-screenshot.zig");
const mainloop = @import("../desktop-loop.zig");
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
pub fn capture(environ: *Environment) !Frame {
    var client: sc.WaylandClient = undefined;
    try client.init(std.testing.allocator, std.testing.io, environ);
    defer client.deinit();
    var frame: sc.FrameCapture = .{
        .shm = client.shm.?,
        .frame = client.screencopy_mgr.?.capture_output(0, client.outputs.items[0].wl_out),
    };
    defer frame.deinit();
    frame.listen();
    while (!frame.done and !frame.failed) try client.dispatch();
    try std.testing.expect(!frame.failed and frame.memory != null);
    return .{ .bytes = try std.testing.allocator.dupe(u8, frame.memory.?[0..frame.length]), .width = frame.width, .height = frame.height, .stride = frame.stride };
}
pub fn pump(loop: *mainloop.MainLoop) void {
    for (0..20) |_| {
        while (loop.iteration(false)) {}
        _ = linux.poll(&.{}, 0, 10);
    }
}
