//! Descriptor and socket helpers shared by the loops, Wayland and D-Bus:
//! waiting on sockets through `std.Io` and passing descriptors over them.
const std = @import("std");
const linux = std.os.linux;

pub const Fd = i32;

/// The events loops report to their callbacks, numbered as in poll(2).
pub const IN: u32 = 1;
pub const OUT: u32 = 4;
pub const ERR: u32 = 8;
pub const HUP: u32 = 16;

/// What a socket has when it stops blocking a peek.
pub const SocketState = enum {
    readable,
    hangup,
    failed,

    pub fn events(self: SocketState) u32 {
        return switch (self) {
            .failed => ERR | HUP,
            .hangup => HUP,
            .readable => IN,
        };
    }
};

/// Waits until blocking socket `fd` has data to read, has hung up or has
/// failed, without consuming anything; null when `timeout` passes first.
pub fn peekSocket(io: std.Io, fd: Fd, timeout: std.Io.Timeout) error{ Canceled, IoFailed }!?SocketState {
    var message = [_]std.Io.net.IncomingMessage{.init};
    var byte: [1]u8 = undefined;
    const result = io.operateTimeout(.{ .net_receive = .{
        .socket_handle = fd,
        .message_buffer = &message,
        .data_buffer = &byte,
        .flags = .{ .peek = true },
    } }, timeout) catch |err| return switch (err) {
        error.Timeout => null,
        error.Canceled => error.Canceled,
        error.ConcurrencyUnavailable => error.IoFailed,
    };
    const failure, const count = result.net_receive;
    return if (failure != null) .failed else if (count == 0 or message[0].data.len == 0) .hangup else .readable;
}

/// Waits until blocking socket `fd` has data to read or has hung up, without
/// consuming anything; returns false when `timeout` passes first.
pub fn waitReadable(io: std.Io, fd: Fd, timeout: std.Io.Timeout) error{ Canceled, IoFailed }!bool {
    return try peekSocket(io, fd, timeout) != null;
}

/// Sets or clears O_NONBLOCK on `fd`. `std.Io` reads and writes wait by
/// blocking, so descriptors they use must be blocking.
pub fn setNonblocking(fd: Fd, nonblocking: bool) error{IoFailed}!void {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS) return error.IoFailed;
    const bit: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
    const wanted = if (nonblocking) flags | bit else flags & ~bit;
    if (wanted != flags and linux.errno(linux.fcntl(fd, linux.F.SETFL, wanted)) != .SUCCESS) return error.IoFailed;
}

/// `fd` as a `std.Io.File` that reads and writes by blocking.
pub fn blockingFile(fd: Fd) std.Io.File {
    return .{ .handle = fd, .flags = .{ .nonblocking = false } };
}

pub fn writeAll(io: std.Io, fd: Fd, bytes: []const u8) bool {
    blockingFile(fd).writeStreamingAll(io, bytes) catch return false;
    return true;
}

pub fn readAll(io: std.Io, fd: Fd, bytes: []u8) bool {
    var offset: usize = 0;
    while (offset < bytes.len) {
        var buffers = [_][]u8{bytes[offset..]};
        offset += blockingFile(fd).readStreaming(io, &buffers) catch return false;
    }
    return true;
}

