//! Child processes in Zig: command-line parsing and quoting as GLib's shell
//! helpers, starting programs with exec failures reported to the caller, and
//! watching children on the main loop through a pidfd, as GSubprocess did.
const std = @import("std");
const fdio = @import("desktop-fd");
const Environment = @import("desktop-env").Environment;
const env = @import("desktop-env");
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
    /// Discard standard output.
    silence_stdout: bool = false,
    /// Collect standard error for the result.
    capture_stderr: bool = false,
    /// Descriptors handed to the child at the given numbers, which must be 3 or more.
    fds: []const Mapping = &.{},
    /// An environment variable set to the program's own process ID, as GIO
    /// sets GIO_LAUNCHED_DESKTOP_FILE_PID.
    pid_variable: ?[]const u8 = null,

    pub const Mapping = struct { source: linux.fd_t, target: linux.fd_t };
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

    fn prepare(environ: *Environment, a: std.mem.Allocator, args: []const [:0]const u8, options: Options) !Exec {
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
        var environment = try environ.createMap(a);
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
    fn run(self: *const Exec, report: linux.fd_t, stderr_pipe: linux.fd_t) noreturn {
        var empty: linux.sigset_t = linux.sigemptyset();
        _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);
        var failure: linux.E = .NOENT;
        if (self.options.silence_stdout) {
            const opened = linux.openat(linux.AT.FDCWD, "/dev/null", .{ .ACCMODE = .WRONLY }, 0);
            if (linux.errno(opened) == .SUCCESS) _ = linux.dup2(@intCast(opened), 1);
        }
        if (stderr_pipe >= 0) _ = linux.dup2(stderr_pipe, 2);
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
        // Only the requested descriptors survive exec, plus the report pipe until it succeeds.
        _ = linux.close_range(3, std.math.maxInt(linux.fd_t), .{ .CLOEXEC = true, .UNSHARE = false });
        for (self.options.fds) |mapping| {
            if (mapping.source == mapping.target) {
                _ = linux.fcntl(mapping.target, linux.F.SETFD, 0);
            } else _ = linux.dup2(mapping.source, mapping.target);
        }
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
/// and `options.fds` are not inherited.
pub fn spawnDetached(environ: *Environment, gpa: std.mem.Allocator, args: []const [:0]const u8, options: Options) SpawnError!void {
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
        exec.run(report[1], -1);
    }
    _ = linux.close(report[1]);
    defer _ = linux.close(report[0]);
    var status: i32 = 0;
    while (linux.errno(linux.wait4(@intCast(forked), &status, 0, null)) == .INTR) {}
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
pub fn spawnSelfReady(a: std.mem.Allocator, io: std.Io, environ: *Environment, args: []const []const u8, options: SelfReadyOptions) SelfReadyError!void {
    const argv = try a.alloc([]const u8, args.len + 1);
    defer a.free(argv);
    var environment = try environ.createMap(a);
    defer environment.deinit();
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
        .environ_map = &environment,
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
    /// Standard error, when captured; at most 64 KiB.
    stderr: []const u8 = "",
    /// The caller stopped watching before the process finished.
    cancelled: bool = false,

    pub fn successful(self: Result) bool {
        return !self.cancelled and self.code == 0;
    }

    /// A description of a failure, as g_subprocess_wait_check reports it.
    pub fn describe(self: Result, buffer: []u8) []const u8 {
        if (self.cancelled) return "Operation was cancelled";
        if (self.code) |code| return std.fmt.bufPrint(buffer, "Child process exited with code {d}", .{code}) catch "Child process failed";
        return std.fmt.bufPrint(buffer, "Child process killed by signal {d}", .{self.signal orelse 0}) catch "Child process failed";
    }
};

pub const Done = *const fn (?*anyopaque, *const Result) void;

/// A child watched on the event loop via `std.Io`. `done` runs exactly once,
/// after the process exits and its captured output closes, or soon after
/// `cancel`. Processes may be started from any thread, but the returned pointer
/// may only be used on the main loop's thread, and only until `done` runs.
pub const Process = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    child: std.process.Child,
    stderr_file: ?std.Io.File = null,
    output: std.ArrayList(u8) = .empty,
    term: ?std.process.Child.Term = null,
    delivered: bool = false,
    cancelled_flag: std.atomic.Value(bool) = .init(false),
    started: std.Io.Event = .unset,
    wait_future: ?std.Io.Future(void) = null,
    deliver_source: std.atomic.Value(u32) = .init(0),
    cancel_idle: c_uint = 0,
    reap_timer: u32 = 0,
    /// Kept apart from `child`, whose id a cancelled wait clears.
    pid: linux.pid_t = 0,
    done: Done,
    context: ?*anyopaque,

    pub fn spawn(gpa: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, args: []const [:0]const u8, options: Options, done: Done, context: ?*anyopaque) SpawnError!*Process {
        if (args.len == 0) return error.EmptyCommand;
        var child = if (options.fds.len == 0 and options.pid_variable == null and options.environment.len == 0) blk: {
            const argv = try gpa.alloc([]const u8, args.len);
            defer gpa.free(argv);
            for (args, argv) |arg, *slot| slot.* = arg;
            var environment = try environ.createMap(gpa);
            defer environment.deinit();
            break :blk std.process.spawn(io, .{
                .argv = argv,
                .environ_map = &environment,
                .cwd = if (options.directory) |dir| .{ .path = dir } else .inherit,
                .stdout = if (options.silence_stdout) .ignore else .inherit,
                .stderr = if (options.capture_stderr) .pipe else .inherit,
            }) catch |err| return switch (err) {
                error.FileNotFound, error.NotDir => error.FileNotFound,
                error.AccessDenied, error.PermissionDenied => error.AccessDenied,
                error.OutOfMemory => error.OutOfMemory,
                else => error.SpawnFailed,
            };
        } else try spawnWithLinuxOptions(gpa, io, environ, args, options);

        // Detach stderr from `child` so `child.wait` does not close it while `readStderr` drains it.
        const stderr_file = child.stderr;
        child.stderr = null;

        const self = gpa.create(Process) catch |err| {
            if (stderr_file) |f| f.close(io);
            _ = child.wait(io) catch {};
            return err;
        };
        self.* = .{ .allocator = gpa, .io = io, .loop = loop, .child = child, .stderr_file = stderr_file, .done = done, .context = context, .pid = child.id.? };
        self.wait_future = io.concurrent(waitWork, .{self}) catch |err| {
            if (self.stderr_file) |f| f.close(io);
            self.stderr_file = null;
            _ = self.child.wait(io) catch {};
            gpa.destroy(self);
            return switch (err) {
                error.ConcurrencyUnavailable => error.SpawnFailed,
            };
        };
        // Publish `wait_future` before `waitWork` can schedule `waitDone` and free `self`.
        self.started.set(io);
        return self;
    }

    fn spawnWithLinuxOptions(gpa: std.mem.Allocator, io: std.Io, environ: *Environment, args: []const [:0]const u8, options: Options) SpawnError!std.process.Child {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const exec = try Exec.prepare(environ, arena.allocator(), args, options);
        var stderr_pipe: [2]linux.fd_t = .{ -1, -1 };
        if (options.capture_stderr and linux.errno(linux.pipe2(&stderr_pipe, .{ .CLOEXEC = true })) != .SUCCESS) return error.SpawnFailed;
        errdefer for (stderr_pipe) |fd| if (fd >= 0) {
            _ = linux.close(fd);
        };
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
            exec.run(report[1], stderr_pipe[1]);
        }
        const pid: linux.pid_t = @intCast(forked);
        _ = linux.close(report[1]);
        if (stderr_pipe[1] >= 0) _ = linux.close(stderr_pipe[1]);
        stderr_pipe[1] = -1;
        const started = awaitExec(report[0]);
        _ = linux.close(report[0]);
        started catch |err| {
            var failed_child: std.process.Child = .{ .id = pid, .thread_handle = {}, .stdin = null, .stdout = null, .stderr = null, .request_resource_usage_statistics = false };
            _ = failed_child.wait(io) catch {};
            return err;
        };
        const stderr_file: ?std.Io.File = if (stderr_pipe[0] >= 0) fdio.blockingFile(stderr_pipe[0]) else null;
        stderr_pipe[0] = -1;
        return .{
            .id = pid,
            .thread_handle = {},
            .stdin = null,
            .stdout = null,
            .stderr = stderr_file,
            .request_resource_usage_statistics = false,
        };
    }

    fn readStderr(self: *Process) void {
        const file = self.stderr_file orelse return;
        var buffer: [4096]u8 = undefined;
        while (true) {
            var bufs = [_][]u8{&buffer};
            const got = file.readStreaming(self.io, &bufs) catch break;
            if (got == 0) break;
            if (self.cancelled_flag.load(.acquire)) continue;
            const room = (64 << 10) -| self.output.items.len;
            self.output.appendSlice(self.allocator, buffer[0..@min(got, room)]) catch {};
        }
    }

    fn waitWork(self: *Process) void {
        self.started.waitUncancelable(self.io);
        var stderr_future = if (self.stderr_file != null)
            self.io.concurrent(readStderr, .{self}) catch null
        else
            null;
        if (self.stderr_file != null and stderr_future == null) self.readStderr();
        const term = self.child.wait(self.io) catch |err| switch (err) {
            error.Canceled => {
                if (stderr_future) |*f| f.cancel(self.io);
                return;
            },
            else => std.process.Child.Term{ .unknown = 0 },
        };
        if (stderr_future) |*f| f.await(self.io);
        self.term = term;
        self.deliver_source.store(self.loop.timeout(0, self, waitDone), .release);
    }

    fn waitDone(self: *Process) bool {
        self.deliver_source.store(0, .release);
        if (self.wait_future) |*f| f.await(self.io);
        self.wait_future = null;
        if (self.stderr_file) |f| {
            f.close(self.io);
            self.stderr_file = null;
        }
        if (!self.delivered) {
            const term = self.term orelse std.process.Child.Term{ .unknown = 0 };
            const result: Result = switch (term) {
                .exited => |code| .{ .code = code, .stderr = self.output.items },
                .signal => |sig| .{ .code = null, .signal = @intCast(@backingInt(sig)), .stderr = self.output.items },
                .stopped => |sig| .{ .code = null, .signal = @intCast(@backingInt(sig)), .stderr = self.output.items },
                .unknown => |val| .{ .code = null, .signal = val, .stderr = self.output.items },
            };
            self.deliver(result);
        }
        self.destroy();
        return false;
    }

    /// Stops watching: `done` soon receives a cancelled result. The child
    /// keeps running independently and is still reaped once it exits.
    pub fn cancel(self: *Process) void {
        if (self.delivered or self.cancel_idle != 0) return;
        self.cancel_idle = self.loop.idle(self, cancelled);
    }

    fn cancelled(self: *Process) bool {
        self.cancel_idle = 0;
        self.cancelled_flag.store(true, .release);
        if (!self.delivered) self.deliver(.{ .code = null, .cancelled = true });
        // Stop the waiting thread: std.Io joins its threads at exit, and a
        // cancelled child, such as a locker, may outlive this process. A loop
        // timer reaps the child instead, so it does not stay a zombie meanwhile.
        if (self.wait_future) |*future| future.cancel(self.io);
        self.wait_future = null;
        // The child may have exited first, leaving `waitDone` scheduled.
        const pending = self.deliver_source.swap(0, .acq_rel);
        if (pending != 0) _ = self.loop.remove(pending);
        if (self.stderr_file) |file| {
            file.close(self.io);
            self.stderr_file = null;
        }
        if (self.term != null) {
            self.destroy();
            return false;
        }
        self.reap_timer = self.loop.timeout(reap_interval_ms, self, reap);
        return false;
    }

    const reap_interval_ms = 100;

    fn reap(self: *Process) bool {
        var status: i32 = 0;
        const reaped = linux.wait4(self.pid, &status, linux.W.NOHANG, null);
        switch (linux.errno(reaped)) {
            .SUCCESS => if (reaped == 0) return true,
            .INTR => return true,
            else => {},
        }
        self.reap_timer = 0;
        self.destroy();
        return false;
    }

    fn deliver(self: *Process, result: Result) void {
        self.delivered = true;
        self.done(self.context, &result);
    }

    fn destroy(self: *Process) void {
        if (self.cancel_idle != 0) _ = self.loop.remove(self.cancel_idle);
        self.cancel_idle = 0;
        if (self.reap_timer != 0) _ = self.loop.remove(self.reap_timer);
        self.reap_timer = 0;
        self.output.deinit(self.allocator);
        self.allocator.destroy(self);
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
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    const a = std.testing.allocator;
    try spawnDetached(environ, a, &.{ "true", "argument" }, .{});
    try std.testing.expectError(error.FileNotFound, spawnDetached(environ, a, &.{"/nonexistent/desktop-process-test"}, .{}));
    try std.testing.expectError(error.FileNotFound, spawnDetached(environ, a, &.{"desktop-process-test-missing-program"}, .{}));
    try std.testing.expectError(error.FileNotFound, spawnDetached(environ, a, &.{"true"}, .{ .directory = "/nonexistent/directory" }));
}

