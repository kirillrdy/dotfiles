//! Owned native-endian premultiplied ARGB pixels, independent of toolkit objects.
const std = @import("std");
const raster = @import("desktop-raster.zig");
const Image = raster.Image;

pub fn copy(allocator: std.mem.Allocator, source: Image) !Image {
    if (source.width == 0 or source.height == 0 or source.width > 16384 or source.height > 16384) return error.InvalidFrame;
    const stride = @as(usize, source.width) * 4;
    const required = std.math.mul(usize, source.stride, source.height) catch return error.InvalidFrame;
    if (source.stride < stride or source.pixels.len < required) return error.InvalidFrame;
    const pixels = try allocator.alignedAlloc(u8, .of(u32), stride * source.height);
    const endian = @import("builtin").cpu.arch.endian();
    for (0..source.height) |y| {
        const source_y = if (source.y_invert) source.height - 1 - y else y;
        const row = pixels[y * stride ..][0..stride];
        @memcpy(row, source.pixels[source_y * source.stride ..][0..stride]);
        for (0..source.width) |x| {
            const pixel = row[x * 4 ..][0..4];
            std.mem.writeInt(u32, pixel, std.mem.readInt(u32, pixel, endian) | 0xff000000, endian);
        }
    }
    return .{ .pixels = pixels, .width = source.width, .height = source.height, .stride = stride };
}

pub fn normalize(allocator: std.mem.Allocator, source: Image) !Image {
    if (source.width > 8192 or source.height > 8192) return error.InvalidImage;
    try source.validate();
    const stride = @as(usize, source.width) * 4;
    const pixels = try allocator.alignedAlloc(u8, .of(u32), stride * source.height);
    const endian = @import("builtin").cpu.arch.endian();
    for (0..source.height) |y| {
        const row = pixels[y * stride ..][0..stride];
        const input = source.pixels[y * source.stride ..];
        if (source.format == .argb) {
            @memcpy(row, input[0..stride]);
            continue;
        }
        const words = std.mem.bytesAsSlice(u32, row);
        for (words, 0..) |*word, x| {
            word.* = switch (source.format) {
                .argb => unreachable,
                .xrgb => std.mem.readInt(u32, input[x * 4 ..][0..4], endian) | 0xff000000,
                .abgr, .xbgr => blk: {
                    const value = std.mem.readInt(u32, input[x * 4 ..][0..4], endian);
                    const alpha = if (source.format == .xbgr) 0xff000000 else value & 0xff000000;
                    break :blk alpha | ((value & 255) << 16) | (value & 0xff00) | ((value >> 16) & 255);
                },
                .rgb, .rgba => blk: {
                    const bytes: usize = if (source.format == .rgb) 3 else 4;
                    const rgb = input[x * bytes ..][0..bytes];
                    const alpha: u32 = if (source.format == .rgba) rgb[3] else 255;
                    break :blk (alpha << 24) | (((@as(u32, rgb[0]) * alpha + 127) / 255) << 16) |
                        (((@as(u32, rgb[1]) * alpha + 127) / 255) << 8) | ((@as(u32, rgb[2]) * alpha + 127) / 255);
                },
            };
        }
    }
    return .{ .pixels = pixels, .width = source.width, .height = source.height, .stride = stride };
}

test "owned captures normalize padding, inversion and alpha independently of source lifetime" {
    const allocator = std.testing.allocator;
    var source = [_]u32{ 0x00ff0000, 0x8000ff00, 0xdeadbeef, 0x000000ff, 0x12ffffff, 0xdeadbeef };
    const image = try copy(allocator, .{ .pixels = std.mem.sliceAsBytes(&source), .width = 2, .height = 2, .stride = 12, .y_invert = true });
    defer allocator.free(image.pixels);
    const top_down = try copy(allocator, .{ .pixels = std.mem.sliceAsBytes(&source), .width = 2, .height = 2, .stride = 12 });
    defer allocator.free(top_down.pixels);
    @memset(&source, 0);
    try std.testing.expectEqual(@as(usize, 8), image.stride);
    const expected = [_]u32{ 0xff0000ff, 0xffffffff, 0xffff0000, 0xff00ff00 };
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&expected), image.pixels);
    const expected_top_down = [_]u32{ 0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffffff };
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(&expected_top_down), top_down.pixels);
}

