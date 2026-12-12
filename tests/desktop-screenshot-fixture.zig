//! Screenshot PNG encoding, format normalization, and test output capture.
const std = @import("std");
const linux = std.os.linux;
const desktop = @import("desktop");
const screenshot = desktop.screenshot;
const wire = desktop.window.wire;
const wl_formats = screenshot.wl.wl_shm.Format;
const fixture_util = @import("fixture-util.zig");

fn captureOutput(ctx: fixture_util.Context, output_name: ?[]const u8, file_path: []const u8) !void {
    const client = try wire.Client.create(ctx.gpa, ctx.io, ctx.environ, ctx.loop, .{}, null);
    defer client.destroy();
    if (!client.hasCapture()) return error.NoScreencopy;
    if (client.outputs.items.len == 0) return error.NoOutputs;
    var target = client.outputs.items[0];
    if (output_name) |name| for (client.outputs.items) |out| {
        if (std.mem.eql(u8, std.mem.sliceTo(&out.label, 0), name)) {
            target = out;
            break;
        }
    };
    var frame: screenshot.FrameCapture = .{ .shm = client.shm.? };
    defer frame.deinit();
    try frame.start(client, target.proxy, true);
    while (!frame.done and !frame.failed) try client.connection.dispatch();
    if (frame.failed or frame.memory == null) return error.CaptureFailed;
    const encoded = try screenshot.png.encode(ctx.gpa, .{
        .pixels = frame.memory.?[0..frame.length],
        .width = frame.width,
        .height = frame.height,
        .stride = frame.stride,
        .y_invert = frame.y_invert,
    });
    defer ctx.gpa.free(encoded);
    var file = try std.Io.Dir.cwd().createFile(ctx.io, file_path, .{ .truncate = true });
    defer file.close(ctx.io);
    try file.writeStreamingAll(ctx.io, encoded);
}

fn roundTrip(allocator: std.mem.Allocator, io: std.Io, image: screenshot.png.Image) !void {
    const encoded = try screenshot.png.encode(allocator, image);
    defer allocator.free(encoded);
    try std.testing.expectEqualStrings("\x89PNG\r\n\x1a\n", encoded[0..8]);
    const created = try @import("desktop").paths.createTemporary(allocator, io, "/tmp/desktop-png-");
    const path = created.path;
    defer allocator.free(path);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    {
        defer _ = linux.close(created.fd);
        try std.Io.File.writeStreamingAll(.{ .handle = created.fd, .flags = .{ .nonblocking = false } }, io, encoded);
    }
    // Decode with the existing C library as an independent reference.
    const decode = @import("desktop").decode;
    const decoded = decode.file(allocator, io, path, null) orelse return error.PngDecodeFailed;
    defer decoded.deinit(allocator);
    try std.testing.expectEqual(image.width, decoded.width);
    try std.testing.expectEqual(image.height, decoded.height);
    const pixels = std.mem.bytesAsSlice(u32, decoded.pixels);
    for (0..image.height) |y| {
        const source_y = if (image.y_invert) image.height - 1 - y else y;
        for (0..image.width) |x| {
            const original = std.mem.readInt(u32, image.pixels[source_y * image.stride + x * 4 ..][0..4], @import("builtin").cpu.arch.endian());
            try std.testing.expectEqual(original | 0xff000000, pixels[y * decoded.stride / 4 + x]);
        }
    }
}
fn testPngEncoding(allocator: std.mem.Allocator, io: std.Io) !void {
    var random: std.Random.DefaultPrng = .init(1234);
    // Include incompressible data crossing the compressor window and IDAT chunks.
    for ([_][2]u32{ .{ 1, 1 }, .{ 64, 64 }, .{ 257, 129 } }) |size| {
        const stride = @as(usize, size[0]) * 4 + 12;
        const pixels = try allocator.alloc(u8, stride * size[1]);
        defer allocator.free(pixels);
        random.random().bytes(pixels);
        for ([_]bool{ false, true }) |inverted| {
            try roundTrip(allocator, io, .{ .pixels = pixels, .width = size[0], .height = size[1], .stride = stride, .y_invert = inverted });
        }
        if (size[0] > 1) {
            // A portal crop ends before the source stride, including on its last row.
            const offset = stride + 4;
            const length = (size[1] - 2) * stride + (size[0] - 1) * 4;
            try roundTrip(allocator, io, .{ .pixels = pixels[offset..][0..length], .width = size[0] - 1, .height = size[1] - 1, .stride = stride });
        }
    }
}

