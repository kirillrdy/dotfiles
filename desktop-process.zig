//! Child processes in Zig: command-line parsing and quoting as GLib's shell
//! helpers, starting programs with exec failures reported to the caller, and
//! watching children on the main loop through a pidfd, as GSubprocess did.
const std = @import("std");
const fdio = @import("desktop-fd");
const mainloop = @import("desktop-loop");
const linux = std.os.linux;

/// Splits a command line as g_shell_parse_argv: blanks separate words, single
/// quotes are literal, double quotes allow \ before $ ` " \ and newline, a
/// backslash outside quotes escapes the next byte, and # starts a comment at
/// the beginning of a word. Nothing is expanded.
pub fn shellParse(allocator: std.mem.Allocator, command: []const u8) ![][]u8 {
    var words: std.ArrayList([]u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const byte = command[i];
        switch (byte) {
            ' ', '\t', '\n' => {
                if (in_word) {
                    try words.append(allocator, try word.toOwnedSlice(allocator));
                    in_word = false;
                }
            },
            '#' => if (in_word) try word.append(allocator, byte) else {
                while (i < command.len and command[i] != '\n') i += 1;
            },
            '\\' => {
                in_word = true;
                if (i + 1 >= command.len) return error.InvalidCommand;
                i += 1;
                // A backslash-newline pair joins lines.
                if (command[i] != '\n') try word.append(allocator, command[i]);
            },
            '\'' => {
                in_word = true;
                const close = std.mem.indexOfScalarPos(u8, command, i + 1, '\'') orelse return error.InvalidCommand;
                try word.appendSlice(allocator, command[i + 1 .. close]);
                i = close;
            },
            '"' => {
                in_word = true;
                i += 1;
                while (true) : (i += 1) {
                    if (i >= command.len) return error.InvalidCommand;
                    switch (command[i]) {
                        '"' => break,
                        '\\' => if (i + 1 < command.len and std.mem.indexOfScalar(u8, "$`\"\\\n", command[i + 1]) != null) {
                            i += 1;
                            if (command[i] != '\n') try word.append(allocator, command[i]);
                        } else try word.append(allocator, '\\'),
                        else => |value| try word.append(allocator, value),
                    }
                }
            },
            else => {
                in_word = true;
                try word.append(allocator, byte);
            },
        }
    }
    if (in_word) try words.append(allocator, try word.toOwnedSlice(allocator));
    if (words.items.len == 0) return error.EmptyCommand;
    return words.toOwnedSlice(allocator);
}

/// Appends `value` single-quoted for a shell, as g_shell_quote.
pub fn shellQuote(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(allocator, '\'');
    for (value) |byte| if (byte == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, byte);
    try out.append(allocator, '\'');
}

pub const Options = struct {
    /// Working directory for the program.
    directory: ?[]const u8 = null,
    /// Entries added to the environment, replacing inherited ones of the same name.
    environment: []const []const u8 = &.{},
};

pub const SpawnError = error{ FileNotFound, AccessDenied, SpawnFailed, EmptyCommand, OutOfMemory };

fn reapDetached(ptr: *anyopaque) bool {
    const pid: linux.pid_t = @intCast(@intFromPtr(ptr));
    var status: i32 = 0;
    const rc = linux.wait4(pid, &status, linux.W.NOHANG, null);
    return (linux.errno(rc) == .SUCCESS and rc == 0) or linux.errno(rc) == .INTR;
}

/// Starts `args` in its own process group. When `loop` is given, a non-allocating
/// timer reaps the child once it exits so long-running sessions leave no zombies.
pub fn spawnDetached(io: std.Io, environ: *const std.process.Environ.Map, gpa: std.mem.Allocator, loop: ?*mainloop.MainLoop, args: []const []const u8, options: Options) SpawnError!void {
    if (args.len == 0) return error.EmptyCommand;
    var extra_env: ?std.process.Environ.Map = null;
    defer if (extra_env) |*m| m.deinit();
    if (options.environment.len > 0) {
        extra_env = try environ.clone(gpa);
        for (options.environment) |entry| {
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return error.SpawnFailed;
            try extra_env.?.put(entry[0..eq], entry[eq + 1 ..]);
        }
    }
    const child = std.process.spawn(io, .{
        .argv = args,
        .environ_map = if (extra_env) |*m| m else environ,
        .cwd = if (options.directory) |dir| .{ .path = dir } else .inherit,
        .pgid = 0,
    }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => error.FileNotFound,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.OutOfMemory => error.OutOfMemory,
        else => error.SpawnFailed,
    };
    if (loop) |l| if (child.id) |pid| {
        _ = l.timeout(500, @as(*anyopaque, @ptrFromInt(@as(usize, @intCast(pid)))), reapDetached);
    };
}

