//! macOS system calls. Darwin's only stable system interface is libSystem,
//! so this binding module is where code outside Linux reaches the C library.
const std = @import("std");

/// A read-only shared mapping of `length` bytes of `fd`, or null.
pub fn mapReadOnly(fd: std.posix.fd_t, length: usize) ?[]const u8 {
    const memory = std.c.mmap(null, length, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (memory == std.c.MAP_FAILED) return null;
    return @as([*]const u8, @ptrCast(memory))[0..length];
}

pub fn unmap(bytes: []const u8) void {
    _ = std.c.munmap(@ptrCast(@alignCast(bytes.ptr)), bytes.len);
}

pub fn getuid() std.posix.uid_t {
    return std.c.getuid();
}

/// The device and inode `path` resolves to.
pub fn identity(path: [*:0]const u8) ?u128 {
    var info: std.c.Stat = undefined;
    if (std.c.stat(path, &info) != 0) return null;
    return (@as(u128, @as(u32, @bitCast(info.dev))) << 64) | info.ino;
}
