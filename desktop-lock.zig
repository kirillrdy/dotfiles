//! The session's lock screen: an ext-session-lock client on the shell's shared
//! Wayland connection. Only successful authentication sends unlock; a lock the
//! shell abandons leaves the session locked until the compositor stops.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const mainloop = @import("desktop-loop");
const linux = std.os.linux;
const wl = @import("wayland-client");
const dbus = @import("dbus");
const dbus_loop = @import("desktop-dbus-loop.zig");
const native = @import("desktop-surface.zig");
const auth = @import("desktop-lock-auth.zig");
const view = @import("desktop-lock-view.zig");
const Resources = @import("desktop-resources.zig").Resources;
const login = @import("desktop-login-ui.zig");
const raster = @import("desktop-raster.zig");

pub const Authenticator = *const fn ([*:0]const u8, [*:0]const u8) bool;

pub const Options = struct {
    /// Shown blurred behind the lock screen, as GNOME does.
    wallpaper: ?[]const u8 = null,
    /// PAM in the session; fixtures substitute their own.
    authenticator: Authenticator = auth.authenticate,
};

/// Both run on the locker's loop.
pub const Callbacks = struct {
    context: ?*anyopaque,
    /// The compositor now shows only the lock screen.
    locked: *const fn (?*anyopaque) void,
    /// The lock ended: unlocked after authentication (true), or refused or lost.
    /// The locker may be destroyed from here.
    finished: *const fn (?*anyopaque, bool) void,
};

/// GNOME returns an unattended prompt to the clock after two minutes.
const prompt_timeout_us = 120 * std.time.us_per_s;

/// Unlocks the session's secrets with the password that unlocked the screen.
/// It runs on the authentication thread, which owns the password, so it uses a
/// private connection rather than the loop's.
fn unlockSecrets(a: std.mem.Allocator, io: std.Io, environ: *Environment, password: []const u8) void {
    const connection = dbus.Connection.open(a, io, environ, .session) catch return;
    defer connection.close();
    const reply = connection.callBlocking(.{ .destination = "org.freedesktop.secrets", .path = "/org/freedesktop/secrets", .interface = "org.dotfiles.Desktop.Secrets", .member = "LoginUnlock", .no_auto_start = true }, .{dbus.Bytes{ .value = password }}, 30000) catch return;
    reply.deinit();
}

/// The lock surface on one output, with the wallpaper blurred to its size.
const Screen = struct {
    locker: *Locker,
    surface: *native.Surface,
    backdrop: []u32 = &.{},
    backdrop_width: u32 = 0,
    backdrop_height: u32 = 0,

    fn destroy(self: *Screen) void {
        self.surface.destroy();
        self.locker.allocator.free(self.backdrop);
        self.locker.allocator.destroy(self);
    }

    fn paint(data: ?*anyopaque, target: native.Pixels) void {
        const self: *Screen = @ptrCast(@alignCast(data));
        const locker = self.locker;
        if (self.backdrop_width != target.width or self.backdrop_height != target.height) {
            locker.allocator.free(self.backdrop);
            self.backdrop = &.{};
            self.backdrop_width = 0;
            self.backdrop_height = 0;
            if (locker.allocator.alloc(u32, target.pixels.len)) |memory| {
                locker.view.background(.{ .pixels = memory, .width = target.width, .height = target.height });
                self.backdrop = memory;
                self.backdrop_width = target.width;
                self.backdrop_height = target.height;
            } else |_| {}
        }
        if (self.backdrop.len == target.pixels.len) @memcpy(target.pixels, self.backdrop) else locker.view.background(target);
        locker.view.paint(target, self.surface.buffer_scale, locker.frame());
    }

    fn symbol(data: ?*anyopaque, surface: *native.Surface, sym: u32, _: u32, pressed: bool) bool {
        const self: *Screen = @ptrCast(@alignCast(data));
        return self.locker.key(surface, sym, pressed);
    }

    fn text(data: ?*anyopaque, _: *native.Surface, value: []const u8) void {
        const self: *Screen = @ptrCast(@alignCast(data));
        const locker = self.locker;
        if (locker.locked and locker.stage == .prompt) locker.prompt.insert(value);
    }

    fn button(data: ?*anyopaque, _: *native.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
        const self: *Screen = @ptrCast(@alignCast(data));
        if (pressed and code == 0x110) self.locker.click(self, x, y);
    }

    fn focus(data: ?*anyopaque, _: *native.Surface, focused: bool) void {
        const self: *Screen = @ptrCast(@alignCast(data));
        const locker = self.locker;
        // Leaving the keyboard forgets what was typed, unless it is being checked.
        if (focused or locker.prompt.busy) return;
        locker.prompt.reset();
        locker.render();
    }
};

