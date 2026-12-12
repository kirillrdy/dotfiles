//! Native Zig display manager daemon (`desktop-zig dm`).
//! Owns the login VT, runs the unprivileged GDM-styled greeter inside a logind
//! greeter session, authenticates users via unix_chkpwd, opens logind sessions
//! directly over D-Bus, unlocks desktop-secrets, and runs `desktop-zig.service`
//! under `systemd --user`.
const std = @import("std");
const linux = std.os.linux;
const fdio = @import("desktop-fd");
const users = @import("desktop-users.zig");
const dbus = @import("dbus");
const greeter = @import("desktop-greeter.zig");
const auth_check = @import("desktop-lock-auth.zig");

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

fn activateVt(io: std.Io, vt: i32) void {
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

    fn open(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, uid: u32, service: []const u8, class: []const u8, vtnr: u32, tty: []const u8) ?LogindSession {
        const conn = dbus.Connection.open(allocator, io, environ, .system) catch return null;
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

fn performPower(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, action_byte: u8) bool {
    const member: []const u8 = switch (action_byte) {
        0 => "Suspend",
        1 => "Reboot",
        2 => "PowerOff",
        else => return false,
    };
    const conn = dbus.Connection.open(allocator, io, environ, .system) catch return false;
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
fn unlockSecrets(allocator: std.mem.Allocator, io: std.Io, username: []const u8, uid: u32, gid: u32, home: []const u8, runtime_dir: []const u8, session_id: []const u8, password: []const u8) void {
    if (uid == 0 or password.len == 0) return;
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    env.put("HOME", home) catch return;
    env.put("XDG_RUNTIME_DIR", runtime_dir) catch return;
    var bus_buf: [96]u8 = undefined;
    if (std.fmt.bufPrint(&bus_buf, "unix:path=/run/user/{d}/bus", .{uid})) |bus_addr| env.put("DBUS_SESSION_BUS_ADDRESS", bus_addr) catch return else |_| {}
    env.put("XDG_SESSION_ID", session_id) catch return;
    const envp = env.createPosixBlock(allocator, .{}) catch return;
    defer envp.deinit(allocator);

    var fds: [2]i32 = undefined;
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

        users.setIdentity(io, username, uid, gid) catch linux.exit_group(1);
        const argv = [_:null]?[*:0]const u8{ "/proc/self/exe", "secrets-login" };
        _ = linux.execve("/proc/self/exe", &argv, envp.slice.ptr);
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

fn runGreeterRound(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, tty_path: [*:0]const u8, vt_num: u32, vt_str: []const u8) ?AuthResult {
    const greeter_pw = users.byName(io, "greeter") orelse {
        std.log.err("dm: user 'greeter' does not exist", .{});
        return null;
    };
    const greeter_uid = greeter_pw.uid;
    const greeter_gid = greeter_pw.gid;
    const greeter_home: [*:0]const u8 = if (greeter_pw.home().len > 0) greeter_pw.home().ptr else "/var/lib/greeter";

    var fds: [2]i32 = undefined;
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

        var session = LogindSession.open(allocator, io, environ, greeter_uid, "desktop-greeter", "greeter", vt_num, "tty1") orelse {
            std.log.err("dm: logind CreateSession(desktop-greeter) failed", .{});
            linux.exit_group(1);
        };

        var runtime_buf: [64]u8 = undefined;
        const runtime_fallback = std.fmt.bufPrint(&runtime_buf, "/run/user/{d}", .{greeter_uid}) catch "/tmp";
        const runtime_dir = if (session.runtime_len > 0) session.runtime_dir[0..session.runtime_len] else runtime_fallback;
        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        env.put("HOME", std.mem.span(greeter_home)) catch linux.exit_group(1);
        env.put("USER", "greeter") catch linux.exit_group(1);
        env.put("LOGNAME", "greeter") catch linux.exit_group(1);
        env.put("XDG_RUNTIME_DIR", runtime_dir) catch linux.exit_group(1);
        if (session.id_len > 0) env.put("XDG_SESSION_ID", session.id[0..session.id_len]) catch linux.exit_group(1);
        env.put("XDG_SEAT", "seat0") catch linux.exit_group(1);
        env.put("XDG_VTNR", vt_str) catch linux.exit_group(1);
        env.put("XDG_SESSION_TYPE", "wayland") catch linux.exit_group(1);
        env.put("XCURSOR_THEME", "Adwaita") catch linux.exit_group(1);
        env.put("XCURSOR_SIZE", "24") catch linux.exit_group(1);
        const envp = env.createPosixBlock(allocator, .{}) catch linux.exit_group(1);
        defer envp.deinit(allocator);

        const child_pid = forkProcess() orelse {
            session.close();
            linux.exit_group(1);
        };
        if (child_pid == 0) {
            const target_fd: i32 = 3;
            if (fds[1] != target_fd) {
                if (linux.errno(linux.dup2(fds[1], target_fd)) != .SUCCESS) linux.exit_group(1);
                _ = linux.close(fds[1]);
            }
            _ = linux.fcntl(target_fd, linux.F.SETFD, 0);
            _ = linux.close_range(4, -1, .{ .UNSHARE = false, .CLOEXEC = false });

            const saved_home = copyZ(256, greeter_home);
            users.setIdentity(io, "greeter", greeter_uid, greeter_gid) catch linux.exit_group(1);
            _ = linux.chdir(&saved_home);

            const argv = [_:null]?[*:0]const u8{ "/proc/self/exe", "greeter", "3" };
            _ = linux.execve("/proc/self/exe", &argv, envp.slice.ptr);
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
        if (!fdio.readAll(io, fds[0], &op_byte)) break;
        if (op_byte[0] == @backingInt(greeter.Op.power)) {
            var action_byte: [1]u8 = undefined;
            if (!fdio.readAll(io, fds[0], &action_byte)) break;
            const ok = performPower(allocator, io, environ, action_byte[0]);
            const reply = [1]u8{if (ok) @backingInt(greeter.Reply.ok) else @backingInt(greeter.Reply.failed)};
            _ = fdio.writeAll(io, fds[0], &reply);
        } else if (op_byte[0] == @backingInt(greeter.Op.auth)) {
            var lengths: [4]u8 = undefined;
            if (!fdio.readAll(io, fds[0], &lengths)) break;
            const user_len = std.mem.readInt(u16, lengths[0..2], .little);
            const pass_len = std.mem.readInt(u16, lengths[2..4], .little);
            if (user_len == 0 or user_len > 256 or pass_len == 0 or pass_len > 1024) {
                const reply = [1]u8{@backingInt(greeter.Reply.failed)};
                _ = fdio.writeAll(io, fds[0], &reply);
                break;
            }
            var user_buf: [256:0]u8 = @splat(0);
            var pass_buf: [1024:0]u8 = @splat(0);
            defer std.crypto.secureZero(u8, &pass_buf);
            if (!fdio.readAll(io, fds[0], user_buf[0..user_len]) or !fdio.readAll(io, fds[0], pass_buf[0..pass_len])) break;
            user_buf[user_len] = 0;
            pass_buf[pass_len] = 0;

            if (auth_check.authenticate(&user_buf, &pass_buf)) {
                const reply = [1]u8{@backingInt(greeter.Reply.ok)};
                _ = fdio.writeAll(io, fds[0], &reply);
                var res: AuthResult = .{ .username_len = user_len, .password_len = pass_len };
                @memcpy(res.username[0..user_len], user_buf[0..user_len]);
                @memcpy(res.password[0..pass_len], pass_buf[0..pass_len]);
                auth_result = res;
                break;
            } else {
                const reply = [1]u8{@backingInt(greeter.Reply.failed)};
                if (!fdio.writeAll(io, fds[0], &reply)) break;
            }
        } else break;
    }
    _ = linux.close(fds[0]);
    // Wait for the greeter session leader (and compositor) to exit and close its logind session.
    waitPid(session_pid);
    return auth_result;
}

fn runUserSession(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, auth: *AuthResult, tty_path: [*:0]const u8, vt_num: u32, vt_str: []const u8) void {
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
        var session = LogindSession.open(allocator, io, environ, uid, "desktop-login", "user", vt_num, "tty1") orelse {
            std.log.err("dm: logind CreateSession(desktop-login) failed for {s}", .{auth.username[0..auth.username_len]});
            auth.clearPassword();
            linux.exit_group(1);
        };

        var runtime_buf: [64]u8 = undefined;
        const runtime_fallback = std.fmt.bufPrint(&runtime_buf, "/run/user/{d}", .{uid}) catch "/tmp";
        const runtime_dir = if (session.runtime_len > 0) session.runtime_dir[0..session.runtime_len] else runtime_fallback;
        unlockSecrets(allocator, io, auth.username[0..auth.username_len], uid, gid, std.mem.span(home), runtime_dir, session.id[0..session.id_len], auth.password[0..auth.password_len]);
        auth.clearPassword();

        var env = std.process.Environ.Map.init(allocator);
        defer env.deinit();
        env.put("HOME", std.mem.span(home)) catch linux.exit_group(1);
        env.put("USER", std.mem.span(username)) catch linux.exit_group(1);
        env.put("LOGNAME", std.mem.span(username)) catch linux.exit_group(1);
        env.put("SHELL", std.mem.span(shell)) catch linux.exit_group(1);
        env.put("XDG_RUNTIME_DIR", runtime_dir) catch linux.exit_group(1);
        if (session.id_len > 0) env.put("XDG_SESSION_ID", session.id[0..session.id_len]) catch linux.exit_group(1);
        env.put("XDG_SEAT", "seat0") catch linux.exit_group(1);
        env.put("XDG_VTNR", vt_str) catch linux.exit_group(1);
        env.put("XDG_SESSION_TYPE", "wayland") catch linux.exit_group(1);
        env.put("XDG_SESSION_CLASS", "user") catch linux.exit_group(1);
        env.put("XDG_SESSION_DESKTOP", "desktop") catch linux.exit_group(1);
        env.put("XDG_CURRENT_DESKTOP", "desktop:wlroots") catch linux.exit_group(1);
        var bus_buf: [96]u8 = undefined;
        if (std.fmt.bufPrint(&bus_buf, "unix:path=/run/user/{d}/bus", .{uid})) |bus_addr| env.put("DBUS_SESSION_BUS_ADDRESS", bus_addr) catch linux.exit_group(1) else |_| {}
        env.put("PATH", "/run/wrappers/bin:/run/current-system/sw/bin") catch linux.exit_group(1);
        const envp = env.createPosixBlock(allocator, .{}) catch linux.exit_group(1);
        defer envp.deinit(allocator);

        const child_pid = forkProcess() orelse {
            session.close();
            linux.exit_group(1);
        };
        if (child_pid == 0) {
            _ = linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = false });

            const saved_home = copyZ(256, home);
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
            _ = linux.execve("/bin/sh", &argv, envp.slice.ptr);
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

pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !void {
    _ = linux.sigaction(.PIPE, &.{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 }, null);
    const action: linux.Sigaction = .{ .handler = .{ .handler = &handleSignal }, .mask = linux.sigemptyset(), .flags = linux.SA.RESTART };
    for ([_]linux.SIG{ .TERM, .INT, .HUP }) |sig| _ = linux.sigaction(sig, &action, null);

    // desktop.nix runs the display manager on tty1.
    const vt_str = "1";
    const vt_num: u32 = 1;
    const tty_path: [:0]const u8 = "/dev/tty1";

    while (dm_running.load(.acquire)) {
        activateVt(io, @intCast(vt_num));
        if (runGreeterRound(allocator, io, environ, tty_path.ptr, vt_num, vt_str)) |auth_val| {
            var auth = auth_val;
            defer auth.clearPassword();
            runUserSession(allocator, io, environ, &auth, tty_path.ptr, vt_num, vt_str);
        } else if (dm_running.load(.acquire)) {
            io.sleep(.fromMilliseconds(500), .awake) catch {};
        }
    }
}
