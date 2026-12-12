//! A private directory under $TMPDIR for fixtures.
const std = @import("std");

pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, prefix: []const u8) ![]u8 {
    var random: [8]u8 = undefined;
    io.random(&random);
    const base = std.mem.trimEnd(u8, environ.get("TMPDIR") orelse "/tmp", "/");
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}{x}", .{ if (base.len > 0) base else "/tmp", prefix, std.mem.readInt(u64, &random, .little) });
    errdefer allocator.free(path);
    try std.Io.Dir.cwd().createDir(io, path, .fromMode(0o700));
    return path;
}
