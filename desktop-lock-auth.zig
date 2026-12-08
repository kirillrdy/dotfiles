//! Password verification via the setuid unix_chkpwd helper, without libpam.
//! Runs off the Wayland thread; credentials are sent over a private socketpair
//! and never appear in arguments or environment variables.
const std = @import("std");
const linux = std.os.linux;

pub const default_helper: [*:0]const u8 = "/run/wrappers/bin/unix_chkpwd";

/// Verifies `user`'s password and account validity using `/run/wrappers/bin/unix_chkpwd`.
pub fn authenticate(user: [*:0]const u8, password: [*:0]const u8) bool {
    const ok = authenticateWith(default_helper, user, password);
    if (!ok) std.log.warn("auth: authentication failure for {s}", .{std.mem.span(user)});
    return ok;
}

/// Runs `helper <user> nonull` (with NUL-terminated `password` on stdin) and `helper <user> chkexpiry`.
pub fn authenticateWith(helper: [*:0]const u8, user: [*:0]const u8, password: [*:0]const u8) bool {
    const pass = std.mem.span(password);
    if (pass.len == 0 or pass.len > 4096) return false;
    // unix_chkpwd's read_passwords expects a NUL-terminated password on stdin.
    if (!runHelper(helper, user, "nonull", pass.ptr[0 .. pass.len + 1])) return false;
    return runHelper(helper, user, "chkexpiry", null);
}

fn runHelper(helper: [*:0]const u8, user: [*:0]const u8, mode: [*:0]const u8, input: ?[]const u8) bool {
    var fds: [2]c_int = .{ -1, -1 };
    if (input != null) {
        if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds) != 0) return false;
    }
    const forked = linux.fork();
    if (linux.errno(forked) != .SUCCESS) {
        if (fds[0] >= 0) _ = linux.close(fds[0]);
        if (fds[1] >= 0) _ = linux.close(fds[1]);
        return false;
    }
    const child: linux.pid_t = @intCast(forked);
    if (child == 0) {
        if (fds[1] >= 0) _ = linux.close(fds[1]);
        const opened = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(opened) != .SUCCESS) linux.exit_group(127);
        const nullfd: linux.fd_t = @intCast(opened);
        if (fds[0] >= 0) {
            if (linux.errno(linux.dup2(fds[0], 0)) != .SUCCESS or linux.errno(linux.fcntl(0, linux.F.SETFD, 0)) != .SUCCESS) linux.exit_group(127);
            if (fds[0] != 0) _ = linux.close(fds[0]);
        } else {
            if (linux.errno(linux.dup2(nullfd, 0)) != .SUCCESS) linux.exit_group(127);
        }
        if (linux.errno(linux.dup2(nullfd, 1)) != .SUCCESS or linux.errno(linux.dup2(nullfd, 2)) != .SUCCESS) linux.exit_group(127);
        if (nullfd > 2) _ = linux.close(nullfd);
        _ = linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = false });
        const argv = [_:null]?[*:0]const u8{ helper, user, mode };
        const envp = [_:null]?[*:0]const u8{};
        _ = linux.execve(helper, &argv, &envp);
        linux.exit_group(127);
    }
    if (fds[0] >= 0) _ = linux.close(fds[0]);
    if (input) |bytes| {
        var offset: usize = 0;
        while (offset < bytes.len) {
            const n = linux.sendto(fds[1], bytes[offset..].ptr, bytes.len - offset, linux.MSG.NOSIGNAL, null, 0);
            const err = linux.errno(n);
            if (err == .INTR) continue;
            if (err != .SUCCESS or n == 0) break;
            offset += @intCast(n);
        }
        _ = linux.close(fds[1]);
    }
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(child, &status, 0);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return false;
        break;
    }
    const raw: u32 = @bitCast(status);
    return linux.W.IFEXITED(raw) and linux.W.EXITSTATUS(raw) == 0;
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
    const len = try tmp.dir.realPathFile(io, "chkpwd", &path_buf);
    path_buf[len] = 0;
    const helper: [*:0]const u8 = @ptrCast(path_buf[0..len :0]);

    try std.testing.expect(authenticateWith(helper, "fixture-user", "fixture-password"));
    try std.testing.expect(!authenticateWith(helper, "fixture-user", "wrong-password"));
    try std.testing.expect(!authenticateWith(helper, "other-user", "fixture-password"));
    try std.testing.expect(!authenticateWith(helper, "fixture-user", ""));
}