test "watched processes report status, standard error, descriptors and cancellation" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const a = std.testing.allocator;
    const Outcome = struct {
        result: ?Result = null,
        stderr: [256]u8 = undefined,
        fn done(data: ?*anyopaque, result: *const Result) void {
            const self: *@This() = @ptrCast(@alignCast(data));
            var copy = result.*;
            const len = @min(result.stderr.len, self.stderr.len);
            @memcpy(self.stderr[0..len], result.stderr[0..len]);
            copy.stderr = self.stderr[0..len];
            self.result = copy;
        }
        fn wait(self: *@This(), event_loop: *mainloop.MainLoop) Result {
            while (self.result == null) _ = event_loop.iteration(true);
            return self.result.?;
        }
    };
    var failing: Outcome = .{};
    _ = try Process.spawn(a, std.testing.io, environ, loop, &.{ "sh", "-c", "echo broken >&2; exit 3" }, .{ .capture_stderr = true, .silence_stdout = true }, &Outcome.done, &failing);
    const failed = failing.wait(loop);
    try std.testing.expectEqual(@as(?u8, 3), failed.code);
    try std.testing.expectEqualStrings("broken\n", failed.stderr);
    try std.testing.expect(!failed.successful());

    var report: [2]linux.fd_t = undefined;
    try std.testing.expect(linux.errno(linux.pipe2(&report, .{ .CLOEXEC = true })) == .SUCCESS);
    var passing: Outcome = .{};
    _ = try Process.spawn(a, std.testing.io, environ, loop, &.{ "sh", "-c", "printf ready >&3" }, .{ .fds = &.{.{ .source = report[1], .target = 3 }} }, &Outcome.done, &passing);
    _ = linux.close(report[1]);
    try std.testing.expect(passing.wait(loop).successful());
    var buffer: [16]u8 = undefined;
    const got = linux.read(report[0], &buffer, buffer.len);
    _ = linux.close(report[0]);
    try std.testing.expectEqualStrings("ready", buffer[0..got]);

    var stopped: Outcome = .{};
    const sleeper = try Process.spawn(a, std.testing.io, environ, loop, &.{ "sleep", "0.2" }, .{}, &Outcome.done, &stopped);
    const sleeper_pid = sleeper.child.id.?;
    sleeper.cancel();
    try std.testing.expect(stopped.wait(loop).cancelled);
    // The cancelled child is still reaped once it exits (must not remain a zombie).
    // kill(pid, 0) returns ESRCH only after `waitWork` reaps the child, without reaping it here.
    const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 2 * std.time.us_per_s;
    var reaped = false;
    while (std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) {
        _ = loop.iteration(false);
        if (linux.errno(linux.kill(sleeper_pid, @fromBackingInt(@intCast(0)))) == .SRCH) {
            reaped = true;
            break;
        }
        std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(reaped);
    // Drain the pending `waitDone` cleanup callback so `std.testing.allocator` sees no leak.
    for (0..5) |_| {
        _ = loop.iteration(false);
        std.testing.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }

    // Spawning fast children from a worker thread while the main loop pumps must not race on wait_future.
    const WorkerSpawn = struct {
        gpa: std.mem.Allocator,
        io: std.Io,
        environ: *Environment,
        loop: *mainloop.MainLoop,
        count: std.atomic.Value(u32) = .init(0),
        fn done(data: ?*anyopaque, _: *const Result) void {
            const self: *@This() = @ptrCast(@alignCast(data));
            _ = self.count.fetchAdd(1, .acq_rel);
        }
        fn run(self: *@This()) void {
            for (0..8) |_| {
                _ = Process.spawn(self.gpa, self.io, self.environ, self.loop, &.{"true"}, .{}, &done, self) catch unreachable;
            }
        }
    };
    var worker_spawn: WorkerSpawn = .{ .gpa = a, .io = std.testing.io, .environ = environ, .loop = loop };
    var spawner = try std.testing.io.concurrent(WorkerSpawn.run, .{&worker_spawn});
    while (worker_spawn.count.load(.acquire) < 8) _ = loop.iteration(true);
    spawner.await(std.testing.io);

    try std.testing.expectError(error.FileNotFound, Process.spawn(a, std.testing.io, environ, loop, &.{"desktop-process-test-missing-program"}, .{}, &Outcome.done, &stopped));
}
