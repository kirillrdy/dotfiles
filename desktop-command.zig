//! Observe desktop commands without blocking the compositor or UI thread.
const std = @import("std");
const mainloop = @import("desktop-loop");

pub fn launch(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, name: []const u8, argv: []const []const u8) void {
    const pending = allocator.create(Pending) catch @panic("command allocation");
    pending.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .name = allocator.dupe(u8, name) catch @panic("command allocation") };
    Process.spawn(allocator, io, environ, loop, argv, &exited, pending) catch |err| {
        pending.destroy();
        var buffer: [512]u8 = undefined;
        return report(allocator, io, environ, loop, name, std.fmt.bufPrint(&buffer, "Failed to execute child process “{s}” ({s})", .{ argv[0], switch (err) {
            error.FileNotFound => "No such file or directory",
            error.AccessDenied => "Permission denied",
            else => @errorName(err),
        } }) catch "Failed to execute child process");
    };
}

/// Something the running shell does on request: from a key binding, a panel
/// click, or a `desktop-zig VERB…` command line forwarded over the session bus.
pub const Action = union(enum) {
    overview,
    overview_corner,
    lock,
    settings: Page,
    media: Media,

    pub const Page = @import("desktop-settings.zig").Mode;
    pub const Media = @import("desktop-osd.zig").Work;
    pub const volume_up = parse(&.{ "volume", "up" }).?;
    pub const volume_down = parse(&.{ "volume", "down" }).?;
    pub const volume_mute = parse(&.{ "volume", "mute" }).?;
    pub const microphone_mute = parse(&.{ "microphone", "mute" }).?;
    pub const brightness_up = parse(&.{ "brightness", "up" }).?;
    pub const brightness_down = parse(&.{ "brightness", "down" }).?;

    /// The action named by command-line words such as `settings sound`.
    pub fn parse(args: []const []const u8) ?Action {
        if (args.len == 1 and std.mem.eql(u8, args[0], "overview")) return .overview;
        if (args.len == 1 and std.mem.eql(u8, args[0], "overview-corner")) return .overview_corner;
        if (args.len == 1 and std.mem.eql(u8, args[0], "lock")) return .lock;
        if (args.len >= 1 and args.len <= 2 and std.mem.eql(u8, args[0], "settings")) {
            if (args.len == 1) return .{ .settings = .network };
            return .{ .settings = std.meta.stringToEnum(Page, args[1]) orelse return null };
        }
        if (@import("desktop-osd.zig").parseCommand(args)) |work| return .{ .media = work };
        return null;
    }
};

/// The running shell's action handler. The shell registers it on its main loop
/// while it serves, so the compositor and panels in the same process reach it directly.
pub const Shell = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, Action) anyerror!void,
    pub const key = "desktop-shell-commands";
};

/// Runs `action` on `loop`'s thread after the current event; callable from any thread.
/// A bare compositor has no shell, so there the action only reports the failure.
pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, action: Action) void {
    const Posted = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        loop: *mainloop.MainLoop,
        action: Action,
        fn run(self: *@This()) bool {
            defer self.allocator.destroy(self);
            const name = @tagName(self.action);
            const handler = self.loop.getShared(Shell, Shell.key) orelse {
                report(self.allocator, self.io, self.environ, self.loop, name, "SessionNotRunning");
                return false;
            };
            handler.run(handler.context, self.action) catch |err| report(self.allocator, self.io, self.environ, self.loop, name, @errorName(err));
            return false;
        }
    };
    const posted = allocator.create(Posted) catch return;
    posted.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .action = action };
    _ = loop.idle(posted, Posted.run);
}

test "actions parse from their command-line words" {
    try std.testing.expectEqual(Action.overview, Action.parse(&.{"overview"}).?);
    try std.testing.expectEqual(Action.overview_corner, Action.parse(&.{"overview-corner"}).?);
    try std.testing.expectEqual(Action.lock, Action.parse(&.{"lock"}).?);
    try std.testing.expectEqual(Action{ .settings = .network }, Action.parse(&.{"settings"}).?);
    try std.testing.expectEqual(Action{ .settings = .power }, Action.parse(&.{ "settings", "power" }).?);
    try std.testing.expectEqualDeep(Action{ .media = .{ .kind = .volume, .delta = -5 } }, Action.parse(&.{ "volume", "down" }).?);
    try std.testing.expect(Action.parse(&.{ "settings", "bogus" }) == null);
    try std.testing.expect(Action.parse(&.{ "lock", "now" }) == null);
}

const Pending = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    name: []u8,

    fn destroy(self: *Pending) void {
        self.allocator.free(self.name);
        self.allocator.destroy(self);
    }
};

fn exited(data: ?*anyopaque, result: *const Result) void {
    const pending: *Pending = @ptrCast(@alignCast(data.?));
    defer pending.destroy();
    if (result.successful()) return;
    var buffer: [128]u8 = undefined;
    report(pending.allocator, pending.io, pending.environ, pending.loop, pending.name, result.describe(&buffer));
}

fn report(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, name: []const u8, reason: []const u8) void {
    std.log.err("{s}: {s}", .{ name, reason });
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(allocator);
    escapeMarkup(allocator, &message, name) catch return;
    message.appendSlice(allocator, ": ") catch return;
    escapeMarkup(allocator, &message, reason) catch return;
    @import("desktop-notifications.zig").send(allocator, io, environ, loop, .{ .app = "Desktop", .icon = "dialog-error-symbolic", .summary = "Desktop command failed", .body = message.items });
}

