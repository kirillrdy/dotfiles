//! Independent ext-session-lock client. Only successful PAM authentication sends unlock.
const std = @import("std");
const linux = std.os.linux;
const wl = @import("wayland-client");
const wire = @import("wayland-wire");
const dbus = @import("dbus");
const env = @import("desktop-env");
const auth = @import("desktop-lock-auth.zig");
const view = @import("desktop-lock-view.zig");
const login = @import("desktop-login-ui.zig");
const login_client = @import("desktop-login-client.zig");
const SecretBuffer = login.SecretBuffer;
const raster = @import("desktop-raster.zig");

/// Calls the session's secrets service and waits; used outside the GLib loop,
/// including from the authentication thread, so it uses a private connection.
fn secretsCall(a: std.mem.Allocator, io: std.Io, member: []const u8, args: anytype, timeout_ms: u32) void {
    const connection = dbus.Connection.open(a, io, .session) catch return;
    defer connection.close();
    const reply = connection.callBlocking(.{ .destination = "org.freedesktop.secrets", .path = "/org/freedesktop/secrets", .interface = "org.dotfiles.Desktop.Secrets", .member = member, .no_auto_start = true }, args, timeout_ms) catch return;
    reply.deinit();
}
fn screenLocked(a: std.mem.Allocator, io: std.Io, locked: bool) void {
    secretsCall(a, io, "SetScreenLocked", .{locked}, 3000);
}
fn unlockSecrets(allocator: std.mem.Allocator, io: std.Io, password: []const u8) void {
    secretsCall(allocator, io, "LoginUnlock", .{dbus.Bytes{ .value = password }}, 30000);
}
const LoginClient = login_client.Client(State);
const Output = LoginClient.Output;
const Seat = LoginClient.Seat;

/// The blurred wallpaper at an output's current buffer size, painted once per size.
const Backdrop = struct {
    pixels: []u32 = &.{},
    width: u32 = 0,
    height: u32 = 0,

    pub fn deinit(self: *Backdrop, a: std.mem.Allocator) void {
        a.free(self.pixels);
        self.* = .{};
    }
};

