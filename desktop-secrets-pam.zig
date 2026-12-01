//! Optional PAM login bridge. Cache the existing token; never prompt or authenticate.
//! Only a child with the user's UID connects to their session bus.
const std = @import("std");
const linux = std.os.linux;
const users = @import("desktop").users;
const pam = @import("desktop").pam;
const Handle = pam.pam_handle_t;
const Cached = struct { length: usize, password: [4096]u8 };
const CacheAllocation = struct {
    // Give mlock and munlock whole pages dedicated to the cached token.
    token: Cached align(std.heap.page_size_max),
    allocator: std.mem.Allocator,
};
fn cleanup(_: ?*Handle, data: ?*anyopaque, _: c_int) callconv(.c) void {
    if (data) |ptr| {
        const cache: *Cached = @ptrCast(@alignCast(ptr));
        const allocation: *CacheAllocation = @alignCast(@fieldParentPtr("token", cache));
        const allocator = allocation.allocator;
        std.crypto.secureZero(u8, std.mem.asBytes(allocation));
        _ = linux.munlock(@ptrCast(allocation), @sizeOf(CacheAllocation));
        allocator.destroy(allocation);
    }
}
export fn pam_sm_authenticate(handle: ?*Handle, _: c_int, _: c_int, _: [*c][*c]const u8) c_int {
    return cacheToken(std.heap.page_allocator, handle);
}
fn cacheToken(allocator: std.mem.Allocator, handle: ?*Handle) c_int {
    var token: ?*const anyopaque = null;
    if (pam.pam_get_item(handle, pam.PAM_AUTHTOK, &token) != 0 or token == null) return pam.PAM_IGNORE;
    const password = std.mem.span(@as([*:0]const u8, @ptrCast(token.?)));
    if (password.len == 0 or password.len > 4096) return pam.PAM_IGNORE;
    const allocation = allocator.create(CacheAllocation) catch return pam.PAM_IGNORE;
    allocation.* = .{ .allocator = allocator, .token = .{ .length = password.len, .password = @splat(0) } };
    const cached = &allocation.token;
    @memcpy(cached.password[0..password.len], password);
    if (linux.mlock(@ptrCast(allocation), @sizeOf(CacheAllocation)) != 0) {
        cleanup(handle, cached, 0);
        return pam.PAM_IGNORE;
    }
    if (pam.pam_set_data(handle, "desktop-secrets-token", cached, &cleanup) != 0) cleanup(handle, cached, 0);
    return pam.PAM_IGNORE;
}
export fn pam_sm_setcred(_: ?*Handle, _: c_int, _: c_int, _: [*c][*c]const u8) c_int {
    return pam.PAM_IGNORE;
}
export fn pam_sm_close_session(_: ?*Handle, _: c_int, _: c_int, _: [*c][*c]const u8) c_int {
    return pam.PAM_IGNORE;
}
export fn pam_sm_open_session(handle: ?*Handle, _: c_int, argc: c_int, argv: [*c][*c]const u8) c_int {
    return openSession(std.heap.page_allocator, handle, argc, argv);
}
fn openSession(allocator: std.mem.Allocator, handle: ?*Handle, argc: c_int, argv: [*c][*c]const u8) c_int {
    var raw: ?*const anyopaque = null;
    if (pam.pam_get_data(handle, "desktop-secrets-token", &raw) != 0 or raw == null) return pam.PAM_IGNORE;
    const cached: *Cached = @ptrCast(@alignCast(@constCast(raw.?)));
    if (cached.length == 0) return pam.PAM_IGNORE;
    defer {
        std.crypto.secureZero(u8, &cached.password);
        cached.length = 0;
    }
    var username: ?[*:0]const u8 = null;
    if (pam.pam_get_user(handle, &username, null) != 0 or username == null) return pam.PAM_IGNORE;
    // The host process hands a PAM module no std.Io, so own one for this call.
    // Account lookups need only its plain file system calls, here and in the
    // forked child; the single-threaded preset installs no signal handlers.
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    const user = users.byName(io, std.mem.span(username.?)) orelse return pam.PAM_IGNORE;
    const user_id = user.uid;
    const group_id = user.gid;
    if (user_id == 0) return pam.PAM_IGNORE;
    var helper: ?[*:0]const u8 = null;
    for (0..@intCast(@max(argc, 0))) |i| {
        const option = std.mem.span(argv[i]);
        if (std.mem.startsWith(u8, option, "helper=/")) helper = @ptrCast(argv[i] + 7);
    }
    const executable = helper orelse return pam.PAM_IGNORE;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    const home = std.fmt.allocPrintSentinel(scratch, "HOME={s}", .{user.home()}, 0) catch return pam.PAM_IGNORE;
    const runtime = std.fmt.allocPrintSentinel(scratch, "XDG_RUNTIME_DIR=/run/user/{d}", .{user_id}, 0) catch return pam.PAM_IGNORE;
    const bus = std.fmt.allocPrintSentinel(scratch, "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/{d}/bus", .{user_id}, 0) catch return pam.PAM_IGNORE;
    const session = std.fmt.allocPrintSentinel(scratch, "XDG_SESSION_ID={s}", .{pam.pam_getenv(handle, "XDG_SESSION_ID") orelse ""}, 0) catch return pam.PAM_IGNORE;
    const env = [_:null]?[*:0]const u8{ home, runtime, bus, session };
    const args = [_:null]?[*:0]const u8{ executable, "secrets-login" };
    var fds: [2]c_int = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds) != 0) return pam.PAM_IGNORE;
    // The child makes only system calls before exec, so a raw fork is safe even
    // inside a multithreaded host process.
    const forked = linux.fork();
    const child: linux.pid_t = if (linux.errno(forked) == .SUCCESS) @intCast(forked) else -1;
    if (child == 0) {
        _ = linux.close(fds[1]);
        if (linux.errno(linux.dup2(fds[0], 0)) != .SUCCESS or linux.errno(linux.fcntl(0, linux.F.SETFD, 0)) != .SUCCESS) linux.exit_group(1);
        if (fds[0] != 0) _ = linux.close(fds[0]);
        const opened = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(opened) != .SUCCESS) linux.exit_group(1);
        const nullfd: linux.fd_t = @intCast(opened);
        if (linux.errno(linux.dup2(nullfd, 1)) != .SUCCESS or linux.errno(linux.dup2(nullfd, 2)) != .SUCCESS) linux.exit_group(1);
        if (nullfd > 2) _ = linux.close(nullfd);
        if (linux.close_range(3, -1, .{ .UNSHARE = false, .CLOEXEC = false }) != 0) linux.exit_group(1);
        if (linux.geteuid() == 0) {
            users.setIdentity(io, std.mem.span(username.?), user_id, group_id) catch linux.exit_group(1);
        } else if (linux.geteuid() != user_id or linux.getegid() != group_id) linux.exit_group(1);
        _ = linux.execve(executable, &args, &env);
        linux.exit_group(1);
    }
    _ = linux.close(fds[0]);
    if (child > 0) {
        // The socketpair suppresses SIGPIPE if the helper exits before reading.
        var offset: usize = 0;
        while (offset < cached.length) {
            const n = linux.sendto(fds[1], cached.password[offset..].ptr, cached.length - offset, linux.MSG.NOSIGNAL, null, 0);
            const send_error = linux.errno(n);
            if (send_error == .INTR) continue;
            if (send_error != .SUCCESS or n == 0) break;
            offset += @intCast(n);
        }
    }
    _ = linux.close(fds[1]);
    if (child > 0) {
        var status: c_int = 0;
        while (linux.errno(linux.waitpid(child, &status, 0)) == .INTR) {}
    }
    return pam.PAM_IGNORE;
}
