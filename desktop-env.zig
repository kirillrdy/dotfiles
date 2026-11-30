//! The process environment as the desktop sees it, without libc.
//!
//! `main` hands over the block the kernel passed to the process. Changes made
//! with `set` and `unset` stay here: they reach children through `createMap`,
//! never through libc's environ, so C libraries linked into the process keep
//! seeing the environment they started with.
const std = @import("std");
const builtin = @import("builtin");
const Environ = std.process.Environ;

var inherited: Environ = .{ .block = .empty };
var initialized = false;
/// Overrides of the inherited block; null marks a removed variable. Replaced
/// values are never freed, so slices returned by `get` stay valid.
var changes: std.StringArrayHashMapUnmanaged(?[:0]const u8) = .empty;
var lock: std.atomic.Mutex = .unlocked;
const storage = std.heap.page_allocator;

/// Adopts the environment passed to main. Call once, before other threads start.
pub fn init(environ: Environ) void {
    inherited = environ;
    initialized = true;
}

fn base() Environ {
    // Test binaries start from the test runner's main, which keeps the block in std.testing.
    if (!initialized and builtin.is_test) return std.testing.environ;
    return inherited;
}

fn acquire() void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
}

pub fn get(name: []const u8) ?[:0]const u8 {
    acquire();
    defer lock.unlock();
    if (changes.get(name)) |value| return value;
    return base().getPosix(name);
}

pub fn set(name: []const u8, value: []const u8) error{ OutOfMemory, InvalidName }!void {
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "=\x00") != null) return error.InvalidName;
    acquire();
    defer lock.unlock();
    const copy = try storage.dupeSentinel(u8, value, 0);
    errdefer storage.free(copy);
    const entry = try changes.getOrPut(storage, name);
    if (!entry.found_existing) entry.key_ptr.* = storage.dupe(u8, name) catch |err| {
        changes.swapRemoveAt(entry.index);
        return err;
    };
    entry.value_ptr.* = copy;
}

pub fn unset(name: []const u8) error{OutOfMemory}!void {
    acquire();
    defer lock.unlock();
    const entry = try changes.getOrPut(storage, name);
    if (!entry.found_existing) entry.key_ptr.* = storage.dupe(u8, name) catch |err| {
        changes.swapRemoveAt(entry.index);
        return err;
    };
    entry.value_ptr.* = null;
}

/// The current environment, for a child process.
pub fn createMap(allocator: std.mem.Allocator) error{OutOfMemory}!Environ.Map {
    var map = base().createMap(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The kernel's block is NAME=value strings; anything else is skipped, as by libc.
        else => Environ.Map.init(allocator),
    };
    errdefer map.deinit();
    acquire();
    defer lock.unlock();
    for (changes.keys(), changes.values()) |name, value| {
        if (value) |text| try map.put(name, text) else _ = map.swapRemove(name);
    }
    return map;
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