/// GNOME returns an unattended prompt to the clock after two minutes.
const prompt_timeout_us = 120 * std.time.us_per_s;
const State = struct {
    client: LoginClient,
    manager: ?wl.ext_session_lock_manager_v1 = null,
    lock: ?wl.ext_session_lock_v1 = null,
    view: *view.View,
    stage: view.Stage = .clock,
    last_activity: i64 = 0,
    user: [*:0]const u8,
    authenticator: *const fn ([*:0]const u8, [*:0]const u8) bool = auth.authenticate,
    ready_fd: c_int = -1,
    managed_readiness: bool = false,
    locked: bool = false,
    unlocked: bool = false,

    pub const name = "desktop-lock";
    pub const fail_closed = true;
    pub const cursor_shapes = false;
    pub const retry_ms = 1500;
    pub const Role = wl.ext_session_lock_surface_v1;
    pub const OutputData = Backdrop;

    pub fn canAttach(self: *State) bool {
        return self.lock != null;
    }

    pub fn attachRole(self: *State, output: *Output, surface: wl.wl_surface) Role {
        const lock_surface = self.lock.?.get_lock_surface(surface, output.output);
        lock_surface.listen(Output, output, configured);
        return lock_surface;
    }

    fn configured(output: *Output, lock_surface: wl.ext_session_lock_surface_v1, event: wl.ext_session_lock_surface_v1.Event) void {
        const value = event.configure;
        lock_surface.ack_configure(value.serial);
        output.configure(value.width, value.height);
    }

    pub fn bindGlobal(self: *State, registry: wl.wl_registry, global: u32, interface: []const u8, _: u32) void {
        if (std.mem.eql(u8, interface, "ext_session_lock_manager_v1")) {
            self.manager = registry.bind(global, wl.ext_session_lock_manager_v1, 1);
        }
    }

    pub fn paint(self: *State, output: *Output, target: raster.Buffer, scale: u32) void {
        const backdrop = &output.data;
        if (backdrop.width != target.width or backdrop.height != target.height) {
            backdrop.deinit(self.client.allocator);
            if (self.client.allocator.alloc(u32, target.pixels.len)) |memory| {
                self.view.background(.{ .pixels = memory, .width = target.width, .height = target.height });
                backdrop.* = .{ .pixels = memory, .width = target.width, .height = target.height };
            } else |_| {}
        }
        if (backdrop.pixels.len == target.pixels.len) @memcpy(target.pixels, backdrop.pixels) else self.view.background(target);
        self.view.paint(target, scale, self.frame());
    }

    pub fn pointer(self: *State, _: *Seat, event: login_client.Pointer) void {
        if (event == .button) self.click();
    }

    pub fn keyboardLeave(self: *State) void {
        if (self.client.busy) return;
        self.client.password.clear();
        self.client.changed();
    }

    pub fn key(self: *State, seat: *Seat, code: u32, symbol: u32) void {
        if (!self.locked) return;
        self.last_activity = std.Io.Clock.awake.now(self.client.io).toMicroseconds();
        if (self.stage == .clock) {
            // Like GNOME, any key raises the prompt and a printable one starts the password.
            self.stage = .prompt;
            if (symbol != 0xff0d and symbol != 0xff8d and symbol != 0xff1b and symbol != 0xff08) seat.typeInto(self.client.password, code);
            _ = self.client.recount();
            self.render();
            return;
        }
        switch (symbol) {
            0xff0d, 0xff8d => self.client.authenticate(),
            0xff1b => self.showClock(),
            0xff08 => {
                self.client.password.backspace();
                self.client.changed();
            },
            else => {
                seat.typeInto(self.client.password, code);
                self.client.changed();
            },
        }
    }

    pub fn capsLockChanged(self: *State) void {
        if (self.stage == .prompt) self.render();
    }

    pub fn verify(self: *State) bool {
        const password = self.client.password;
        const success = self.authenticator(self.user, &password.bytes);
        if (success) {
            screenLocked(self.client.allocator, self.client.io, false);
            unlockSecrets(self.client.allocator, self.client.io, password.slice());
        }
        return success;
    }

    pub fn acceptAuth(self: *State) bool {
        return self.locked;
    }

    pub fn authenticated(self: *State) void {
        // Revoke managed readiness before the compositor processes unlock.
        if (self.ready_fd >= 0) {
            _ = linux.close(self.ready_fd);
            self.ready_fd = -1;
        }
        self.lock.?.unlock_and_destroy();
        self.lock = null;
        self.client.connection.roundtrip() catch std.process.exit(1);
        self.unlocked = true;
    }

    /// Once a second: advance the clock and retire an unattended prompt.
    pub fn tick(self: *State) void {
        if (self.stage == .prompt and !self.client.busy and std.Io.Clock.awake.now(self.client.io).toMicroseconds() - self.last_activity > prompt_timeout_us) {
            _ = self.view.tick();
            self.showClock();
        } else if (self.view.tick() and self.stage == .clock) self.render();
    }

    fn render(self: *State) void {
        self.client.render();
    }

    fn frame(self: *const State) view.Frame {
        return .{
            .stage = self.stage,
            .status = self.client.status(),
            .typed = self.client.typed,
            .caps_lock = self.client.caps_lock,
            .spin = login.spinPhase(self.client.io),
        };
    }

    fn showClock(self: *State) void {
        // The worker thread owns the password while PAM runs.
        if (self.client.busy) return;
        self.client.resetPassword();
        self.stage = .clock;
        self.render();
    }

    fn click(self: *State) void {
        if (self.client.busy or !self.locked or self.client.done) return;
        self.last_activity = std.Io.Clock.awake.now(self.client.io).toMicroseconds();
        if (self.stage == .clock) {
            self.stage = .prompt;
            self.render();
            return;
        }
        const output = self.client.pointer_output orelse return;
        const layout = view.Layout.compute(@floatFromInt(output.width), @floatFromInt(output.height));
        if (layout.back.contains(self.client.pointer_x, self.client.pointer_y)) self.showClock();
    }

    fn lockEvent(self: *State, _: wl.ext_session_lock_v1, event: wl.ext_session_lock_v1.Event) void {
        switch (event) {
            .locked => {
                self.locked = true;
                screenLocked(self.client.allocator, self.client.io, true);
                if (self.ready_fd >= 0) {
                    // Keep protecting the session if the requesting shell has exited.
                    if (linux.write(self.ready_fd, "1", 1) != 1) std.log.warn("lock readiness receiver disconnected", .{});
                    if (!self.managed_readiness) {
                        _ = linux.close(self.ready_fd);
                        self.ready_fd = -1;
                    }
                }
            },
            // Never send unlock on rejection or compositor termination.
            .finished => self.client.done = true,
        }
    }
};

/// `program` is this process's argv[0], which a daemonized locker keeps.
pub fn run(a: std.mem.Allocator, io: std.Io, program: []const u8, args: []const []const u8) !void {
    return runWithAuthenticator(a, io, program, args, auth.authenticate);
}

