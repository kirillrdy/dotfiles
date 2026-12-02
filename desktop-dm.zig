//! Native Zig display manager daemon (`desktop-zig dm`).
//! Owns the login VT, runs the unprivileged GDM-styled greeter inside a logind
//! greeter session, authenticates users via PAM (unlocking desktop-secrets),
//! and runs the user's `desktop-zig.service` under `systemd --user`.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const linux = std.os.linux;
const pam = @import("desktop-pam.zig");
const users = @import("desktop-users.zig");
const dbus = @import("dbus");
const greeter = @import("desktop-greeter.zig");
const pam_auth = @import("desktop-lock-auth.zig");

const PamHandle = ?*pam.pam_handle_t;

/// An environment for execve built without allocating, so a forked child
/// can assemble one before it execs. Entries that do not fit are dropped.
const ChildEnv = struct {
    storage: [16384]u8 = undefined,
    used: usize = 0,
    entries: [128:null]?[*:0]const u8 = @splat(null),
    count: usize = 0,

    /// Sets `name` to `value`, keeping an existing entry when `replace` is false.
    fn set(self: *ChildEnv, name: []const u8, value: []const u8, replace: bool) void {
        const slot = for (self.entries[0..self.count], 0..) |entry, i| {
            const text = std.mem.span(entry.?);
            if (text.len > name.len and text[name.len] == '=' and std.mem.eql(u8, text[0..name.len], name)) break i;
        } else self.count;
        if (slot < self.count and !replace) return;
        if (slot == self.entries.len or self.storage.len - self.used < name.len + value.len + 2) return;
        const bytes = self.storage[self.used..][0 .. name.len + value.len + 2];
        @memcpy(bytes[0..name.len], name);
        bytes[name.len] = '=';
        @memcpy(bytes[name.len + 1 ..][0..value.len], value);
        bytes[bytes.len - 1] = 0;
        const text = bytes[0 .. bytes.len - 1 :0];
        self.used += bytes.len;
        self.entries[slot] = text.ptr;
        if (slot == self.count) self.count += 1;
    }

    /// Adds a `NAME=value` entry, ignoring text without a name.
    fn put(self: *ChildEnv, entry: []const u8, replace: bool) void {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return;
        if (eq > 0) self.set(entry[0..eq], entry[eq + 1 ..], replace);
    }
};

test "child environments replace, keep and terminate entries" {
    var env: ChildEnv = .{};
    env.put("PATH=/pam/bin", true);
    env.set("HOME", "/home/user", true);
    env.set("HOME", "/root", true);
    env.set("PATH", "/default/bin", false);
    env.set("PATHS", "x", false);
    env.put("=ignored", true);
    try std.testing.expectEqual(@as(usize, 3), env.count);
    try std.testing.expectEqualStrings("PATH=/pam/bin", std.mem.span(env.entries[0].?));
    try std.testing.expectEqualStrings("HOME=/root", std.mem.span(env.entries[1].?));
    try std.testing.expectEqualStrings("PATHS=x", std.mem.span(env.entries[2].?));
    try std.testing.expectEqual(@as(?[*:0]const u8, null), env.entries[3]);
}

const TIOCSCTTY: u32 = 0x540e;
const VT_ACTIVATE: u32 = 0x5606;
const VT_WAITACTIVE: u32 = 0x5607;

var dm_running: std.atomic.Value(bool) = .init(true);
var active_child: std.atomic.Value(linux.pid_t) = .init(0);

fn handleSignal(_: linux.SIG) callconv(.c) void {
    dm_running.store(false, .release);
    const pid = active_child.load(.acquire);
    if (pid > 0) _ = linux.kill(pid, .TERM);
}

fn nullConverse(count: c_int, _: [*c][*c]const pam.pam_message, responses: [*c][*c]pam.pam_response, _: ?*anyopaque) callconv(.c) c_int {
    if (count <= 0 or count > 32 or responses == null) return pam.PAM_CONV_ERR;
    const result = pam.calloc(@intCast(count), @sizeOf(pam.pam_response)) orelse return pam.PAM_BUF_ERR;
    responses.* = @ptrCast(@alignCast(result));
    return pam.PAM_SUCCESS;
}

