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
pub fn shellParse(a: std.mem.Allocator, command: []const u8) ![][:0]u8 {
    var words: std.ArrayList([:0]u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const byte = command[i];
        switch (byte) {
            ' ', '\t', '\n' => {
                if (in_word) {
                    try words.append(a, try word.toOwnedSliceSentinel(a, 0));
                    in_word = false;
                }
            },
            '#' => if (in_word) try word.append(a, byte) else {
                while (i < command.len and command[i] != '\n') i += 1;
            },
            '\\' => {
                in_word = true;
                if (i + 1 >= command.len) return error.InvalidCommand;
                i += 1;
                // A backslash-newline pair joins lines.
                if (command[i] != '\n') try word.append(a, command[i]);
            },
            '\'' => {
                in_word = true;
                const close = std.mem.indexOfScalarPos(u8, command, i + 1, '\'') orelse return error.InvalidCommand;
                try word.appendSlice(a, command[i + 1 .. close]);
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
                            if (command[i] != '\n') try word.append(a, command[i]);
                        } else try word.append(a, '\\'),
                        else => |value| try word.append(a, value),
                    }
                }
            },
            else => {
                in_word = true;
                try word.append(a, byte);
            },
        }
    }
    if (in_word) try words.append(a, try word.toOwnedSliceSentinel(a, 0));
    if (words.items.len == 0) return error.EmptyCommand;
    return words.toOwnedSlice(a);
}

/// Appends `value` single-quoted for a shell, as g_shell_quote.
pub fn shellQuote(a: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(a, '\'');
    for (value) |byte| if (byte == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, byte);
    try out.append(a, '\'');
}

pub const Options = struct {
    /// Working directory for the program.
    directory: ?[]const u8 = null,
    /// Entries added to the environment, replacing inherited ones of the same name.
    environment: []const [:0]const u8 = &.{},
    /// An environment variable set to the program's own process ID, as GIO
    /// sets GIO_LAUNCHED_DESKTOP_FILE_PID.
    pid_variable: ?[]const u8 = null,
};

pub const SpawnError = error{ FileNotFound, AccessDenied, SpawnFailed, EmptyCommand, OutOfMemory };

/// Prepared exec state: everything the child needs, built before fork so the
/// child only makes system calls.
const Exec = struct {
    argv: [*:null]const ?[*:0]const u8,
    candidates: []const [:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[:0]const u8,
    options: Options,
    /// "NAME=" followed by room for the program's process ID, filled in by the child.
    pid_entry: ?[]u8 = null,

    fn prepare(environ: *const std.process.Environ.Map, a: std.mem.Allocator, args: []const [:0]const u8, options: Options) !Exec {
        if (args.len == 0) return error.EmptyCommand;
        const argv = try a.allocSentinel(?[*:0]const u8, args.len, null);
        for (args, argv) |arg, *slot| slot.* = arg.ptr;
        var candidates: std.ArrayList([:0]const u8) = .empty;
        if (std.mem.indexOfScalar(u8, args[0], '/') != null) {
            try candidates.append(a, args[0]);
        } else {
            var search = std.mem.splitScalar(u8, environ.get("PATH") orelse "/bin:/usr/bin", ':');
            while (search.next()) |dir| try candidates.append(a, try std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ if (dir.len == 0) "." else dir, args[0] }, 0));
        }
        var environment = try environ.clone(a);
        for (options.environment) |extra| {
            const eq = std.mem.indexOfScalar(u8, extra, '=') orelse return error.SpawnFailed;
            try environment.put(extra[0..eq], extra[eq + 1 ..]);
        }
        // Room for the process ID, which the child writes over the placeholder.
        if (options.pid_variable) |name| try environment.put(name, &@as([20]u8, @splat(' ')));
        const envp = try environment.createPosixBlock(a, .{});
        var pid_entry: ?[]u8 = null;
        if (options.pid_variable) |name| for (envp.slice) |entry| {
            const text = std.mem.span(entry.?);
            if (text.len > name.len and std.mem.startsWith(u8, text, name) and text[name.len] == '=') pid_entry = @constCast(text);
        };
        return .{
            .argv = argv,
            .candidates = candidates.items,
            .envp = envp.slice.ptr,
            .cwd = if (options.directory) |value| try a.dupeSentinel(u8, value, 0) else null,
            .options = options,
            .pid_entry = pid_entry,
        };
    }

    /// Runs in the child: set up descriptors and exec, or report errno and exit.
    fn run(self: *const Exec, report: linux.fd_t) noreturn {
        var empty: linux.sigset_t = linux.sigemptyset();
        _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);
        var failure: linux.E = .NOENT;
        if (self.pid_entry) |entry| {
            // Formatted without allocating: the child may only make system calls.
            var digits: [20]u8 = undefined;
            var value: usize = @intCast(linux.getpid());
            var start: usize = digits.len;
            while (true) {
                start -= 1;
                digits[start] = @intCast('0' + value % 10);
                value /= 10;
                if (value == 0) break;
            }
            const offset = std.mem.indexOfScalar(u8, entry, '=').? + 1;
            @memcpy(entry[offset..][0 .. digits.len - start], digits[start..]);
            entry[offset + digits.len - start] = 0;
        }
        // Only the standard streams survive exec, plus the report pipe until it succeeds.
        _ = linux.close_range(3, std.math.maxInt(linux.fd_t), .{ .CLOEXEC = true, .UNSHARE = false });
        if (self.cwd) |path| {
            const changed = linux.errno(linux.chdir(path));
            if (changed != .SUCCESS) fail(report, changed);
        }
        for (self.candidates) |candidate| {
            const result = linux.errno(linux.execve(candidate, self.argv, self.envp));
            // Like execvp, permission errors are remembered while the search continues.
            if (result == .ACCES or failure == .NOENT) failure = result;
        }
        fail(report, failure);
    }

    fn fail(report: linux.fd_t, failure: linux.E) noreturn {
        _ = linux.write(report, std.mem.asBytes(&failure), @sizeOf(linux.E));
        linux.exit_group(127);
    }
};