test "owned captures reject invalid dimensions, stride, truncated storage and overflow" {
    const allocator = std.testing.allocator;
    const zeros align(4) = [_]u8{ 0, 0, 0, 0 };
    for ([_]Image{
        .{ .pixels = &.{}, .width = 0, .height = 1, .stride = 0 },
        .{ .pixels = &.{}, .width = 16385, .height = 1, .stride = 65540 },
        .{ .pixels = &zeros, .width = 2, .height = 1, .stride = 4 },
        .{ .pixels = zeros[0..3], .width = 1, .height = 1, .stride = 4 },
        .{ .pixels = &.{}, .width = 1, .height = 2, .stride = std.math.maxInt(usize) },
    }) |source| try std.testing.expectError(error.InvalidFrame, copy(allocator, source));
}

test "capture normalization handles padded byte formats and rejects incomplete rows" {
    const allocator = std.testing.allocator;
    const rgb_bytes align(4) = [_]u8{ 255, 0, 0, 0xde, 0, 0, 255 };
    const rgb = try normalize(allocator, .{
        .pixels = &rgb_bytes,
        .width = 1,
        .height = 2,
        .stride = 4,
        .format = .rgb,
    });
    defer allocator.free(rgb.pixels);
    try std.testing.expectEqualSlices(u32, &.{ 0xffff0000, 0xff0000ff }, std.mem.bytesAsSlice(u32, rgb.pixels));
    const rgba_bytes align(4) = [_]u8{ 255, 128, 0, 128, 255, 128, 0, 0 };
    const rgba = try normalize(allocator, .{
        .pixels = &rgba_bytes,
        .width = 2,
        .height = 1,
        .stride = 8,
        .format = .rgba,
    });
    defer allocator.free(rgba.pixels);
    try std.testing.expectEqualSlices(u32, &.{ 0x80804000, 0 }, std.mem.bytesAsSlice(u32, rgba.pixels));
    try std.testing.expectError(error.InvalidImage, normalize(allocator, .{
        .pixels = rgb_bytes[0..6],
        .width = 1,
        .height = 2,
        .stride = 4,
        .format = .rgb,
    }));
}
const Taps = struct {
    first: []u32,
    count: []u32,
    weights: []f32,
    stride: usize,

    fn init(allocator: std.mem.Allocator, source: u32, target: u32) !Taps {
        const scale = @as(f64, @floatFromInt(source)) / @as(f64, @floatFromInt(target));
        const stride: usize = if (scale > 1) @as(usize, @intFromFloat(@ceil(scale))) + 1 else 2;
        const first = try allocator.alloc(u32, target);
        errdefer allocator.free(first);
        const count = try allocator.alloc(u32, target);
        errdefer allocator.free(count);
        const weights = try allocator.alloc(f32, @as(usize, target) * stride);
        const last: f64 = @floatFromInt(source - 1);
        for (0..target) |i| {
            const fi: f64 = @floatFromInt(i);
            const slots = weights[i * stride ..][0..stride];
            if (scale > 1) {
                const lo = fi * scale;
                const hi = @min((fi + 1) * scale, @as(f64, @floatFromInt(source)));
                const start: u32 = @intFromFloat(@floor(lo));
                const end: u32 = @intFromFloat(@min(@ceil(hi), @as(f64, @floatFromInt(source))));
                std.debug.assert(end - start <= stride);
                first[i] = start;
                count[i] = end - start;
                for (slots[0..count[i]], start..) |*w, k| {
                    const fk: f64 = @floatFromInt(k);
                    w.* = @floatCast((@min(fk + 1, hi) - @max(fk, lo)) / scale);
                }
            } else {
                const center = std.math.clamp((fi + 0.5) * scale - 0.5, 0, last);
                const start: u32 = @intFromFloat(@floor(center));
                const t: f32 = @floatCast(center - @floor(center));
                first[i] = start;
                if (start + 1 < source and t > 0) {
                    slots[0..2].* = .{ 1 - t, t };
                    count[i] = 2;
                } else {
                    slots[0] = 1;
                    count[i] = 1;
                }
            }
        }
        return .{ .first = first, .count = count, .weights = weights, .stride = stride };
    }

    fn deinit(self: Taps, allocator: std.mem.Allocator) void {
        allocator.free(self.first);
        allocator.free(self.count);
        allocator.free(self.weights);
    }

    fn row(self: Taps, i: usize) []const f32 {
        return self.weights[i * self.stride ..][0..self.count[i]];
    }
};