/// Converts a poll(2)-style millisecond timeout, negative meaning forever.
pub fn timeoutMs(ms: i64) std.Io.Timeout {
    if (ms < 0) return .none;
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// What one `receive` read.
pub const Received = struct {
    len: usize,
    /// The control data was cut short, so descriptors were lost (MSG_CTRUNC).
    truncated: bool,
};

/// Reads what socket `fd` holds into `buffer` without waiting, appending
/// passed descriptors to `fds`, at most `limit` queued in all and
/// `max_fds` per read. Null when nothing is queued; a zero length means
/// the peer hung up.
pub fn receive(fd: Fd, buffer: []u8, allocator: std.mem.Allocator, fds: *std.ArrayList(Fd), limit: usize, comptime max_fds: usize) error{ IoFailed, OutOfMemory, Protocol }!?Received {
    var iov = [_]std.posix.iovec{.{ .base = buffer.ptr, .len = buffer.len }};
    var control: [cmsgSpace(max_fds)]u8 align(8) = undefined;
    var header: linux.msghdr = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    const received = while (true) {
        const result = linux.recvmsg(fd, &header, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(result)) {
            .SUCCESS => break result,
            .INTR => continue,
            .AGAIN => return null,
            else => return error.IoFailed,
        }
    };
    try takeFds(allocator, fds, control[0..@intCast(header.controllen)], limit);
    return .{ .len = received, .truncated = header.flags & 0x8 != 0 };
}

/// Extracts SCM_RIGHTS file descriptors from a recvmsg control buffer, closing
/// any remaining descriptors on limit overflow or OOM.
pub fn takeFds(allocator: std.mem.Allocator, list: *std.ArrayList(Fd), control: []const u8, limit: usize) error{ OutOfMemory, Protocol }!void {
    var offset: usize = 0;
    while (offset + 16 <= control.len) {
        const len = std.mem.readInt(usize, control[offset..][0..8], .little);
        const level = std.mem.readInt(i32, control[offset + 8 ..][0..4], .little);
        const kind = std.mem.readInt(i32, control[offset + 12 ..][0..4], .little);
        if (len < 16 or offset + len > control.len) break;
        if (level == 1 and kind == 1) { // SOL_SOCKET, SCM_RIGHTS
            var at = offset + 16;
            while (at + 4 <= offset + len) : (at += 4) {
                const fd = std.mem.readInt(i32, control[at..][0..4], .little);
                if (list.items.len >= limit) {
                    closeRemainingFds(control[at .. offset + len]);
                    return error.Protocol;
                }
                list.append(allocator, fd) catch {
                    closeRemainingFds(control[at .. offset + len]);
                    return error.OutOfMemory;
                };
            }
        }
        offset += std.mem.alignForward(usize, len, 8);
    }
}

fn closeRemainingFds(bytes: []const u8) void {
    var at: usize = 0;
    while (at + 4 <= bytes.len) : (at += 4) {
        _ = linux.close(std.mem.readInt(i32, bytes[at..][0..4], .little));
    }
}

pub fn cmsgSpace(count: usize) usize {
    return 16 + std.mem.alignForward(usize, count * 4, 8);
}

pub fn writeCmsg(control: []u8, fds: []const Fd) void {
    std.mem.writeInt(usize, control[0..8], 16 + fds.len * 4, .little);
    std.mem.writeInt(i32, control[8..12], 1, .little); // SOL_SOCKET
    std.mem.writeInt(i32, control[12..16], 1, .little); // SCM_RIGHTS
    for (fds, 0..) |fd, i| std.mem.writeInt(i32, control[16 + i * 4 ..][0..4], fd, .little);
}

test "receive collects passed descriptors" {
    var pair: [2]Fd = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair));
    defer _ = linux.close(pair[0]);
    defer _ = linux.close(pair[1]);
    var buffer: [8]u8 = undefined;
    var fds: std.ArrayList(Fd) = .empty;
    defer fds.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(?Received, null), try receive(pair[0], &buffer, std.testing.allocator, &fds, 4, 1));
    var control: [cmsgSpace(1)]u8 align(8) = @splat(0);
    writeCmsg(&control, &.{pair[1]});
    var iov = [_]std.posix.iovec_const{.{ .base = "hi", .len = 2 }};
    const header: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &control, .controllen = control.len, .flags = 0 };
    try std.testing.expectEqual(@as(usize, 2), linux.sendmsg(pair[1], &header, 0));
    const got = (try receive(pair[0], &buffer, std.testing.allocator, &fds, 4, 1)).?;
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expect(!got.truncated);
    try std.testing.expectEqual(@as(usize, 1), fds.items.len);
    _ = linux.close(fds.items[0]);
}
