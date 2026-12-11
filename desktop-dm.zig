//! Native Zig display manager daemon (`desktop-zig dm`).
//! Owns the login VT, runs the unprivileged GDM-styled greeter inside a logind
//! greeter session, authenticates users via unix_chkpwd, opens logind sessions
//! directly over D-Bus, unlocks desktop-secrets, and runs `desktop-zig.service`
//! under `systemd --user`.
const std = @import("std");
const linux = std.os.linux;
const users = @import("desktop-users.zig");
const dbus = @import("dbus");
const greeter = @import("desktop-greeter.zig");
const auth_check = @import("desktop-lock-auth.zig");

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
    env.put("PATH=/usr/bin", true);
    env.set("HOME", "/home/user", true);
    env.set("HOME", "/root", true);
    env.set("PATH", "/default/bin", false);
    env.set("PATHS", "x", false);
    env.put("=ignored", true);
    try std.testing.expectEqual(@as(usize, 3), env.count);
    try std.testing.expectEqualStrings("PATH=/usr/bin", std.mem.span(env.entries[0].?));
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

fn forkProcess() ?linux.pid_t {
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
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

/// A systemd-logind session opened directly over the system D-Bus, replacing pam_systemd.
const LogindSession = struct {
    conn: *dbus.Connection,
    id: [128:0]u8 = @splat(0),
    id_len: usize = 0,
    runtime_dir: [128:0]u8 = @splat(0),
    runtime_len: usize = 0,
    fifo_fd: linux.fd_t = -1,

    fn open(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, uid: u32, service: []const u8, class: []const u8, vtnr: u32, tty: []const u8) ?LogindSession {
        const conn = dbus.Connection.open(a, io, environ, .system) catch return null;
        errdefer conn.close();
        const Prop = struct { []const u8, dbus.Value };
        const empty_props: []const Prop = &.{};
        const reply = conn.callBlocking(.{
            .destination = "org.freedesktop.login1",
            .path = "/org/freedesktop/login1",
            .interface = "org.freedesktop.login1.Manager",
            .member = "CreateSession",
        }, .{
            uid,
            @as(u32, 0),
            service,
            @as([]const u8, "wayland"),
            class,
            @as([]const u8, "desktop"),
            @as([]const u8, "seat0"),
            vtnr,
            tty,
            @as([]const u8, ""),
            false,
            @as([]const u8, ""),
            @as([]const u8, ""),
            empty_props,
        }, 30000) catch return null;
        defer reply.deinit();

        const Reply = struct {
            []const u8,
            dbus.ObjectPath,
            []const u8,
            dbus.Fd,
            u32,
            []const u8,
            u32,
            bool,
        };
        const parsed = reply.value.read(Reply) catch return null;
        var session: LogindSession = .{ .conn = conn };
        const id_len = @min(parsed[0].len, session.id.len);
        @memcpy(session.id[0..id_len], parsed[0][0..id_len]);
        session.id[id_len] = 0;
        session.id_len = id_len;
        const rt_len = @min(parsed[2].len, session.runtime_dir.len);
        @memcpy(session.runtime_dir[0..rt_len], parsed[2][0..rt_len]);
        session.runtime_dir[rt_len] = 0;
        session.runtime_len = rt_len;
        const duped = linux.fcntl(parsed[3].value, linux.F.DUPFD_CLOEXEC, 3);
        if (linux.errno(duped) == .SUCCESS) session.fifo_fd = @intCast(duped);
        return session;
    }

    fn close(self: *LogindSession) void {
        if (self.fifo_fd >= 0) {
            _ = linux.close(self.fifo_fd);
            self.fifo_fd = -1;
        }
        if (self.id_len > 0) {
            if (self.conn.callBlocking(.{
                .destination = "org.freedesktop.login1",
                .path = "/org/freedesktop/login1",
                .interface = "org.freedesktop.login1.Manager",
                .member = "ReleaseSession",
            }, .{self.id[0..self.id_len]}, 10000)) |reply| reply.deinit() else |_| {}
        }
        self.conn.close();
    }
};

fn performPower(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, action_byte: u8) bool {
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
    username: [256:0]u8 = @splat(0),
    username_len: usize = 0,
    password: [1024:0]u8 = @splat(0),
    password_len: usize = 0,

    fn clearPassword(self: *AuthResult) void {
        std.crypto.secureZero(u8, &self.password);
        self.password_len = 0;
    }
};

fn waitPid(pid: linux.pid_t) void {
    var status: i32 = 0;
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

/// Unlocks desktop-secrets for `username` by feeding `password` over a private
/// socketpair to `/proc/self/exe secrets-login` running as the user's UID/GID.
fn unlockSecrets(io: std.Io, username: []const u8, uid: u32, gid: u32, home: []const u8, runtime_dir: []const u8, session_id: []const u8, password: []const u8) void {
    if (uid == 0 or password.len == 0) return;
    var fds: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds) != 0) return;
    const child = forkProcess() orelse {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return;
    };
    if (child == 0) {
        _ = linux.close(fds[1]);
        if (linux.errno(linux.dup2(fds[0], 0)) != .SUCCESS or linux.errno(linux.fcntl(0, linux.F.SETFD, 0)) != .SUCCESS) linux.exit_group(1);
        if (fds[0] != 0) _ = linux.close(fds[0]);
        const opened = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(opened) != .SUCCESS) linux.exit_group(1);
        const nullfd: linux.fd_t = @intCast(opened);
        if (linux.errno(linux.dup2(nullfd, 1)) != .SUCCESS or linux.errno(linux.dup2(nullfd, 2)) != .SUCCESS) linux.exit_group(1);
        if (nullfd > 2) _ = linux.close(nullfd);
        _ = linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = false });

        var env: ChildEnv = .{};
        env.set("HOME", home, true);
        env.set("XDG_RUNTIME_DIR", runtime_dir, true);
        var bus_buf: [96]u8 = undefined;
        if (std.fmt.bufPrint(&bus_buf, "unix:path=/run/user/{d}/bus", .{uid})) |bus_addr| env.set("DBUS_SESSION_BUS_ADDRESS", bus_addr, true) else |_| {}
        env.set("XDG_SESSION_ID", session_id, true);

        users.setIdentity(io, username, uid, gid) catch linux.exit_group(1);
        const argv = [_:null]?[*:0]const u8{ "/proc/self/exe", "secrets-login" };
        _ = linux.execve("/proc/self/exe", &argv, &env.entries);
        linux.exit_group(1);
    }
    _ = linux.close(fds[0]);
    var offset: usize = 0;
    while (offset < password.len) {
        const n = linux.sendto(fds[1], password[offset..].ptr, password.len - offset, linux.MSG.NOSIGNAL, null, 0);
        const send_error = linux.errno(n);
        if (send_error == .INTR) continue;
        if (send_error != .SUCCESS or n == 0) break;
        offset += @intCast(n);
    }
    _ = linux.close(fds[1]);
    waitPid(child);
}