/// Reads the child's exec report: end of file means exec succeeded.
fn awaitExec(report: linux.fd_t) SpawnError!void {
    var failure: linux.E = .SUCCESS;
    while (true) {
        const got = linux.read(report, std.mem.asBytes(&failure), @sizeOf(linux.E));
        switch (linux.errno(got)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.SpawnFailed,
        }
        if (got == 0) return;
        return switch (failure) {
            .NOENT, .NOTDIR => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            else => error.SpawnFailed,
        };
    }
}

/// Runs `args` detached from this process, as g_spawn_async does without
/// G_SPAWN_DO_NOT_REAP_CHILD: an intermediate child forks the program and
/// exits, so the program is reparented and needs no reaping. Fails when the
/// program cannot be executed. Descriptors other than the standard streams
/// are not inherited.
pub fn spawnDetached(environ: *const std.process.Environ.Map, gpa: std.mem.Allocator, args: []const [:0]const u8, options: Options) SpawnError!void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const exec = try Exec.prepare(environ, arena.allocator(), args, options);
    var report: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&report, .{ .CLOEXEC = true })) != .SUCCESS) return error.SpawnFailed;
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) {
        _ = linux.close(report[0]);
        _ = linux.close(report[1]);
        return error.SpawnFailed;
    }
    if (forked == 0) {
        _ = linux.close(report[0]);
        const program = linux.fork();
        if (program != 0) linux.exit_group(if (linux.errno(program) == .SUCCESS) 0 else 1);
        exec.run(report[1]);
    }
    const pid: linux.pid_t = @intCast(forked);
    _ = linux.close(report[1]);
    defer _ = linux.close(report[0]);
    var status: i32 = 0;
    while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    if (status != 0) return error.SpawnFailed;
    try awaitExec(report[0]);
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
pub fn spawnSelfReady(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, args: []const []const u8, options: SelfReadyOptions) SelfReadyError!void {
    const argv = try a.alloc([]const u8, args.len + 1);
    defer a.free(argv);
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

    pub fn spawn(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, args: []const [:0]const u8, done: Done, context: ?*anyopaque) SpawnError!void {
        if (args.len == 0) return error.EmptyCommand;
        const argv = try gpa.alloc([]const u8, args.len);
        defer gpa.free(argv);
        for (args, argv) |arg, *slot| slot.* = arg;
        var child = std.process.spawn(io, .{
            .argv = argv,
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
    const a = arena.allocator();
    const words = try shellParse(a, "env 'a b' \"c \\\"d\\\" \\x\" e\\ f #comment\n g");
    const expected = [_][]const u8{ "env", "a b", "c \"d\" \\x", "e f", "g" };
    try std.testing.expectEqual(expected.len, words.len);
    for (expected, words) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expectError(error.InvalidCommand, shellParse(a, "'unterminated"));
    try std.testing.expectError(error.EmptyCommand, shellParse(a, "  # only a comment"));
    var quoted: std.ArrayList(u8) = .empty;
    try shellQuote(a, &quoted, "it's");
    try std.testing.expectEqualStrings("'it'\\''s'", quoted.items);
}

test "detached programs report exec failures" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const a = std.testing.allocator;
    try spawnDetached(environ, a, &.{ "true", "argument" }, .{});
    try std.testing.expectError(error.FileNotFound, spawnDetached(environ, a, &.{"/nonexistent/desktop-process-test"}, .{}));
    try std.testing.expectError(error.FileNotFound, spawnDetached(environ, a, &.{"desktop-process-test-missing-program"}, .{}));
    try std.testing.expectError(error.FileNotFound, spawnDetached(environ, a, &.{"true"}, .{ .directory = "/nonexistent/directory" }));
}

test "watched processes report status and work across threads" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const a = std.testing.allocator;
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
    try Process.spawn(a, std.testing.io, environ, loop, &.{ "sh", "-c", "exit 3" }, &Outcome.done, &failing);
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
    var worker_spawn: WorkerSpawn = .{ .gpa = a, .io = std.testing.io, .environ = environ, .loop = loop };
    var spawner = try std.testing.io.concurrent(WorkerSpawn.run, .{&worker_spawn});
    while (worker_spawn.count.load(.acquire) < 8) _ = loop.iteration(true);
    spawner.await(std.testing.io);

    try std.testing.expectError(error.FileNotFound, Process.spawn(a, std.testing.io, environ, loop, &.{"desktop-process-test-missing-program"}, &Outcome.done, &failing));
}
