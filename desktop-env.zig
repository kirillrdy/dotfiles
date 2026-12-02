//! The process environment as the desktop sees it, without libc.
//!
//! `main` creates one `Environment` from the block the kernel passed to the
//! process and hands it to whatever reads or changes variables. `set` and
//! `unset` change a copy of the block that reaches children through
//! `createMap`, never libc's environ, so C libraries linked into the process
//! keep seeing the environment they started with.
const std = @import("std");
const Environ = std.process.Environ;

pub const Environment = struct {
    inherited: Environ,
    /// Holds `vars` and its strings. Replaced values are freed only by
    /// `deinit`, so slices returned by `get` stay valid until then.
    storage: std.heap.ArenaAllocator,
    /// Copied from the inherited block on first use; callers hold `lock`.
    vars: ?std.StringArrayHashMapUnmanaged([:0]const u8) = null,
    lock: std.atomic.Mutex = .unlocked,

    /// Copies `environ` lazily into memory from `allocator`.
    pub fn init(allocator: std.mem.Allocator, environ: Environ) Environment {
        return .{ .inherited = environ, .storage = .init(allocator) };
    }

    /// Frees the copy; slices from `get` are invalid afterwards.
    pub fn deinit(self: *Environment) void {
        self.storage.deinit();
        self.* = undefined;
    }

    /// Callers hold `lock`.
    fn current(self: *Environment) error{OutOfMemory}!*std.StringArrayHashMapUnmanaged([:0]const u8) {
        if (self.vars) |*loaded| return loaded;
        var scratch = std.heap.ArenaAllocator.init(self.storage.child_allocator);
        defer scratch.deinit();
        var block = Environ.Map.init(scratch.allocator());
        try block.putPosixBlock(self.inherited.block.view());
        var loaded: std.StringArrayHashMapUnmanaged([:0]const u8) = .empty;
        for (block.keys(), block.values()) |name, value| try self.put(&loaded, name, value);
        self.vars = loaded;
        return &self.vars.?;
    }

    fn put(self: *Environment, map: *std.StringArrayHashMapUnmanaged([:0]const u8), name: []const u8, value: []const u8) error{OutOfMemory}!void {
        const a = self.storage.allocator();
        const entry = try map.getOrPut(a, name);
        if (!entry.found_existing) entry.key_ptr.* = try a.dupe(u8, name);
        entry.value_ptr.* = try a.dupeSentinel(u8, value, 0);
    }

    fn acquire(self: *Environment) void {
        while (!self.lock.tryLock()) std.atomic.spinLoopHint();
    }

    pub fn get(self: *Environment, name: []const u8) ?[:0]const u8 {
        self.acquire();
        defer self.lock.unlock();
        return (self.current() catch return null).get(name);
    }

    pub fn set(self: *Environment, name: []const u8, value: []const u8) error{ OutOfMemory, InvalidName }!void {
        if (!Environ.Map.validateKeyForPut(name)) return error.InvalidName;
        self.acquire();
        defer self.lock.unlock();
        try self.put(try self.current(), name, value);
    }

    pub fn unset(self: *Environment, name: []const u8) error{OutOfMemory}!void {
        self.acquire();
        defer self.lock.unlock();
        _ = (try self.current()).swapRemove(name);
    }

    /// The current environment, for a child process.
    pub fn createMap(self: *Environment, allocator: std.mem.Allocator) error{OutOfMemory}!Environ.Map {
        self.acquire();
        defer self.lock.unlock();
        const map = try self.current();
        var result = Environ.Map.init(allocator);
        errdefer result.deinit();
        for (map.keys(), map.values()) |name, value| try result.put(name, value);
        return result;
    }
};

test "changes override the inherited environment and reach child maps" {
    var environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer environment.deinit();
    const name = "DESKTOP_ENV_TEST_VARIABLE";
    try std.testing.expectEqual(@as(?[:0]const u8, null), environment.get(name));
    try environment.set(name, "first");
    try environment.set(name, "second");
    try std.testing.expectEqualStrings("second", environment.get(name).?);
    var map = try environment.createMap(std.testing.allocator);
    defer map.deinit();
    try std.testing.expectEqualStrings("second", map.get(name).?);
    try environment.unset(name);
    try std.testing.expectEqual(@as(?[:0]const u8, null), environment.get(name));
    var cleared = try environment.createMap(std.testing.allocator);
    defer cleared.deinit();
    try std.testing.expect(!cleared.contains(name));
    try std.testing.expectError(error.InvalidName, environment.set("A=B", "x"));
}

test "unset hides inherited variables" {
    var environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer environment.deinit();
    const path = environment.get("PATH") orelse return error.SkipZigTest;
    const saved = try std.testing.allocator.dupe(u8, path);
    defer std.testing.allocator.free(saved);
    try environment.unset("PATH");
    try std.testing.expectEqual(@as(?[:0]const u8, null), environment.get("PATH"));
    try environment.set("PATH", saved);
    try std.testing.expectEqualStrings(saved, environment.get("PATH").?);
}
