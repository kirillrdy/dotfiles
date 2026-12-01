//! The process environment as the desktop sees it, without libc.
//!
//! `main` hands over the block the kernel passed to the process. `set` and
//! `unset` change a copy of it that reaches children through `createMap`,
//! never libc's environ, so C libraries linked into the process keep seeing
//! the environment they started with.
const std = @import("std");
const builtin = @import("builtin");
const Environ = std.process.Environ;

var inherited: Environ = .{ .block = .empty };
/// Copied from the inherited block on first use. Replaced values are never
/// freed, so slices returned by `get` stay valid.
var vars: ?std.StringArrayHashMapUnmanaged([:0]const u8) = null;
var lock: std.atomic.Mutex = .unlocked;
/// Holds `vars` and its strings, which are never freed; callers hold `lock`.
var storage_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);

/// Adopts the environment passed to main. Call once, before other threads start.
pub fn init(environ: Environ) void {
    inherited = environ;
    vars = null;
}

var process_io: ?std.Io = null;

/// Adopts the `std.Io` passed to main, for process-wide state loaded on first
/// use deep inside code that is given none. Call once, before other threads start.
pub fn initIo(value: std.Io) void {
    process_io = value;
}

/// The process's `std.Io`, as main received it; `std.testing.io` in tests.
pub fn io() std.Io {
    if (process_io) |value| return value;
    if (builtin.is_test) return std.testing.io;
    @panic("desktop-env: std.Io used before main adopted it");
}

/// What a socket has when it stops blocking a peek.
pub const SocketState = enum { readable, hangup, failed };

/// Waits until blocking socket `fd` has data to read, has hung up or has
/// failed, without consuming anything; null when `timeout` passes first.
pub fn peekSocket(io_: std.Io, fd: i32, timeout: std.Io.Timeout) error{ Canceled, IoFailed }!?SocketState {
    var message = [_]std.Io.net.IncomingMessage{.init};
    var byte: [1]u8 = undefined;
    const result = io_.operateTimeout(.{ .net_receive = .{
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
pub fn waitReadable(io_: std.Io, fd: i32, timeout: std.Io.Timeout) error{ Canceled, IoFailed }!bool {
    return try peekSocket(io_, fd, timeout) != null;
}

/// Sets or clears O_NONBLOCK on `fd`. `std.Io` reads and writes wait by
/// blocking, so descriptors they use must be blocking.
pub fn setNonblocking(fd: i32, nonblocking: bool) error{IoFailed}!void {
    const linux = std.os.linux;
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS) return error.IoFailed;
    const bit: usize = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
    const wanted = if (nonblocking) flags | bit else flags & ~bit;
    if (wanted != flags and linux.errno(linux.fcntl(fd, linux.F.SETFL, wanted)) != .SUCCESS) return error.IoFailed;
}

/// Converts a poll(2)-style millisecond timeout, negative meaning forever.
pub fn timeoutMs(ms: i64) std.Io.Timeout {
    if (ms < 0) return .none;
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

/// Callers hold `lock`.
fn current() error{OutOfMemory}!*std.StringArrayHashMapUnmanaged([:0]const u8) {
    if (vars) |*loaded| return loaded;
    // Test binaries start from the test runner's main, which keeps the block in std.testing.
    const base = if (builtin.is_test and inherited.block.isEmpty()) std.testing.environ else inherited;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    var block = Environ.Map.init(scratch.allocator());
    try block.putPosixBlock(base.block.view());
    var loaded: std.StringArrayHashMapUnmanaged([:0]const u8) = .empty;
    for (block.keys(), block.values()) |name, value| try put(&loaded, name, value);
    vars = loaded;
    return &vars.?;
}

fn put(map: *std.StringArrayHashMapUnmanaged([:0]const u8), name: []const u8, value: []const u8) error{OutOfMemory}!void {
    const storage = storage_arena.allocator();
    const entry = try map.getOrPut(storage, name);
    if (!entry.found_existing) entry.key_ptr.* = try storage.dupe(u8, name);
    entry.value_ptr.* = try storage.dupeSentinel(u8, value, 0);
}

fn acquire() void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
}

pub fn get(name: []const u8) ?[:0]const u8 {
    acquire();
    defer lock.unlock();
    return (current() catch return null).get(name);
}

pub fn set(name: []const u8, value: []const u8) error{ OutOfMemory, InvalidName }!void {
    if (!Environ.Map.validateKeyForPut(name)) return error.InvalidName;
    acquire();
    defer lock.unlock();
    try put(try current(), name, value);
}

pub fn unset(name: []const u8) error{OutOfMemory}!void {
    acquire();
    defer lock.unlock();
    _ = (try current()).swapRemove(name);
}

/// The current environment, for a child process.
pub fn createMap(allocator: std.mem.Allocator) error{OutOfMemory}!Environ.Map {
    acquire();
    defer lock.unlock();
    const map = try current();
    var result = Environ.Map.init(allocator);
    errdefer result.deinit();
    for (map.keys(), map.values()) |name, value| try result.put(name, value);
    return result;
}

test "changes override the inherited environment and reach child maps" {
    const name = "DESKTOP_ENV_TEST_VARIABLE";
    try std.testing.expectEqual(@as(?[:0]const u8, null), get(name));
    try set(name, "first");
    try set(name, "second");
    try std.testing.expectEqualStrings("second", get(name).?);
    var map = try createMap(std.testing.allocator);
    defer map.deinit();
    try std.testing.expectEqualStrings("second", map.get(name).?);
    try unset(name);
    try std.testing.expectEqual(@as(?[:0]const u8, null), get(name));
    var cleared = try createMap(std.testing.allocator);
    defer cleared.deinit();
    try std.testing.expect(!cleared.contains(name));
    try std.testing.expectError(error.InvalidName, set("A=B", "x"));
}

test "unset hides inherited variables" {
    const path = get("PATH") orelse return error.SkipZigTest;
    const saved = try std.testing.allocator.dupe(u8, path);
    defer std.testing.allocator.free(saved);
    try unset("PATH");
    try std.testing.expectEqual(@as(?[:0]const u8, null), get("PATH"));
    try set("PATH", saved);
    try std.testing.expectEqualStrings(saved, get("PATH").?);
}