pub const Locker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    client: *native.Client,
    listener: native.Listener = undefined,
    /// For telling the secrets service that the screen is locked.
    bus: ?*dbus_loop.Source = null,
    lock: ?wl.ext_session_lock_v1 = null,
    screens: std.ArrayList(*Screen) = .empty,
    view: view.View,
    prompt: login.Prompt(Locker),
    stage: view.Stage = .clock,
    last_activity: i64 = 0,
    user: [:0]u8,
    authenticator: Authenticator,
    callbacks: Callbacks,
    clock: u32 = 0,
    report: u32 = 0,
    locked: bool = false,
    unlocked: bool = false,
    ended: bool = false,

    pub const retry_ms = 1500;

    /// Asks the compositor to lock the session, covering every output.
    pub fn create(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources, options: Options, callbacks: Callbacks) !*Locker {
        const account = @import("desktop-users.zig").byId(io, linux.getuid()) orelse return error.UnknownUser;
        const username = try a.dupeSentinel(u8, account.name(), 0);
        errdefer a.free(username);
        const password = try login.SecretBuffer.create(resources.secret_pages);
        errdefer password.destroy();
        const wallpaper = if (options.wallpaper) |path| try a.dupeSentinel(u8, path, 0) else null;
        defer if (wallpaper) |path| a.free(path);
        const avatar = try std.fmt.allocPrintSentinel(a, "/var/lib/AccountsService/icons/{s}", .{username}, 0);
        defer a.free(avatar);
        // GECOS starts with the full name, as GNOME's user widget shows it.
        const gecos = account.fullName();
        var lock_view = try view.View.init(a, resources, .{
            .wallpaper = if (wallpaper) |path| path.ptr else null,
            .avatar = avatar.ptr,
            .name = if (gecos.len > 0 and std.unicode.utf8ValidateSlice(gecos)) gecos else username,
        });
        errdefer lock_view.deinit();
        const client = try native.Client.acquire(a, io, environ, loop);
        errdefer client.release();
        const manager = client.session_lock orelse return error.SessionLockUnavailable;
        const self = try a.create(Locker);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .io = io, .environ = environ, .loop = loop, .client = client, .view = lock_view, .prompt = .{ .loop = loop, .io = io, .password = password }, .user = username, .authenticator = options.authenticator, .callbacks = callbacks };
        self.bus = dbus_loop.acquire(a, io, environ, loop, .session) catch null;
        const lock = manager.lock();
        self.lock = lock;
        lock.listen(Locker, self, lockEvent);
        self.listener = .{ .callbacks = .{ .added = &outputAdded, .removed = &outputRemoved }, .data = self };
        try client.subscribe(&self.listener);
        client.flush();
        self.clock = loop.timeoutSeconds(1, self, tick);
        std.log.info("lock: requested", .{});
        return self;
    }

    /// Stops drawing the lock screen. A lock still held stays with the
    /// compositor, which keeps the session locked.
    pub fn destroy(self: *Locker) void {
        const a = self.allocator;
        if (self.clock != 0) _ = self.loop.remove(self.clock);
        if (self.report != 0) _ = self.loop.remove(self.report);
        self.prompt.deinit();
        self.client.unsubscribe(&self.listener);
        for (self.screens.items) |screen| screen.destroy();
        self.screens.deinit(a);
        if (self.lock) |lock| lock.listen(native.Client, self.client, abandoned);
        self.client.flush();
        self.client.release();
        if (self.bus) |bus| dbus_loop.release(bus);
        self.view.deinit();
        self.prompt.password.destroy();
        a.free(self.user);
        a.destroy(self);
    }

    fn abandoned(_: *native.Client, _: wl.ext_session_lock_v1, _: wl.ext_session_lock_v1.Event) void {}

    fn outputAdded(data: ?*anyopaque, output: *native.Output) void {
        const self: *Locker = @ptrCast(@alignCast(data));
        const lock = self.lock orelse return;
        const screen = self.allocator.create(Screen) catch return;
        screen.* = .{ .locker = self, .surface = undefined };
        screen.surface = native.Surface.createPixels(output, .{ .namespace = "desktop-lock", .role = .lock, .lock = lock, .interactive = true, .cursor = .arrow, .clear_buffer = false, .fully_opaque = true }, &Screen.paint, screen) catch {
            self.allocator.destroy(screen);
            return;
        };
        screen.surface.input = .{ .symbol = &Screen.symbol, .text = &Screen.text, .button = &Screen.button, .focus = &Screen.focus };
        self.screens.append(self.allocator, screen) catch {
            screen.destroy();
            return;
        };
        screen.surface.show() catch |err| std.log.err("lock surface: {s}", .{@errorName(err)});
    }

    fn outputRemoved(data: ?*anyopaque, output: *native.Output) void {
        const self: *Locker = @ptrCast(@alignCast(data));
        for (self.screens.items, 0..) |screen, index| if (screen.surface.output == output) {
            _ = self.screens.orderedRemove(index);
            screen.destroy();
            return;
        };
    }

    fn lockEvent(self: *Locker, _: wl.ext_session_lock_v1, event: wl.ext_session_lock_v1.Event) void {
        switch (event) {
            .locked => {
                self.locked = true;
                std.log.info("lock: locked", .{});
                self.screenLocked(true);
                self.callbacks.locked(self.callbacks.context);
            },
            // Refused, or another lock replaced this one: never unlock.
            .finished => {
                self.lock = null;
                std.log.info("lock: finished without unlocking", .{});
                self.end();
            },
        }
    }

    /// Reports the end outside Wayland dispatch, so the owner may destroy the locker.
    fn end(self: *Locker) void {
        if (self.ended) return;
        self.ended = true;
        self.report = self.loop.idle(self, deliverEnd);
    }

    fn deliverEnd(self: *Locker) bool {
        self.report = 0;
        self.callbacks.finished(self.callbacks.context, self.unlocked);
        return false;
    }

    fn screenLocked(self: *Locker, locked: bool) void {
        const bus = self.bus orelse return;
        bus.connection.send(.{ .destination = "org.freedesktop.secrets", .path = "/org/freedesktop/secrets", .interface = "org.dotfiles.Desktop.Secrets", .member = "SetScreenLocked", .no_auto_start = true }, .{locked}) catch {};
    }

    pub fn render(self: *Locker) void {
        for (self.screens.items) |screen| screen.surface.redraw();
    }

    pub fn verify(self: *Locker) bool {
        const password = self.prompt.password;
        const success = self.authenticator(self.user.ptr, password.valueZ().ptr);
        if (success) unlockSecrets(self.allocator, self.io, self.environ, password.value());
        return success;
    }

    pub fn acceptAuth(self: *Locker) bool {
        return self.locked and self.lock != null;
    }

    pub fn authenticated(self: *Locker) void {
        self.lock.?.unlock_and_destroy();
        self.lock = null;
        self.client.flush();
        self.unlocked = true;
        std.log.info("lock: unlocked", .{});
        self.screenLocked(false);
        for (self.screens.items) |screen| screen.destroy();
        self.screens.clearRetainingCapacity();
        self.end();
    }

    fn key(self: *Locker, surface: *native.Surface, symbol: u32, pressed: bool) bool {
        for (self.client.seats.items) |seat| if (seat.keyboard_focus == surface) self.prompt.setCapsLock(seat.xkb.capsLock());
        if (!pressed or !self.locked) return true;
        // Modifiers alone, including Caps Lock, neither reveal nor edit the prompt.
        if (symbol >= 0xffe1 and symbol <= 0xffee) return true;
        self.last_activity = std.Io.Clock.awake.now(self.io).toMicroseconds();
        const enter = symbol == 0xff0d or symbol == 0xff8d;
        if (self.stage == .clock) {
            // Like GNOME, any key raises the prompt and a printable one starts the password.
            self.stage = .prompt;
            self.render();
            return enter or symbol == 0xff1b or symbol == 0xff08;
        }
        if (enter) {
            self.prompt.authenticate();
        } else if (symbol == 0xff1b) {
            self.showClock();
        } else if (symbol == 0xff08) {
            self.prompt.backspace();
        } else return false;
        return true;
    }

    fn click(self: *Locker, screen: *Screen, x: f64, y: f64) void {
        if (self.prompt.busy or !self.locked or self.prompt.done) return;
        self.last_activity = std.Io.Clock.awake.now(self.io).toMicroseconds();
        if (self.stage == .clock) {
            self.stage = .prompt;
            self.render();
            return;
        }
        const layout = view.Layout.compute(@floatFromInt(screen.surface.width), @floatFromInt(screen.surface.height));
        if (layout.back.contains(x, y)) self.showClock();
    }

    fn showClock(self: *Locker) void {
        // The worker thread owns the password while authentication runs.
        if (self.prompt.busy) return;
        self.prompt.reset();
        self.stage = .clock;
        self.render();
    }

    /// Once a second: advance the clock and retire an unattended prompt.
    fn tick(self: *Locker) bool {
        if (self.stage == .prompt and !self.prompt.busy and std.Io.Clock.awake.now(self.io).toMicroseconds() - self.last_activity > prompt_timeout_us) {
            _ = self.view.tick();
            self.showClock();
        } else if (self.view.tick() and self.stage == .clock) self.render();
        return true;
    }

    fn frame(self: *const Locker) view.Frame {
        return .{
            .stage = self.stage,
            .status = self.prompt.status(),
            .typed = self.prompt.typed,
            .caps_lock = self.prompt.caps_lock,
            .spin = login.spinPhase(self.io),
        };
    }
};
