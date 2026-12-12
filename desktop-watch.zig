//! Directory change notification over inotify, in Zig, as GIO's directory
//! monitors provided it: any change inside a watched directory is reported,
//! and a directory that does not exist yet is polled for and reported once it
//! appears.
const std = @import("std");
const fdio = @import("desktop-fd");
const mainloop = @import("desktop-loop");
const linux = std.os.linux;

const events: u32 = linux.IN.CREATE | linux.IN.DELETE | linux.IN.MODIFY | linux.IN.ATTRIB | linux.IN.CLOSE_WRITE |
    linux.IN.MOVED_FROM | linux.IN.MOVED_TO | linux.IN.DELETE_SELF | linux.IN.MOVE_SELF;

/// GIO looks for missing directories every four seconds.
const missing_poll_ms = 4000;

pub const Watcher = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    fd: linux.fd_t,
    reader: ?std.Io.Future(void) = null,
    resume_event: std.Io.Event = .unset,
    deliver_source: std.atomic.Value(u32) = .init(0),
    read_buf: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined,
    read_len: usize = 0,
    poll: c_uint = 0,
    directories: std.ArrayList(Directory) = .empty,
    changed: *const fn (?*anyopaque) void,
    context: ?*anyopaque,

    const Directory = struct { path: [:0]u8, wd: ?i32 = null };

    /// `changed` runs on the main loop after directory contents change.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, loop: *mainloop.MainLoop, changed: *const fn (?*anyopaque) void, context: ?*anyopaque) !*Watcher {
        const opened = linux.inotify_init1(linux.IN.CLOEXEC);
        if (linux.errno(opened) != .SUCCESS) return error.WatchUnavailable;
        const self = allocator.create(Watcher) catch |err| {
            _ = linux.close(@intCast(opened));
            return err;
        };
        self.* = .{ .allocator = allocator, .io = io, .loop = loop, .fd = @intCast(opened), .changed = changed, .context = context };
        self.reader = io.concurrent(readLoop, .{self}) catch |err| {
            _ = linux.close(self.fd);
            allocator.destroy(self);
            return err;
        };
        return self;
    }

    pub fn destroy(self: *Watcher) void {
        if (self.reader) |*f| f.cancel(self.io);
        const pending = self.deliver_source.swap(0, .acq_rel);
        if (pending != 0) _ = self.loop.remove(pending);
        if (self.poll != 0) _ = self.loop.remove(self.poll);
        _ = linux.close(self.fd);
        for (self.directories.items) |directory| self.allocator.free(directory.path);
        self.directories.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Watches a directory, which need not exist yet.
    pub fn watch(self: *Watcher, path: []const u8) !void {
        const owned = try self.allocator.dupeSentinel(u8, path, 0);
        errdefer self.allocator.free(owned);
        try self.directories.append(self.allocator, .{ .path = owned });
        const directory = &self.directories.items[self.directories.items.len - 1];
        if (!self.attach(directory)) self.pollMissing();
    }

    fn attach(self: *Watcher, directory: *Directory) bool {
        const added = linux.inotify_add_watch(self.fd, directory.path, events | linux.IN.ONLYDIR);
        if (linux.errno(added) != .SUCCESS) return false;
        directory.wd = @intCast(added);
        return true;
    }

    fn pollMissing(self: *Watcher) void {
        if (self.poll == 0) self.poll = self.loop.timeout(missing_poll_ms, self, checkMissing);
    }

    fn checkMissing(self: *Watcher) bool {
        var appeared = false;
        var still_missing = false;
        for (self.directories.items) |*directory| {
            if (directory.wd != null) continue;
            if (self.attach(directory)) appeared = true else still_missing = true;
        }
        if (appeared) self.changed(self.context);
        if (still_missing) return true;
        self.poll = 0;
        return false;
    }

    fn readLoop(self: *Watcher) void {
        const file = fdio.blockingFile(self.fd);
        while (true) {
            var bufs = [_][]u8{&self.read_buf};
            const op = self.io.operate(.{ .file_read_streaming = .{ .file = file, .data = &bufs } }) catch |err| switch (err) {
                error.Canceled => return,
            };
            const got = op.file_read_streaming catch return;
            if (got == 0) return;
            self.read_len = got;
            self.resume_event.reset();
            self.deliver_source.store(self.loop.timeout(0, self, deliver), .release);
            self.resume_event.wait(self.io) catch return;
        }
    }

    fn deliver(self: *Watcher) bool {
        self.deliver_source.store(0, .release);
        var any = false;
        var offset: usize = 0;
        while (offset + @sizeOf(linux.inotify_event) <= self.read_len) {
            const event: *const linux.inotify_event = @ptrCast(@alignCast(&self.read_buf[offset]));
            offset += @sizeOf(linux.inotify_event) + event.len;
            any = true;
            // A removed directory goes back to waiting for its return.
            if (event.mask & linux.IN.IGNORED != 0) for (self.directories.items) |*directory| {
                if (directory.wd == event.wd) {
                    directory.wd = null;
                    self.pollMissing();
                }
            };
        }
        self.resume_event.set(self.io);
        if (any) self.changed(self.context);
        return false;
    }
};

test "directory changes, deletion and late creation are reported" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const allocator = std.testing.allocator;
    const paths = @import("desktop-paths.zig");
    const Count = struct {
        value: usize = 0,
        fn changed(data: ?*anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(data));
            self.value += 1;
        }
        fn wait(self: *@This(), io: std.Io, event_loop: *mainloop.MainLoop, above: usize, seconds: i64) !void {
            const deadline = std.Io.Clock.awake.now(io).toMicroseconds() + seconds * std.time.us_per_s;
            while (self.value <= above) {
                if (std.Io.Clock.awake.now(io).toMicroseconds() > deadline) return error.Timeout;
                _ = event_loop.iteration(false);
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
        }
    };
    var count: Count = .{};
    const watcher = try Watcher.create(allocator, std.testing.io, loop, &Count.changed, &count);
    defer watcher.destroy();
    var dirs: paths.Dirs = try .load(allocator, std.testing.io, environ);
    defer dirs.deinit();
    const base = try std.fmt.allocPrintSentinel(allocator, "{s}/desktop-watch-test-{d}", .{ dirs.runtime, linux.getpid() }, 0);
    defer allocator.free(base);
    const missing = try std.fmt.allocPrintSentinel(allocator, "{s}/later", .{base}, 0);
    defer allocator.free(missing);
    try paths.makeDirectories(std.testing.io, base, 0o700);
    try watcher.watch(base);
    try watcher.watch(missing);
    const file = try std.fmt.allocPrintSentinel(allocator, "{s}/file", .{base}, 0);
    defer allocator.free(file);
    const created = try std.Io.Dir.cwd().createFile(std.testing.io, file, .{ .permissions = .fromMode(0o600) });
    created.close(std.testing.io);
    try count.wait(std.testing.io, loop, 0, 2);
    const before = count.value;
    try paths.makeDirectories(std.testing.io, missing, 0o700);
    try count.wait(std.testing.io, loop, before, 6);
    std.Io.Dir.cwd().deleteFile(std.testing.io, file) catch {};
    std.Io.Dir.cwd().deleteDir(std.testing.io, missing) catch {};
    std.Io.Dir.cwd().deleteDir(std.testing.io, base) catch {};
}