fn activateVt(io: std.Io, vt: c_int) void {
    const tty = std.Io.Dir.cwd().openFile(io, "/dev/tty0", .{ .mode = .read_write }) catch return;
    defer tty.close(io);
    _ = linux.ioctl(tty.handle, VT_ACTIVATE, @intCast(vt));
    _ = linux.ioctl(tty.handle, VT_WAITACTIVE, @intCast(vt));
}

fn attachControllingTty(tty_path: [*:0]const u8) void {
    _ = linux.setsid();
    const opened = linux.open(tty_path, .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(opened) == .SUCCESS) {
        const fd: linux.fd_t = @intCast(opened);
        _ = linux.ioctl(fd, TIOCSCTTY, 0);
        _ = linux.dup2(fd, 0);
        if (fd > 2) _ = linux.close(fd);
    }
}

fn closePamSession(handle: PamHandle) void {
    if (handle == null) return;
    _ = pam.pam_close_session(handle, 0);
    _ = pam.pam_setcred(handle, pam.PAM_DELETE_CRED);
    _ = pam.pam_end(handle, pam.PAM_SUCCESS);
}

fn openPamSession(handle: PamHandle, tty_path: [*:0]const u8, class: []const u8, vt_str: []const u8) bool {
    _ = pam.pam_set_item(handle, pam.PAM_TTY, tty_path);
    var buf: [128:0]u8 = undefined;
    const entries = [_]struct { key: []const u8, val: []const u8 }{
        .{ .key = "XDG_SESSION_TYPE", .val = "wayland" },
        .{ .key = "XDG_SESSION_CLASS", .val = class },
        .{ .key = "XDG_SEAT", .val = "seat0" },
        .{ .key = "XDG_VTNR", .val = vt_str },
        .{ .key = "XDG_SESSION_DESKTOP", .val = "desktop" },
        .{ .key = "XDG_CURRENT_DESKTOP", .val = "desktop:wlroots" },
    };
    for (entries) |e| {
        const kv = std.fmt.bufPrintSentinel(&buf, "{s}={s}", .{ e.key, e.val }, 0) catch continue;
        _ = pam.pam_putenv(handle, kv.ptr);
    }
    if (pam.pam_setcred(handle, pam.PAM_ESTABLISH_CRED) != pam.PAM_SUCCESS) return false;
    if (pam.pam_open_session(handle, 0) != pam.PAM_SUCCESS) {
        _ = pam.pam_setcred(handle, pam.PAM_DELETE_CRED);
        return false;
    }
    return true;
}

fn performPower(a: std.mem.Allocator, io: std.Io, environ: *Environment, action_byte: u8) bool {
    const member: []const u8 = switch (action_byte) {
        0 => "Suspend",
        1 => "Reboot",
        2 => "PowerOff",
        else => return false,
    };
    const conn = dbus.Connection.open(a, io, environ, .system) catch return false;
    defer conn.close();
    const reply = conn.callBlocking(.{
        .destination = "org.freedesktop.login1",
        .path = "/org/freedesktop/login1",
        .interface = "org.freedesktop.login1.Manager",
        .member = member,
    }, .{true}, 10000) catch return false;
    reply.deinit();
    return true;
}

const AuthResult = struct {
    handle: PamHandle,
    username: [256:0]u8 = @splat(0),
    username_len: usize = 0,
};

fn waitPid(pid: linux.pid_t) void {
    var status: c_int = 0;
    while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
}

fn waitChild(pid: linux.pid_t) void {
    active_child.store(pid, .release);
    defer active_child.store(0, .release);
    waitPid(pid);
}

fn copyZ(comptime N: usize, value: ?[*:0]const u8) [N:0]u8 {
    var out: [N:0]u8 = @splat(0);
    if (value) |v| {
        const s = std.mem.span(v);
        const n = @min(s.len, out.len);
        @memcpy(out[0..n], s[0..n]);
    }
    return out;
}