fn testCaptureFormats(allocator: std.mem.Allocator, io: std.Io) !void {
    const endian = @import("builtin").cpu.arch.endian();
    // NVIDIA readback can advertise packed BGR888 rather than a 32-bit format.
    // Cover tight rows, source padding, and strides wider than the output row.
    for ([_]u32{ 6, 8, 12 }) |stride| {
        var pixels: [24]u8 = @splat(0xa5);
        const colors = [_]u32{ 0xff112233, 0xff445566, 0xff778899, 0xffaabbcc };
        for (colors, 0..) |color, i| {
            const offset = (i / 2) * stride + (i % 2) * 3;
            pixels[offset..][0..3].* = .{ @truncate(color >> 16), @truncate(color >> 8), @truncate(color) };
        }
        var frame: screenshot.FrameCapture = .{
            .shm = undefined,
            .frame = undefined,
            .format = wl_formats.bgr888,
            .width = 2,
            .height = 2,
            .stride = stride,
            .memory = &pixels,
            .length = pixels.len,
            .y_invert = true,
        };
        frame.onReady();
        try std.testing.expect(frame.done and !frame.failed and frame.y_invert);
        try std.testing.expectEqual(@as(u32, wl_formats.xrgb8888), frame.format);
        try std.testing.expectEqual(@max(stride, 8), frame.stride);
        for (colors, 0..) |color, i| {
            const offset = (i / 2) * frame.stride + (i % 2) * 4;
            try std.testing.expectEqual(color, std.mem.readInt(u32, pixels[offset..][0..4], endian));
        }
        try roundTrip(allocator, io, .{ .pixels = &pixels, .width = 2, .height = 2, .stride = frame.stride, .y_invert = true });
    }
    for ([_]u32{ wl_formats.xrgb8888, wl_formats.argb8888, wl_formats.xbgr8888, wl_formats.abgr8888 }) |format| {
        var pixels: [24]u8 = @splat(0xa5); // Two rows, including stride padding.
        const swapped = format == wl_formats.xbgr8888 or format == wl_formats.abgr8888;
        for (0..2) |y| for (0..2) |x| {
            std.mem.writeInt(u32, pixels[y * 12 + x * 4 ..][0..4], if (swapped) 0x7f332211 else 0x7f112233, endian);
        };
        var frame: screenshot.FrameCapture = .{
            .shm = undefined,
            .frame = undefined,
            .format = format,
            .width = 2,
            .height = 2,
            .stride = 12,
            .memory = &pixels,
            .length = pixels.len,
            .y_invert = true,
        };
        frame.onReady();
        try std.testing.expect(frame.done and !frame.failed and frame.y_invert);
        try std.testing.expectEqual(@as(u32, if (format == wl_formats.xrgb8888 or format == wl_formats.xbgr8888) wl_formats.xrgb8888 else wl_formats.argb8888), frame.format);
        for (0..2) |y| {
            for (0..2) |x| try std.testing.expectEqual(@as(u32, 0x7f112233), std.mem.readInt(u32, pixels[y * 12 + x * 4 ..][0..4], endian));
            try std.testing.expectEqualSlices(u8, &.{ 0xa5, 0xa5, 0xa5, 0xa5 }, pixels[y * 12 + 8 ..][0..4]);
        }
        try roundTrip(allocator, io, .{ .pixels = &pixels, .width = 2, .height = 2, .stride = 12, .y_invert = true });
    }
}

pub fn main(ctx: fixture_util.Context) !void {
    if (ctx.args.len > 1) {
        var output_name: ?[]const u8 = null;
        var file_path: ?[]const u8 = null;
        var i: usize = 1;
        while (i < ctx.args.len) : (i += 1) {
            if (std.mem.eql(u8, ctx.args[i], "-o") and i + 1 < ctx.args.len) {
                i += 1;
                output_name = ctx.args[i];
            } else {
                file_path = ctx.args[i];
            }
        }
        return captureOutput(ctx, output_name, file_path orelse return error.MissingPath);
    }
    try testPngEncoding(ctx.arena, ctx.io);
    try testCaptureFormats(ctx.arena, ctx.io);

    std.debug.print("desktop-screenshot: Zig PNG encoding, independent RGB decoding, inverted rows, padding and crops passed\n", .{});
}