fn runGreeterRound(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, tty_path: [*:0]const u8, vt_num: u32, vt_str: []const u8) ?AuthResult {
    const greeter_pw = users.byName(io, "greeter") orelse {
        std.log.err("dm: user 'greeter' does not exist", .{});
        return null;
    };
    const greeter_uid = greeter_pw.uid;
    const greeter_gid = greeter_pw.gid;
    const greeter_home: [*:0]const u8 = if (greeter_pw.home().len > 0) greeter_pw.home().ptr else "/var/lib/greeter";

    var fds: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM, 0, &fds) != 0) return null;

    // Fork a dedicated session leader so logind never moves the DM daemon
    // itself into the greeter's session scope.
    const session_pid = forkProcess() orelse {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return null;
    };
    if (session_pid == 0) {
        _ = linux.close(fds[0]);
        attachControllingTty(tty_path);

        var session = LogindSession.open(a, io, environ, greeter_uid, "desktop-greeter", "greeter", vt_num, "tty1") orelse {
            std.log.err("dm: logind CreateSession(desktop-greeter) failed", .{});
            linux.exit_group(1);
        };

        const child_pid = forkProcess() orelse {
            session.close();
            linux.exit_group(1);
        };
        if (child_pid == 0) {
            const target_fd: c_int = 3;
            if (fds[1] != target_fd) {
                if (linux.errno(linux.dup2(fds[1], target_fd)) != .SUCCESS) linux.exit_group(1);
                _ = linux.close(fds[1]);
            }
            _ = linux.fcntl(target_fd, linux.F.SETFD, 0);
            _ = linux.close_range(4, -1, .{ .UNSHARE = false, .CLOEXEC = false });

            var runtime_buf: [64]u8 = undefined;
            const runtime_fallback = std.fmt.bufPrint(&runtime_buf, "/run/user/{d}", .{greeter_uid}) catch "/tmp";
            const runtime_dir = if (session.runtime_len > 0) session.runtime_dir[0..session.runtime_len] else runtime_fallback;
            const saved_home = copyZ(256, greeter_home);

            var env: ChildEnv = .{};
            env.set("HOME", std.mem.span(greeter_home), true);
            env.set("USER", "greeter", true);
            env.set("LOGNAME", "greeter", true);
            env.set("XDG_RUNTIME_DIR", runtime_dir, true);
            if (session.id_len > 0) env.set("XDG_SESSION_ID", session.id[0..session.id_len], true);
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
        session.close();
        linux.exit_group(0);
    }

    _ = linux.close(fds[1]);
    active_child.store(session_pid, .release);
    defer active_child.store(0, .release);
    if (!dm_running.load(.acquire)) _ = linux.kill(session_pid, .TERM);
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

            if (auth_check.authenticate(&user_buf, &pass_buf)) {
                const reply = [1]u8{@backingInt(greeter.Reply.ok)};
                _ = greeter.writeAll(io, fds[0], &reply);
                var res: AuthResult = .{ .username_len = user_len, .password_len = pass_len };
                @memcpy(res.username[0..user_len], user_buf[0..user_len]);
                @memcpy(res.password[0..pass_len], pass_buf[0..pass_len]);
                auth_result = res;
                break;
            } else {
                const reply = [1]u8{@backingInt(greeter.Reply.failed)};
                if (!greeter.writeAll(io, fds[0], &reply)) break;
            }
        } else break;
    }
    _ = linux.close(fds[0]);
    // Wait for the greeter session leader (and compositor) to exit and close its logind session.
    waitPid(session_pid);
    return auth_result;
}