fn runGreeterRound(a: std.mem.Allocator, io: std.Io, environ: *Environment, tty_path: [*:0]const u8, vt_str: []const u8) ?AuthResult {
    const greeter_pw = users.byName(io, "greeter") orelse {
        std.log.err("dm: user 'greeter' does not exist", .{});
        return null;
    };
    const greeter_uid = greeter_pw.uid;
    const greeter_gid = greeter_pw.gid;
    const greeter_home: [*:0]const u8 = if (greeter_pw.home().len > 0) greeter_pw.home().ptr else "/var/lib/greeter";

    var fds: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds) != 0) return null;

    // Fork a dedicated session leader so pam_systemd never moves the DM daemon
    // itself into the greeter's logind session scope.
    const session_pid = pam.fork();
    if (session_pid < 0) {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return null;
    }
    if (session_pid == 0) {
        _ = linux.close(fds[0]);
        attachControllingTty(tty_path);

        var conv: pam.pam_conv = .{ .conv = &nullConverse, .appdata_ptr = null };
        var greeter_pam: PamHandle = null;
        if (pam.pam_start("desktop-greeter", "greeter", &conv, &greeter_pam) != pam.PAM_SUCCESS) {
            std.log.err("dm: pam_start(desktop-greeter) failed", .{});
            linux.exit_group(1);
        }
        if (!openPamSession(greeter_pam, tty_path, "greeter", vt_str)) {
            std.log.err("dm: pam_open_session(desktop-greeter) failed", .{});
            _ = pam.pam_end(greeter_pam, pam.PAM_SYSTEM_ERR);
            linux.exit_group(1);
        }

        const child_pid = pam.fork();
        if (child_pid < 0) {
            closePamSession(greeter_pam);
            linux.exit_group(1);
        }
        if (child_pid == 0) {
            const target_fd: c_int = 3;
            if (fds[1] != target_fd) {
                if (linux.errno(linux.dup2(fds[1], target_fd)) != .SUCCESS) linux.exit_group(1);
                _ = linux.close(fds[1]);
            }
            _ = linux.fcntl(target_fd, linux.F.SETFD, 0);
            _ = linux.close_range(4, -1, .{ .UNSHARE = false, .CLOEXEC = false });

            const runtime_dir_val = pam.pam_getenv(greeter_pam, "XDG_RUNTIME_DIR");
            const session_id_val = pam.pam_getenv(greeter_pam, "XDG_SESSION_ID");
            var runtime_buf: [64:0]u8 = undefined;
            const runtime_fallback = std.fmt.bufPrintSentinel(&runtime_buf, "/run/user/{d}", .{greeter_uid}, 0) catch "/tmp";

            const saved_home = copyZ(256, greeter_home);

            var env: ChildEnv = .{};
            env.set("HOME", std.mem.span(greeter_home), true);
            env.set("USER", "greeter", true);
            env.set("LOGNAME", "greeter", true);
            env.set("XDG_RUNTIME_DIR", std.mem.span(runtime_dir_val orelse runtime_fallback.ptr), true);
            if (session_id_val) |id| if (id[0] != 0) env.set("XDG_SESSION_ID", std.mem.span(id), true);
            env.set("XDG_SEAT", "seat0", true);
            env.set("XDG_VTNR", vt_str, true);
            env.set("XDG_SESSION_TYPE", "wayland", true);
            env.set("XCURSOR_THEME", "Adwaita", true);
            env.set("XCURSOR_SIZE", "24", true);

            users.setIdentity(io, "greeter", greeter_uid, greeter_gid) catch linux.exit_group(1);
            _ = linux.chdir(&saved_home);

            const argv = [_:null]?[*:0]const u8{ "/proc/self/exe", "greeter", "3" };
            _ = linux.execve("/proc/self/exe", &argv, &env.entries);
            linux.exit_group(127);
        }

        _ = linux.close(fds[1]);
        // Session leaders inherit handleSignal; forward the DM's SIGTERM to the greeter.
        waitChild(child_pid);
        closePamSession(greeter_pam);
        linux.exit_group(0);
    }

    _ = linux.close(fds[1]);
    var auth_result: ?AuthResult = null;
    while (dm_running.load(.acquire)) {
        var op_byte: [1]u8 = undefined;
        if (!greeter.readAll(io, fds[0], &op_byte)) break;
        if (op_byte[0] == @backingInt(greeter.Op.power)) {
            var action_byte: [1]u8 = undefined;
            if (!greeter.readAll(io, fds[0], &action_byte)) break;
            const ok = performPower(a, io, environ, action_byte[0]);
            const reply = [1]u8{if (ok) @backingInt(greeter.Reply.ok) else @backingInt(greeter.Reply.failed)};
            _ = greeter.writeAll(io, fds[0], &reply);
        } else if (op_byte[0] == @backingInt(greeter.Op.auth)) {
            var lengths: [4]u8 = undefined;
            if (!greeter.readAll(io, fds[0], &lengths)) break;
            const user_len = std.mem.readInt(u16, lengths[0..2], .little);
            const pass_len = std.mem.readInt(u16, lengths[2..4], .little);
            if (user_len == 0 or user_len > 256 or pass_len == 0 or pass_len > 1024) {
                const reply = [1]u8{@backingInt(greeter.Reply.failed)};
                _ = greeter.writeAll(io, fds[0], &reply);
                break;
            }
            var user_buf: [256:0]u8 = @splat(0);
            var pass_buf: [1024:0]u8 = @splat(0);
            defer std.crypto.secureZero(u8, &pass_buf);
            if (!greeter.readAll(io, fds[0], user_buf[0..user_len]) or !greeter.readAll(io, fds[0], pass_buf[0..pass_len])) break;
            user_buf[user_len] = 0;
            pass_buf[pass_len] = 0;

            var attempt: pam_auth.Attempt = .{ .user = &user_buf, .password = &pass_buf };
            var user_conv: pam.pam_conv = .{ .conv = &pam_auth.converse, .appdata_ptr = &attempt };
            var user_pam: PamHandle = null;
            var status = pam.pam_start("desktop-login", &user_buf, &user_conv, &user_pam);
            if (status == pam.PAM_SUCCESS) {
                status = pam.pam_authenticate(user_pam, pam.PAM_DISALLOW_NULL_AUTHTOK);
            }
            std.crypto.secureZero(u8, &pass_buf);
            if (status == pam.PAM_SUCCESS) {
                status = pam.pam_acct_mgmt(user_pam, 0);
            }
            if (status == pam.PAM_SUCCESS) {
                const reply = [1]u8{@backingInt(greeter.Reply.ok)};
                _ = greeter.writeAll(io, fds[0], &reply);
                var res: AuthResult = .{ .handle = user_pam, .username_len = user_len };
                @memcpy(res.username[0..user_len], user_buf[0..user_len]);
                auth_result = res;
                break;
            } else {
                if (user_pam != null) _ = pam.pam_end(user_pam, status);
                const reply = [1]u8{@backingInt(greeter.Reply.failed)};
                if (!greeter.writeAll(io, fds[0], &reply)) break;
            }
        } else break;
    }
    _ = linux.close(fds[0]);
    // Wait for the greeter session leader (and compositor) to exit and close its logind session.
    waitChild(session_pid);
    return auth_result;
}

