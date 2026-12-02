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
/// Copied from the inherited block on first use. Replaced values are freed
/// only by `deinit`, so slices returned by `get` stay valid until then.
var vars: ?std.StringArrayHashMapUnmanaged([:0]const u8) = null;
var lock: std.atomic.Mutex = .unlocked;
/// Holds `vars` and its strings, in the allocator main passed to `init`;
/// callers hold `lock`.
var storage: ?std.heap.ArenaAllocator = null;

/// Adopts the environment and an allocator from main. Call once, before
/// other threads start; `deinit` after the last use.
pub fn init(allocator: std.mem.Allocator, environ: Environ) void {
    inherited = environ;
    vars = null;
    storage = .init(allocator);
}

/// Frees the copied environment; slices from `get` are invalid afterwards.
pub fn deinit() void {
    if (storage) |*copy| copy.deinit();
    storage = null;
    vars = null;
}

/// Callers hold `lock`.
fn arena() *std.heap.ArenaAllocator {
    if (storage == null) {
        // Test binaries start from the test runner's main, which calls no init;
        // the copy outlives every test, so it cannot use the leak-checked
        // std.testing.allocator.
        if (!builtin.is_test) @panic("desktop-env: used before main called init");
        storage = .init(std.heap.page_allocator);
    }
    return &storage.?;
}

/// Callers hold `lock`.
fn current() error{OutOfMemory}!*std.StringArrayHashMapUnmanaged([:0]const u8) {
    if (vars) |*loaded| return loaded;
    // Test binaries start from the test runner's main, which keeps the block in std.testing.
    const base = if (builtin.is_test and inherited.block.isEmpty()) std.testing.environ else inherited;
    var scratch = std.heap.ArenaAllocator.init(arena().child_allocator);
    defer scratch.deinit();
    var block = Environ.Map.init(scratch.allocator());
    try block.putPosixBlock(base.block.view());
    var loaded: std.StringArrayHashMapUnmanaged([:0]const u8) = .empty;
    for (block.keys(), block.values()) |name, value| try put(&loaded, name, value);
    vars = loaded;
    return &vars.?;
}

fn put(map: *std.StringArrayHashMapUnmanaged([:0]const u8), name: []const u8, value: []const u8) error{OutOfMemory}!void {
    const a = arena().allocator();
    const entry = try map.getOrPut(a, name);
    if (!entry.found_existing) entry.key_ptr.* = try a.dupe(u8, name);
    entry.value_ptr.* = try a.dupeSentinel(u8, value, 0);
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