fn runUserSession(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, auth: *AuthResult, tty_path: [*:0]const u8, vt_num: u32, vt_str: []const u8) void {
    defer auth.clearPassword();
    const username: [*:0]const u8 = &auth.username;
    const pw = users.byName(io, std.mem.span(username)) orelse return;
    const uid = pw.uid;
    const gid = pw.gid;
    const home: [*:0]const u8 = if (pw.home().len > 0) pw.home().ptr else "/";
    const shell: [*:0]const u8 = if (pw.shell().len > 0) pw.shell().ptr else "/bin/sh";

    // Fork a dedicated user session leader so logind puts it (not the DM
    // daemon) in the user's session-N.scope and starts user@<uid>.service.
    const session_pid = forkProcess() orelse return;
    if (session_pid == 0) {
        attachControllingTty(tty_path);
        var session = LogindSession.open(a, io, environ, uid, "desktop-login", "user", vt_num, "tty1") orelse {
            std.log.err("dm: logind CreateSession(desktop-login) failed for {s}", .{auth.username[0..auth.username_len]});
            auth.clearPassword();
            linux.exit_group(1);
        };

        var runtime_buf: [64]u8 = undefined;
        const runtime_fallback = std.fmt.bufPrint(&runtime_buf, "/run/user/{d}", .{uid}) catch "/tmp";
        const runtime_dir = if (session.runtime_len > 0) session.runtime_dir[0..session.runtime_len] else runtime_fallback;
        unlockSecrets(io, auth.username[0..auth.username_len], uid, gid, std.mem.span(home), runtime_dir, session.id[0..session.id_len], auth.password[0..auth.password_len]);
        auth.clearPassword();

        const child_pid = forkProcess() orelse {
            session.close();
            linux.exit_group(1);
        };
        if (child_pid == 0) {
            _ = linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = false });

            const saved_home = copyZ(256, home);

            var env: ChildEnv = .{};
            env.set("HOME", std.mem.span(home), true);
            env.set("USER", std.mem.span(username), true);
            env.set("LOGNAME", std.mem.span(username), true);
            env.set("SHELL", std.mem.span(shell), true);
            env.set("XDG_RUNTIME_DIR", runtime_dir, true);
            if (session.id_len > 0) env.set("XDG_SESSION_ID", session.id[0..session.id_len], true);
            env.set("XDG_SEAT", "seat0", true);
            env.set("XDG_VTNR", vt_str, true);
            env.set("XDG_SESSION_TYPE", "wayland", true);
            env.set("XDG_SESSION_CLASS", "user", true);
            env.set("XDG_SESSION_DESKTOP", "desktop", true);
            env.set("XDG_CURRENT_DESKTOP", "desktop:wlroots", true);
            var bus_buf: [96]u8 = undefined;
            if (std.fmt.bufPrint(&bus_buf, "unix:path=/run/user/{d}/bus", .{uid})) |bus_addr| env.set("DBUS_SESSION_BUS_ADDRESS", bus_addr, true) else |_| {}
            env.set("PATH", "/run/wrappers/bin:/run/current-system/sw/bin", true);

            users.setIdentity(io, std.mem.span(username), uid, gid) catch linux.exit_group(1);
            _ = linux.chdir(&saved_home);

            // Only this login knows its logind session; hand it to systemd --user.
            // desktop-zig.service sources /etc/profile and exports the rest itself.
            const script =
                \\set -e
                \\systemctl --user import-environment XDG_SESSION_ID XDG_SEAT XDG_VTNR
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
        session.close();
        linux.exit_group(0);
    }

    auth.clearPassword();
    waitChild(session_pid);
}

pub fn run(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !void {
    _ = linux.sigaction(.PIPE, &.{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 }, null);
    const action: linux.Sigaction = .{ .handler = .{ .handler = &handleSignal }, .mask = linux.sigemptyset(), .flags = linux.SA.RESTART };
    for ([_]linux.SIG{ .TERM, .INT, .HUP }) |sig| _ = linux.sigaction(sig, &action, null);

    // desktop.nix runs the display manager on tty1.
    const vt_str = "1";
    const vt_num: u32 = 1;
    const tty_path: [:0]const u8 = "/dev/tty1";

    while (dm_running.load(.acquire)) {
        activateVt(io, @intCast(vt_num));
        if (runGreeterRound(a, io, environ, tty_path.ptr, vt_num, vt_str)) |auth_val| {
            var auth = auth_val;
            defer auth.clearPassword();
            runUserSession(a, io, environ, &auth, tty_path.ptr, vt_num, vt_str);
        } else if (dm_running.load(.acquire)) {
            io.sleep(.fromMilliseconds(500), .awake) catch {};
        }
    }
}