/// Isolated protocol tests supply an authenticator without changing the module graph.
pub fn runWithAuthenticator(a: std.mem.Allocator, io: std.Io, program: []const u8, args: []const []const u8, authenticator: *const fn ([*:0]const u8, [*:0]const u8) bool) !void {
    var daemonize = false;
    var ready_fd: c_int = -1;
    var wallpaper: ?[]const u8 = null;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--daemonize") or std.mem.eql(u8, arg, "-f")) {
            daemonize = true;
        } else if (std.mem.eql(u8, arg, "--wallpaper") and index + 1 < args.len and wallpaper == null) {
            index += 1;
            wallpaper = args[index];
        } else if (std.mem.eql(u8, arg, "--ready-fd") and index + 1 < args.len and ready_fd < 0) {
            index += 1;
            ready_fd = std.fmt.parseInt(c_int, args[index], 10) catch return error.InvalidReadyFd;
            if (ready_fd < 3) return error.InvalidReadyFd;
        } else return error.InvalidLockArguments;
    }
    if (daemonize and ready_fd >= 0) return error.InvalidLockArguments;
    if (daemonize) {
        // The locker runs as a fresh image of this program in its own process
        // group, reporting on a pipe once the compositor confirms the lock.
        // Nothing of this process's threads or allocator state carries over.
        var fds: [2]c_int = undefined;
        if (linux.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return error.PipeFailed;
        defer _ = linux.close(fds[0]);
        var write_open = true;
        defer if (write_open) {
            _ = linux.close(fds[1]);
        };
        var number: [16]u8 = undefined;
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.appendSlice(a, &.{ program, "lock", "--ready-fd", std.fmt.bufPrint(&number, "{d}", .{fds[1]}) catch unreachable });
        if (wallpaper) |path| try argv.appendSlice(a, &.{ "--wallpaper", path });
        var environment = try env.createMap(a);
        defer environment.deinit();
        const report: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        var child = std.process.spawn(io, .{ .exe = .{ .explicit = .{ .dir = .cwd(), .path = "/proc/self/exe" } }, .argv = argv.items, .environ_map = &environment, .stdin = .ignore, .inherit_files = &.{report}, .pgid = 0 }) catch return error.ForkFailed;
        _ = linux.close(fds[1]);
        write_open = false;
        const ready: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
        var byte: [1]u8 = .{0};
        var buffers = [_][]u8{&byte};
        const got = ready.readStreaming(io, &buffers) catch 0;
        if (got != 1 or byte[0] != '1') {
            _ = child.wait(io) catch {};
            return error.LockNotAcquired;
        }
        return;
    }
    defer {
        if (ready_fd >= 0) _ = linux.close(ready_fd);
    }
    if (linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0) != 0) return error.PrctlFailed;
    // Terminating the client leaves the compositor locked; ignore ordinary logout signals.
    const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    for ([_]linux.SIG{ .TERM, .HUP, .PIPE, .INT }) |sig| _ = linux.sigaction(sig, &ignore, null);
    const password = try SecretBuffer.create();
    defer password.destroy();
    const user = @import("desktop-users.zig").byId(linux.getuid()) orelse return error.UnknownUser;
    const username = try a.dupeSentinel(u8, user.name(), 0);
    defer a.free(username);
    const connection = wire.Connection.connect(a, io) catch return error.NoWaylandDisplay;
    defer connection.deinit();
    // Prepare public labels and the blurred wallpaper before requesting the session lock.
    const wallpaper_path = if (wallpaper) |path| try a.dupeSentinel(u8, path, 0) else null;
    defer if (wallpaper_path) |path| a.free(path);
    const avatar_path = try std.fmt.allocPrintSentinel(a, "/var/lib/AccountsService/icons/{s}", .{username}, 0);
    defer a.free(avatar_path);
    // GECOS starts with the full name, as GNOME's user widget shows it.
    const gecos = user.fullName();
    var lock_view = try view.View.init(a, .{
        .wallpaper = if (wallpaper_path) |path| path.ptr else null,
        .avatar = avatar_path.ptr,
        .name = if (gecos.len > 0 and std.unicode.utf8ValidateSlice(gecos)) gecos else username,
    });
    defer lock_view.deinit();
    var state = State{
        .client = .{ .allocator = a, .io = io, .connection = connection, .password = password },
        .view = &lock_view,
        .user = username.ptr,
        .authenticator = authenticator,
        .ready_fd = ready_fd,
        .managed_readiness = !daemonize and ready_fd >= 0,
    };
    defer state.client.deinit();
    try state.client.connect();
    if (state.manager == null or state.client.compositor == null or state.client.shm == null) return error.SessionLockUnavailable;
    const lock = state.manager.?.lock();
    state.lock = lock;
    lock.listen(State, &state, State.lockEvent);
    state.client.attachAll();
    state.client.run();
    ready_fd = state.ready_fd;
    if (!state.unlocked) return error.LockNotAcquired;
}
