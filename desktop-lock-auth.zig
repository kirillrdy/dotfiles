//! Password verification via the setuid unix_chkpwd helper, without libpam.
//! Runs off the Wayland thread; the password goes to the helper's stdin and
//! never appears in arguments or environment variables.
const std = @import("std");
const linux = std.os.linux;

const default_helper = "/run/wrappers/bin/unix_chkpwd";

pub fn authenticate(allocator: std.mem.Allocator, io: std.Io, user: []const u8, password: []const u8) bool {
    const ok = authenticateWith(allocator, io, default_helper, user, password);
    if (!ok) std.log.warn("auth: authentication failure for {s}", .{user});
    return ok;
}

fn authenticateWith(allocator: std.mem.Allocator, io: std.Io, helper: []const u8, user: []const u8, password: []const u8) bool {
    if (password.len == 0 or password.len > 4096) return false;
    if (!runHelper(allocator, io, helper, user, "nonull", password)) return false;
    return runHelper(allocator, io, helper, user, "chkexpiry", null);
}

/// Runs the helper with an empty environment; `password`, when given, is
/// written NUL-terminated to its stdin, which is then closed. Stdin is a
/// socket rather than a pipe so a helper that exits early cannot kill us
/// with SIGPIPE.
fn runHelper(allocator: std.mem.Allocator, io: std.Io, helper: []const u8, user: []const u8, mode: []const u8, password: ?[]const u8) bool {
    var fds: [2]i32 = .{ -1, -1 };
    if (password != null and linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds) != 0) return false;
    const input: ?std.Io.net.Stream = if (password != null) .{ .socket = .{ .handle = fds[1], .address = undefined } } else null;
    var environ: std.process.Environ.Map = .init(allocator);
    defer environ.deinit();
    const spawned = spawned: {
        const stdin_file: ?std.Io.File = if (password != null) .{ .handle = fds[0], .flags = .{ .nonblocking = false } } else null;
        defer if (stdin_file) |file| file.close(io);
        break :spawned std.process.spawn(io, .{
            .argv = &.{ helper, user, mode },
            .environ_map = &environ,
            .stdin = if (stdin_file) |file| .{ .file = file } else .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    };
    if (input) |stream| {
        if (spawned) |_| {
            var writer = stream.writer(io, &.{});
            writer.interface.writeAll(password.?) catch {};
            writer.interface.writeAll(&.{0}) catch {};
        } else |_| {}
        stream.close(io);
    }
    var child = spawned catch return false;
    const term = child.wait(io) catch return false;
    return term == .exited and term.exited == 0;
}

test "unix_chkpwd authentication checks password on stdin and account expiry" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\#!/bin/sh
        \\if [ "$2" = "nonull" ]; then
        \\  IFS= read -r -d '' pass
        \\  while IFS= read -r -d '' _; do :; done
        \\  [ "$1" = "fixture-user" ] && [ "$pass" = "fixture-password" ]
        \\  exit $?
        \\fi
        \\if [ "$2" = "chkexpiry" ]; then
        \\  [ "$1" = "fixture-user" ]
        \\  exit $?
        \\fi
        \\exit 1
        \\
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "chkpwd", .data = script, .flags = .{ .permissions = .fromMode(0o755) } });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const helper = path_buf[0..try tmp.dir.realPathFile(io, "chkpwd", &path_buf)];
    const allocator = std.testing.allocator;

    try std.testing.expect(authenticateWith(allocator, io, helper, "fixture-user", "fixture-password"));
    try std.testing.expect(!authenticateWith(allocator, io, helper, "fixture-user", "wrong-password"));
    try std.testing.expect(!authenticateWith(allocator, io, helper, "other-user", "fixture-password"));
    try std.testing.expect(!authenticateWith(allocator, io, helper, "fixture-user", ""));
}