pub fn resample(allocator: std.mem.Allocator, source: Image, width: u32, height: u32) !Image {
    if (width == 0 or height == 0 or source.width == 0 or source.height == 0) return error.InvalidImage;
    const stride = @as(usize, width) * 4;
    const pixels = try allocator.alignedAlloc(u8, .of(u32), stride * height);
    errdefer allocator.free(pixels);
    const image: Image = .{ .pixels = pixels, .width = width, .height = height, .stride = stride };
    const in_stride = source.stride / 4;
    const input = std.mem.bytesAsSlice(u32, source.pixels);
    const output = std.mem.bytesAsSlice(u32, pixels);
    if (width == source.width and height == source.height) {
        for (0..height) |y| @memcpy(output[y * width ..][0..width], input[y * in_stride ..][0..width]);
        return image;
    }
    const horizontal = try Taps.init(allocator, source.width, width);
    defer horizontal.deinit(allocator);
    const vertical = try Taps.init(allocator, source.height, height);
    defer vertical.deinit(allocator);
    const rows = try allocator.alloc([4]f32, @as(usize, width) * source.height);
    defer allocator.free(rows);
    for (0..source.height) |y| for (0..width) |x| {
        var sum: [4]f32 = @splat(0);
        for (horizontal.row(x), horizontal.first[x]..) |w, k| {
            const pixel = input[y * in_stride + k];
            inline for (0..4) |channel| sum[channel] += w * @as(f32, @floatFromInt((pixel >> (24 - 8 * channel)) & 255));
        }
        rows[y * width + x] = sum;
    };
    for (0..height) |y| for (0..width) |x| {
        var sum: [4]f32 = @splat(0);
        for (vertical.row(y), vertical.first[y]..) |w, k| {
            const value = rows[k * width + x];
            inline for (0..4) |channel| sum[channel] += w * value[channel];
        }
        var pixel: u32 = 0;
        inline for (0..4) |channel| pixel |= @as(u32, @intFromFloat(@round(std.math.clamp(sum[channel], 0, 255)))) << (24 - 8 * channel);
        output[y * width + x] = pixel;
    };
    return image;
}

test "resample averages wide downscales without truncation and propagates OOM" {
    const allocator = std.testing.allocator;
    var words: [128]u32 = undefined;
    @memset(words[0..64], 0xff000000);
    @memset(words[64..128], 0xffffffff);
    const source: Image = .{ .pixels = std.mem.sliceAsBytes(&words), .width = 128, .height = 1, .stride = 128 * 4 };
    const shrunk = try resample(allocator, source, 1, 1);
    defer allocator.free(shrunk.pixels);
    try std.testing.expectEqual(@as(u32, 0xff808080), std.mem.bytesAsSlice(u32, shrunk.pixels)[0]);

    for ([_][2]u32{ .{ 1, 1 }, .{ 7, 1 }, .{ 300, 3 } }) |size| {
        try std.testing.checkAllAllocationFailures(allocator, struct {
            fn run(failing_allocator: std.mem.Allocator, image: Image, width: u32, height: u32) !void {
                const result = try resample(failing_allocator, image, width, height);
                failing_allocator.free(result.pixels);
            }
        }.run, .{ source, size[0], size[1] });
    }
}

test "resample taps stay inside the source and each sum to one" {
    const allocator = std.testing.allocator;
    for ([_][2]u32{ .{ 3, 2 }, .{ 7, 3 }, .{ 10, 3 }, .{ 100, 7 }, .{ 2, 5 }, .{ 1, 4 } }) |sizes| {
        const taps = try Taps.init(allocator, sizes[0], sizes[1]);
        defer taps.deinit(allocator);
        var total: f32 = 0;
        for (0..sizes[1]) |i| {
            try std.testing.expect(taps.first[i] + taps.count[i] <= sizes[0]);
            for (taps.row(i)) |w| total += w;
        }
        try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(sizes[1])), total, 1e-3);
    }
}

pub fn blit(canvas: raster.Canvas, image: Image, rect: raster.Rect) void {
    raster.blit(canvas.target, image, .{
        .x = (rect.x + canvas.origin.x) * canvas.scale,
        .y = (rect.y + canvas.origin.y) * canvas.scale,
        .width = rect.width * canvas.scale,
        .height = rect.height * canvas.scale,
    }, null) catch {};
}
pub fn alphaMask(allocator: std.mem.Allocator, image: Image, out_width: *u32, out_height: *u32) ![]u8 {
    const mask = try allocator.alloc(u8, @as(usize, image.width) * image.height);
    for (0..image.height) |y| for (0..image.width) |x| {
        mask[y * image.width + x] = @intCast(std.mem.readInt(u32, image.pixels[y * image.stride + x * 4 ..][0..4], @import("builtin").cpu.arch.endian()) >> 24);
    };
    out_width.* = image.width;
    out_height.* = image.height;
    return mask;
}