pub const SelfReadyOptions = struct {
    stdin: std.process.SpawnOptions.StdIo = .inherit,
    stdout: std.process.SpawnOptions.StdIo = .inherit,
};

pub const SelfReadyError = error{ PipeFailed, SpawnFailed, NotReady, OutOfMemory };

/// Starts a fresh image of this program in its own process group, so nothing
/// of this process's threads or allocator state carries over, and waits until
/// it writes "1" to a pipe whose descriptor number follows `args`. Fails with
/// error.NotReady, once the child is reaped, if it writes anything else or
/// closes the pipe first.
pub fn spawnSelfReady(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, args: []const []const u8, options: SelfReadyOptions) SelfReadyError!void {
    const argv = try allocator.alloc([]const u8, args.len + 1);
    defer allocator.free(argv);
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
    defer _ = linux.close(fds[0]);
    var number: [16]u8 = undefined;
    @memcpy(argv[0..args.len], args);
    argv[args.len] = std.fmt.bufPrint(&number, "{d}", .{fds[1]}) catch unreachable;
    const report = fdio.blockingFile(fds[1]);
    var child = std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = "/proc/self/exe" } },
        .argv = argv,
        .environ_map = environ,
        .stdin = options.stdin,
        .stdout = options.stdout,
        .inherit_files = &.{report},
        .pgid = 0,
    }) catch {
        _ = linux.close(fds[1]);
        return error.SpawnFailed;
    };
    _ = linux.close(fds[1]);
    const ready = fdio.blockingFile(fds[0]);
    var byte: [1]u8 = .{0};
    var buffers = [_][]u8{&byte};
    const got = ready.readStreaming(io, &buffers) catch 0;
    if (got != 1 or byte[0] != '1') {
        _ = child.wait(io) catch {};
        return error.NotReady;
    }
}

/// How a watched child finished.
pub const Result = struct {
    /// The exit code, or null when a signal ended the process.
    code: ?u8,
    signal: ?u32 = null,

    pub fn successful(self: Result) bool {
        return self.code == 0;
    }

    /// A description of a failure, as g_subprocess_wait_check reports it.
    pub fn describe(self: Result, buffer: []u8) []const u8 {
        if (self.code) |code| return std.fmt.bufPrint(buffer, "Child process exited with code {d}", .{code}) catch "Child process failed";
        return std.fmt.bufPrint(buffer, "Child process killed by signal {d}", .{self.signal orelse 0}) catch "Child process failed";
    }
};

pub const Done = *const fn (?*anyopaque, *const Result) void;

/// A child watched on the event loop via `std.Io`. `done` runs once on the
/// main loop's thread after the process exits; may be started from any thread.
pub const Process = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    child: std.process.Child,
    term: ?std.process.Child.Term = null,
    started: std.Io.Event = .unset,
    wait_future: ?std.Io.Future(void) = null,
    done: Done,
    context: ?*anyopaque,

    pub fn spawn(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, args: []const []const u8, done: Done, context: ?*anyopaque) SpawnError!void {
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

test "command lines split and quote like GLib" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const words = try shellParse(allocator, "env 'a b' \"c \\\"d\\\" \\x\" e\\ f #comment\n g");
    const expected = [_][]const u8{ "env", "a b", "c \"d\" \\x", "e f", "g" };
    try std.testing.expectEqual(expected.len, words.len);
    for (expected, words) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expectError(error.InvalidCommand, shellParse(allocator, "'unterminated"));
    try std.testing.expectError(error.EmptyCommand, shellParse(allocator, "  # only a comment"));
    var quoted: std.ArrayList(u8) = .empty;
    try shellQuote(allocator, &quoted, "it's");
    try std.testing.expectEqualStrings("'it'\\''s'", quoted.items);
}

test "detached programs report exec failures" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const allocator = std.testing.allocator;
    try spawnDetached(std.testing.io, environ, allocator, null, &.{ "true", "argument" }, .{});
    try std.testing.expectError(error.FileNotFound, spawnDetached(std.testing.io, environ, allocator, null, &.{"/nonexistent/desktop-process-test"}, .{}));
    try std.testing.expectError(error.FileNotFound, spawnDetached(std.testing.io, environ, allocator, null, &.{"desktop-process-test-missing-program"}, .{}));
    try std.testing.expectError(error.FileNotFound, spawnDetached(std.testing.io, environ, allocator, null, &.{"true"}, .{ .directory = "/nonexistent/directory" }));
}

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