/// Escapes text for notification body markup, as g_markup_escape_text.
pub fn escapeMarkup(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |byte| switch (byte) {
        '&' => try out.appendSlice(allocator, "&amp;"),
        '<' => try out.appendSlice(allocator, "&lt;"),
        '>' => try out.appendSlice(allocator, "&gt;"),
        '\'' => try out.appendSlice(allocator, "&apos;"),
        '"' => try out.appendSlice(allocator, "&quot;"),
        else => try out.append(allocator, byte),
    };
}

test "markup escaping encodes XML entities" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "plain", "plain" },
        .{ "a & b <c> \"d\" 'e'", "a &amp; b &lt;c&gt; &quot;d&quot; &apos;e&apos;" },
        .{ "東京 &amp;", "東京 &amp;amp;" },
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try escapeMarkup(allocator, &out, case[0]);
        try std.testing.expectEqualStrings(case[1], out.items);
    }
}

const SpawnError = error{ FileNotFound, AccessDenied, SpawnFailed, EmptyCommand, OutOfMemory };

const Result = struct {
    code: ?u8,
    signal: ?u32 = null,

    fn successful(self: Result) bool {
        return self.code == 0;
    }

    fn describe(self: Result, buffer: []u8) []const u8 {
        if (self.code) |code| return std.fmt.bufPrint(buffer, "Child process exited with code {d}", .{code}) catch "Child process failed";
        return std.fmt.bufPrint(buffer, "Child process killed by signal {d}", .{self.signal orelse 0}) catch "Child process failed";
    }
};

const Done = *const fn (?*anyopaque, *const Result) void;

/// A child watched on the event loop via `std.Io`. `done` runs once on the
/// main loop's thread after the process exits; may be started from any thread.
const Process = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    child: std.process.Child,
    term: ?std.process.Child.Term = null,
    started: std.Io.Event = .unset,
    wait_future: ?std.Io.Future(void) = null,
    done: Done,
    context: ?*anyopaque,

    fn spawn(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, args: []const []const u8, done: Done, context: ?*anyopaque) SpawnError!void {
        if (args.len == 0) return error.EmptyCommand;
        var child = std.process.spawn(io, .{
            .argv = args,
            .environ_map = environ,
        }) catch |err| return switch (err) {
            error.FileNotFound, error.NotDir => error.FileNotFound,
            error.AccessDenied, error.PermissionDenied => error.AccessDenied,
            error.OutOfMemory => error.OutOfMemory,
            else => error.SpawnFailed,
        };
        const self = gpa.create(Process) catch |err| {
            _ = child.wait(io) catch {};
            return err;
        };
        self.* = .{ .allocator = gpa, .io = io, .loop = loop, .child = child, .done = done, .context = context };
        self.wait_future = io.concurrent(waitWork, .{self}) catch |err| {
            _ = self.child.wait(io) catch {};
            gpa.destroy(self);
            return switch (err) {
                error.ConcurrencyUnavailable => error.SpawnFailed,
            };
        };
        // Publish `wait_future` before `waitWork` can schedule `waitDone` and free `self`.
        self.started.set(io);
    }

    fn waitWork(self: *Process) void {
        self.started.waitUncancelable(self.io);
        self.term = self.child.wait(self.io) catch std.process.Child.Term{ .unknown = 0 };
        _ = self.loop.timeout(0, self, waitDone);
    }

    fn waitDone(self: *Process) bool {
        if (self.wait_future) |*f| f.await(self.io);
        const term = self.term orelse std.process.Child.Term{ .unknown = 0 };
        const result: Result = switch (term) {
            .exited => |code| .{ .code = code },
            .signal => |sig| .{ .code = null, .signal = @intCast(@backingInt(sig)) },
            .stopped => |sig| .{ .code = null, .signal = @intCast(@backingInt(sig)) },
            .unknown => |val| .{ .code = null, .signal = val },
        };
        self.done(self.context, &result);
        self.allocator.destroy(self);
        return false;
    }
};

test "watched processes report status and work across threads" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const allocator = std.testing.allocator;
    const Outcome = struct {
        result: ?Result = null,
        fn done(data: ?*anyopaque, result: *const Result) void {
            const self: *@This() = @ptrCast(@alignCast(data));
            self.result = result.*;
        }
        fn wait(self: *@This(), event_loop: *mainloop.MainLoop) Result {
            while (self.result == null) _ = event_loop.iteration(true);
            return self.result.?;
        }
    };
    var failing: Outcome = .{};
    try Process.spawn(allocator, std.testing.io, environ, loop, &.{ "sh", "-c", "exit 3" }, &Outcome.done, &failing);
    const failed = failing.wait(loop);
    try std.testing.expectEqual(@as(?u8, 3), failed.code);
    try std.testing.expect(!failed.successful());

    // Spawning fast children from a worker thread while the main loop pumps must not race on wait_future.
    const WorkerSpawn = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        loop: *mainloop.MainLoop,
        count: std.atomic.Value(u32) = .init(0),
        fn done(data: ?*anyopaque, _: *const Result) void {
            const self: *@This() = @ptrCast(@alignCast(data));
            _ = self.count.fetchAdd(1, .acq_rel);
        }
        fn run(self: *@This()) void {
            for (0..8) |_| {
                Process.spawn(self.gpa, self.io, self.environ, self.loop, &.{"true"}, &done, self) catch unreachable;
            }
        }
    };
    var worker_spawn: WorkerSpawn = .{ .gpa = allocator, .io = std.testing.io, .environ = environ, .loop = loop };
    var spawner = try std.testing.io.concurrent(WorkerSpawn.run, .{&worker_spawn});
    while (worker_spawn.count.load(.acquire) < 8) _ = loop.iteration(true);
    spawner.await(std.testing.io);

    try std.testing.expectError(error.FileNotFound, Process.spawn(allocator, std.testing.io, environ, loop, &.{"desktop-process-test-missing-program"}, &Outcome.done, &failing));
}
