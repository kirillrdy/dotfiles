//! PipeWire video consumer: require complete red and blue frames from a node.
//! A native client-node with one input port, linked by the session manager.
const std = @import("std");
const desktop = @import("desktop");
const Environment = desktop.env.Environment;
const spa = desktop.spa;
const Pod = desktop.audio_pod;
const pipewire = desktop.pipewire_node;
const Consumer = struct {
    io: std.Io,
    width: u32,
    height: u32,
    red: usize = 0,
    blue: usize = 0,
    /// Set on the node thread, read once it has stopped.
    failed: bool = false,
    fn buffers(context: *anyopaque, _: u32, _: []const u8, out: []align(8) u8) ?[]const u8 {
        const self: *Consumer = @ptrCast(@alignCast(context));
        var builder = Pod.Builder.init(out, spa.SPA_TYPE_OBJECT_ParamBuffers, spa.SPA_PARAM_Buffers) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_buffers, 4) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_blocks, 1) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_size, @intCast(self.width * self.height * 4)) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_stride, @intCast(self.width * 4)) catch return null;
        builder.flags(spa.SPA_PARAM_BUFFERS_dataType, 1 << spa.SPA_DATA_MemFd) catch return null;
        return builder.view().bytes;
    }
    fn process(context: *anyopaque, cycle: *pipewire.Cycle) void {
        const self: *Consumer = @ptrCast(@alignCast(context));
        const buffer = cycle.buffers[0] orelse return;
        const chunk = buffer.chunk.*;
        if (chunk.size == 0) return;
        const size = self.width * self.height * 4;
        if (chunk.size != size or chunk.stride != self.width * 4 or @as(u64, chunk.offset) + size > buffer.data.len) {
            self.failed = true;
            cycle.finished = true;
            return;
        }
        const offset = chunk.offset + (self.height / 2 * self.width + self.width / 2) * 4;
        const pixel = std.mem.readInt(u32, buffer.data[offset..][0..4], @import("builtin").cpu.arch.endian());
        const red = (pixel >> 16) & 255;
        const blue = pixel & 255;
        if (red > 240 and blue < 10) {
            self.red += 1;
            if (self.red == 1) std.Io.File.stdout().writeStreamingAll(self.io, "red\n") catch {};
        }
        if (blue > 240 and red < 10) {
            self.blue += 1;
            if (self.blue == 1) std.Io.File.stdout().writeStreamingAll(self.io, "blue\n") catch {};
        }
        if (self.red >= 2 and self.blue >= 2) cycle.finished = true;
    }
};
pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const args = try init.minimal.args.toSlice(arena.allocator());
    if (args.len != 4) return error.ExpectedNodeAndDimensions;
    _ = try std.fmt.parseInt(u32, args[1], 10);
    var consumer = Consumer{ .io = init.io, .width = try std.fmt.parseInt(u32, args[2], 10), .height = try std.fmt.parseInt(u32, args[3], 10) };
    var process_environment: Environment = .init(init.gpa, init.minimal.environ);
    defer process_environment.deinit();
    var bytes: [512]u8 align(8) = undefined;
    var format = try Pod.Builder.init(&bytes, spa.SPA_TYPE_OBJECT_Format, spa.SPA_PARAM_EnumFormat);
    try format.identifier(spa.SPA_FORMAT_mediaType, spa.SPA_MEDIA_TYPE_video);
    try format.identifier(spa.SPA_FORMAT_mediaSubtype, spa.SPA_MEDIA_SUBTYPE_raw);
    try format.identifier(spa.SPA_FORMAT_VIDEO_format, if (@import("builtin").cpu.arch.endian() == .little) spa.SPA_VIDEO_FORMAT_BGRx else spa.SPA_VIDEO_FORMAT_xRGB);
    try format.pair(spa.SPA_FORMAT_VIDEO_size, spa.SPA_TYPE_Rectangle, consumer.width, consumer.height);
    try format.pair(spa.SPA_FORMAT_VIDEO_framerate, spa.SPA_TYPE_Fraction, 30, 1);
    const ports = [_]pipewire.PortSpec{.{ .direction = .input, .enum_format = format.view().bytes, .properties = &.{.{ "port.name", "input" }} }};
    const node = try pipewire.Node.create(init.gpa, init.io, &process_environment, .{ .properties = &.{
        .{ "media.type", "Video" },
        .{ "media.category", "Capture" },
        .{ "media.class", "Stream/Input/Video" },
        .{ "node.name", "desktop-portal-video-fixture" },
        .{ "node.autoconnect", "true" },
        .{ "target.object", args[1] },
    }, .ports = &ports }, .{ .context = &consumer, .format = &Consumer.buffers, .process = &Consumer.process });
    defer node.destroy();
    const deadline = std.Io.Clock.awake.now(init.io).toMicroseconds() + 15 * std.time.us_per_s;
    while (std.Io.Clock.awake.now(init.io).toMicroseconds() < deadline) {
        switch (node.state.load(.acquire)) {
            .finished, .failed => break,
            else => try init.io.sleep(.fromMilliseconds(50), .awake),
        }
    }
    // The node stops itself on finishing or failing; until then its thread owns the counts.
    const state = node.state.load(.acquire);
    if (state != .finished or consumer.failed or consumer.red < 2 or consumer.blue < 2) return error.MissingVideoFrames;
}