fn runUserSession(io: std.Io, auth: AuthResult, tty_path: [*:0]const u8, vt_str: []const u8) void {
    const username: [*:0]const u8 = &auth.username;
    const pw = users.byName(io, std.mem.span(username)) orelse {
        _ = pam.pam_end(auth.handle, pam.PAM_USER_UNKNOWN);
        return;
    };
    const uid = pw.uid;
    const gid = pw.gid;
    const home: [*:0]const u8 = if (pw.home().len > 0) pw.home().ptr else "/";
    const shell: [*:0]const u8 = if (pw.shell().len > 0) pw.shell().ptr else "/bin/sh";

    // Fork a dedicated user session leader so pam_systemd puts it (not the DM
    // daemon) in the user's session-N.scope and starts user@<uid>.service.
    const session_pid = pam.fork();
    if (session_pid < 0) {
        _ = pam.pam_end(auth.handle, pam.PAM_SYSTEM_ERR);
        return;
    }
    if (session_pid == 0) {
        attachControllingTty(tty_path);
        if (!openPamSession(auth.handle, tty_path, "user", vt_str)) {
            std.log.err("dm: pam_open_session(desktop-login) failed for {s}", .{auth.username[0..auth.username_len]});
            _ = pam.pam_end(auth.handle, pam.PAM_SESSION_ERR);
            linux.exit_group(1);
        }

        const child_pid = pam.fork();
        if (child_pid < 0) {
            closePamSession(auth.handle);
            linux.exit_group(1);
        }
        if (child_pid == 0) {
            _ = linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = false });

            const saved_home = copyZ(256, home);

            var env: ChildEnv = .{};
            if (pam.pam_getenvlist(auth.handle)) |list| {
                var i: usize = 0;
                while (list[i] != null) : (i += 1) {
                    env.put(std.mem.span(list[i]), true);
                    pam.free(list[i]);
                }
                pam.free(@ptrCast(list));
            }

            env.set("HOME", std.mem.span(home), true);
            env.set("USER", std.mem.span(username), true);
            env.set("LOGNAME", std.mem.span(username), true);
            env.set("SHELL", std.mem.span(shell), true);
            var runtime_buf: [64]u8 = undefined;
            env.set("XDG_RUNTIME_DIR", std.fmt.bufPrint(&runtime_buf, "/run/user/{d}", .{uid}) catch "/tmp", false);
            var bus_buf: [96]u8 = undefined;
            if (std.fmt.bufPrint(&bus_buf, "unix:path=/run/user/{d}/bus", .{uid})) |bus_addr| env.set("DBUS_SESSION_BUS_ADDRESS", bus_addr, false) else |_| {}
            env.set("PATH", "/run/wrappers/bin:/run/current-system/sw/bin", false);

            users.setIdentity(io, std.mem.span(username), uid, gid) catch linux.exit_group(1);
            _ = linux.chdir(&saved_home);

            // Source login profile so NixOS environment.variables & sessionVariables
            // are imported into systemd --user before starting desktop-zig.service.
            const script =
                \\set -e
                \\[ -r /etc/profile ] && . /etc/profile
                \\for v in XDG_SESSION_ID XDG_SEAT XDG_VTNR XDG_SESSION_TYPE XDG_SESSION_DESKTOP XDG_CURRENT_DESKTOP GI_TYPELIB_PATH GDK_PIXBUF_MODULE_FILE EDITOR NEOVIDE_FORK; do
                \\  eval "val=\${$v:-}"
                \\  if [ -n "$val" ]; then systemctl --user import-environment "$v"; fi
                \\done
                \\trap 'systemctl --user stop desktop-zig.service 2>/dev/null || true' TERM INT HUP
                \\# Traps run only between commands, and `wait` is the one a signal interrupts:
                \\# a foreground `start --wait` would hold off the trap until the session ends.
                \\systemctl --user start --wait desktop-zig.service &
                \\starter=$!
                \\while kill -0 "$starter" 2>/dev/null; do wait "$starter" || true; done
            ;
            const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", script };
            _ = linux.execve("/bin/sh", &argv, &env.entries);
            linux.exit_group(127);
        }

        // Forward the DM's SIGTERM so the shell's trap stops desktop-zig.service.
        waitChild(child_pid);
        closePamSession(auth.handle);
        linux.exit_group(0);
    }

    // The child owns and closes the PAM session; end only the parent's copy of the handle.
    _ = pam.pam_end(auth.handle, pam.PAM_SUCCESS);
    waitChild(session_pid);
}

pub fn run(a: std.mem.Allocator, io: std.Io, environ: *Environment) !void {
    _ = linux.sigaction(.PIPE, &.{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 }, null);
    const action: linux.Sigaction = .{ .handler = .{ .handler = &handleSignal }, .mask = linux.sigemptyset(), .flags = linux.SA.RESTART };
    for ([_]linux.SIG{ .TERM, .INT, .HUP }) |sig| _ = linux.sigaction(sig, &action, null);

    // desktop.nix runs the display manager on tty1.
    const vt_str = "1";
    const vt_num: c_int = 1;
    const tty_path: [:0]const u8 = "/dev/tty1";

    while (dm_running.load(.acquire)) {
        activateVt(io, vt_num);
        if (runGreeterRound(a, io, environ, tty_path.ptr, vt_str)) |auth| {
            runUserSession(io, auth, tty_path.ptr, vt_str);
        } else if (dm_running.load(.acquire)) {
            io.sleep(.fromMilliseconds(500), .awake) catch {};
        }
    }
}
