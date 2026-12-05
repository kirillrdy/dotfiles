//! Native idle locking and logind suspend coordination. All callbacks run on the MainLoop.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const linux = std.os.linux;
const Desk = @import("desktop-compositor.zig").Desk;
const mainloop = @import("desktop-loop");
const dbus = @import("dbus");
const dbus_loop = @import("desktop-dbus-loop.zig");
const login_name = "org.freedesktop.login1";
const login_path = "/org/freedesktop/login1";
const login_interface = "org.freedesktop.login1.Manager";
const screensaver_name = "org.freedesktop.ScreenSaver";
const screensaver_paths = [_][]const u8{ "/org/freedesktop/ScreenSaver", "/ScreenSaver" };
const screensaver_xml =
    "<node><interface name=\"org.freedesktop.ScreenSaver\">" ++
    "<method name=\"Inhibit\"><arg type=\"s\" name=\"application_name\" direction=\"in\"/><arg type=\"s\" name=\"reason_for_inhibit\" direction=\"in\"/><arg type=\"u\" name=\"cookie\" direction=\"out\"/></method>" ++
    "<method name=\"UnInhibit\"><arg type=\"u\" name=\"cookie\" direction=\"in\"/></method>" ++
    "<method name=\"SimulateUserActivity\"/>" ++
    "</interface></node>";
const screen_lock = @import("desktop-lock.zig");
const Resources = @import("desktop-resources.zig").Resources;

pub const Options = struct {
    timeout_ms: u32 = 10 * 60 * 1000,
    /// PAM in the session; fixtures substitute their own.
    authenticator: screen_lock.Authenticator = @import("desktop-lock-auth.zig").authenticate,
    session_inhibit: bool = false,
    /// Shown blurred behind the lock screen, as GNOME does.
    wallpaper: ?[:0]const u8 = null,
};
const ScreenSaverInhibitor = struct {
    cookie: u32,
    sender: [:0]u8,
};

// An epoch prevents replies from a previous logind owner from changing current state.
const Call = struct {
    service: *Service,
    epoch: u64,
    sleep_serial: u64,
    /// The connection carrying the call and its serial, so a disconnect can cancel it.
    source: ?*dbus_loop.Source = null,
    serial: u32 = 0,
    fn create(self: *Service) *Call {
        const call = self.allocator.create(Call) catch @panic("out of memory");
        self.refs += 1;
        call.* = .{ .service = self, .epoch = self.epoch, .sleep_serial = self.sleep_serial };
        return call;
    }
    fn current(self: *Call) bool {
        return !self.service.stopped and self.epoch == self.service.epoch;
    }
    fn deinit(self: *Call) void {
        const service = self.service;
        service.allocator.destroy(self);
        service.unref();
    }
};

pub const Service = struct {
    allocator: std.mem.Allocator,
    timeout_ms: u32,
    resources: *Resources,
    authenticator: screen_lock.Authenticator,
    wallpaper: ?[:0]u8 = null,
    session_inhibit: bool = false,
    refs: usize = 1,
    stopped: bool = false,
    timer: u32 = 0,
    /// The compositor in this process, which reports idleness.
    desk: ?*Desk = null,
    desk_listener: Desk.Listener = undefined,
    /// Whether the desk has this service's idle timeout, and the idleness it last reported.
    watching: bool = false,
    idle: bool = false,
    bus: ?*dbus_loop.Source = null,
    login_watch: ?*dbus.NameWatcher = null,
    sleep_signal: u32 = 0,
    owner: ?[:0]u8 = null,
    epoch: u64 = 0,
    sleep_serial: u64 = 0,
    sleeping: bool = false,
    inhibitor: c_int = -1,
    inhibit_pending: bool = false,
    session_bus: ?*dbus_loop.Source = null,
    /// Calls awaiting replies; each holds a reference on the service.
    calls: std.ArrayList(*Call) = .empty,
    screensaver_introspection: ?dbus.Introspection = null,
    screensaver_regs: [screensaver_paths.len]u32 = @splat(0),
    name_signal: u32 = 0,
    screensaver_inhibitors: std.ArrayList(ScreenSaverInhibitor) = .empty,
    screensaver_serial: u32 = 0,
    audio_inhibited: bool = false,
    portal_inhibited: bool = false,
    last_inhibited: bool = false,
    cancel: *mainloop.Cancellable,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    /// The lock screen while it is up, and whether the compositor has confirmed it.
    locker: ?*screen_lock.Locker = null,
    lock_ready: bool = false,

    pub fn create(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources, options: Options) !*Service {
        const desk = loop.getShared(Desk, Desk.key) orelse return error.NoCompositorInProcess;
        const wallpaper = if (options.wallpaper) |value| try a.dupeSentinel(u8, value, 0) else null;
        errdefer if (wallpaper) |value| a.free(value);
        const self = try a.create(Service);
        self.* = .{ .allocator = a, .io = io, .environ = environ, .loop = loop, .timeout_ms = options.timeout_ms, .resources = resources, .authenticator = options.authenticator, .wallpaper = wallpaper, .session_inhibit = options.session_inhibit, .cancel = mainloop.Cancellable.create(loop) };
        self.connectDesk(desk);
        self.connectBus();
        self.connectSessionBus();
        self.timer = loop.timeoutSeconds(5, self, maintain);
        return self;
    }
    pub fn destroy(self: *Service) void {
        self.stopped = true;
        if (self.timer != 0) _ = self.loop.remove(self.timer);
        self.disconnectDesk();
        self.disconnectBus();
        self.disconnectSessionBus();
        // The lock screen goes with the session's compositor.
        if (self.locker) |locker| locker.destroy();
        self.locker = null;
        self.cancel.cancel();
        self.unref();
    }
    fn unref(self: *Service) void {
        self.refs -= 1;
        if (self.refs == 0) {
            self.cancel.unref();
            self.screensaver_inhibitors.deinit(self.allocator);
            self.calls.deinit(self.allocator);
            if (self.wallpaper) |value| self.allocator.free(value);
            self.allocator.destroy(self);
        }
    }
    fn maintain(self: *Service) bool {
        if (self.bus) |bus| if (bus.connection.closed) self.disconnectBus();
        if (self.bus == null) self.connectBus();
        if (self.session_inhibit) {
            if (self.session_bus) |bus| if (bus.connection.closed) self.disconnectSessionBus();
            if (self.session_bus == null) self.connectSessionBus();
        }
        self.acquire();
        if (self.sleeping or self.allIdle()) self.lockScreen();
        return true;
    }
    pub fn setAudioInhibited(self: *Service, active: bool) void {
        if (self.stopped or self.audio_inhibited == active) return;
        self.audio_inhibited = active;
        self.syncInhibition();
    }
    pub fn setPortalInhibited(self: *Service, active: bool) void {
        if (self.stopped or self.portal_inhibited == active) return;
        self.portal_inhibited = active;
        self.syncInhibition();
    }
    pub fn idleInhibited(self: *const Service) bool {
        return self.audio_inhibited or self.portal_inhibited or self.screensaver_inhibitors.items.len > 0;
    }
    /// Watches for idleness through the compositor in this process, unless inhibited.
    fn watchIdle(self: *Service) void {
        const desk = self.desk orelse return;
        if (self.stopped or self.idleInhibited()) return;
        self.watching = true;
        self.idle = false;
        desk.setIdleTimeout(self.timeout_ms);
    }
    fn unwatchIdle(self: *Service) void {
        const desk = self.desk orelse return;
        self.watching = false;
        self.idle = false;
        desk.setIdleTimeout(null);
    }
    fn syncInhibition(self: *Service) void {
        if (self.stopped) return;
        const active = self.idleInhibited();
        if (active == self.last_inhibited) return;
        self.last_inhibited = active;
        if (active) self.unwatchIdle() else self.watchIdle();
    }
    fn resetIdleTimer(self: *Service) void {
        if (self.stopped or self.idleInhibited()) return;
        self.watchIdle();
    }
    fn allIdle(self: *Service) bool {
        return !self.idleInhibited() and self.watching and self.idle;
    }
    fn connectDesk(self: *Service, desk: *Desk) void {
        self.desk = desk;
        self.desk_listener = .{ .context = self, .changed = &deskChanged };
        desk.subscribe(&self.desk_listener);
        std.log.info("idle: locking after {d} ms without input", .{self.timeout_ms});
        self.watchIdle();
    }
    fn disconnectDesk(self: *Service) void {
        const desk = self.desk orelse return;
        self.unwatchIdle();
        desk.unsubscribe(&self.desk_listener);
        self.desk = null;
    }
    fn deskChanged(context: *anyopaque, state: Desk.State) void {
        const self: *Service = @ptrCast(@alignCast(context));
        if (!self.watching or self.idle == state.idle) return;
        self.idle = state.idle;
        if (self.allIdle()) self.lockScreen();
    }
    fn send(self: *Service, source: *dbus_loop.Source, target: dbus.Connection.Call, args: anytype, handler: dbus.ReplyHandler) bool {
        const call = Call.create(self);
        call.source = source;
        self.calls.ensureUnusedCapacity(self.allocator, 1) catch {
            call.deinit();
            return false;
        };
        call.serial = source.connection.call(target, args, 3000, handler, call) catch {
            call.deinit();
            return false;
        };
        self.calls.appendAssumeCapacity(call);
        return true;
    }
    /// Forgets an answered call; the caller still owns it and must deinit it.
    fn answered(call: *Call) void {
        const calls = &call.service.calls;
        for (calls.items, 0..) |item, i| if (item == call) {
            _ = calls.swapRemove(i);
            break;
        };
    }
    fn cancelCalls(self: *Service, source: *dbus_loop.Source) void {
        var i: usize = 0;
        while (i < self.calls.items.len) {
            const call = self.calls.items[i];
            if (call.source != source) {
                i += 1;
                continue;
            }
            _ = self.calls.swapRemove(i);
            source.connection.cancel(call.serial);
            call.deinit();
        }
    }
    fn connectBus(self: *Service) void {
        if (self.stopped) return;
        const source = dbus_loop.acquire(self.allocator, self.io, self.environ, self.loop, .system) catch {
            std.log.warn("idle: system bus unavailable; will retry", .{});
            return;
        };
        self.bus = source;
        self.login_watch = dbus.NameWatcher.create(source.connection, login_name, &appeared, &vanished, self) catch {
            self.disconnectBus();
            return;
        };
    }
    fn resetOwner(self: *Service) void {
        self.epoch +%= 1;
        self.release();
        self.inhibit_pending = false;
        self.sleeping = false;
        if (self.sleep_signal != 0) if (self.bus) |bus| bus.connection.unsubscribe(self.sleep_signal);
        self.sleep_signal = 0;
        if (self.owner) |owner| self.allocator.free(owner);
        self.owner = null;
    }
    fn disconnectBus(self: *Service) void {
        if (self.login_watch) |watch| watch.destroy();
        self.login_watch = null;
        self.resetOwner();
        if (self.bus) |bus| {
            self.cancelCalls(bus);
            dbus_loop.release(bus);
        }
        self.bus = null;
    }
    fn appeared(data: ?*anyopaque, owner: []const u8) void {
        const self: *Service = @ptrCast(@alignCast(data));
        self.resetOwner();
        self.owner = self.allocator.dupeSentinel(u8, owner, 0) catch @panic("out of memory");
        const connection = self.bus.?.connection;
        self.sleep_signal = connection.subscribe(self.owner.?, login_interface, "PrepareForSleep", login_path, &prepare, self) catch 0;
        self.acquire();
        _ = self.send(self.bus.?, .{ .destination = self.owner.?, .path = login_path, .interface = "org.freedesktop.DBus.Properties", .member = "Get" }, .{ login_interface, "PreparingForSleep" }, &preparingRead);
    }
    fn vanished(data: ?*anyopaque) void {
        @as(*Service, @ptrCast(@alignCast(data))).resetOwner();
    }
    fn acquire(self: *Service) void {
        if (self.stopped or self.owner == null or self.inhibitor >= 0 or self.inhibit_pending or self.sleeping) return;
        self.inhibit_pending = self.send(self.bus.?, .{ .destination = self.owner.?, .path = login_path, .interface = login_interface, .member = "Inhibit" }, .{ "sleep", "desktop-zig", "Lock the session before sleep", "delay" }, &inhibited);
    }
    fn inhibited(data: ?*anyopaque, reply: dbus.Reply) void {
        const call: *Call = @ptrCast(@alignCast(data));
        Service.answered(call);
        defer call.deinit();
        const self = call.service;
        const message = switch (reply) {
            .ok => |message| message,
            .failed => {
                if (call.current()) {
                    self.inhibit_pending = false;
                    std.log.warn("idle: sleep delay inhibitor unavailable; will retry", .{});
                }
                return;
            },
        };
        if (!call.current()) return;
        self.inhibit_pending = false;
        // The reply owns its descriptor; keep a duplicate.
        if (message.read(struct { dbus.Fd })) |args| {
            const fd = linux.fcntl(args[0].value, linux.F.DUPFD_CLOEXEC, 0);
            if (linux.errno(fd) == .SUCCESS) self.inhibitor = @intCast(fd);
        } else |_| {}
        if (self.inhibitor < 0) {
            std.log.warn("idle: invalid sleep inhibitor fd", .{});
            return;
        }
        if (self.sleeping and self.lock_ready) self.release();
    }
    fn release(self: *Service) void {
        if (self.inhibitor >= 0) _ = linux.close(self.inhibitor);
        self.inhibitor = -1;
    }
    fn preparingRead(data: ?*anyopaque, reply: dbus.Reply) void {
        const call: *Call = @ptrCast(@alignCast(data));
        Service.answered(call);
        defer call.deinit();
        const message = switch (reply) {
            .ok => |message| message,
            .failed => return,
        };
        if (!call.current() or call.sleep_serial != call.service.sleep_serial) return;
        const value = (message.read(struct { dbus.Value }) catch return)[0];
        switch (value) {
            .boolean => |sleeping| call.service.setPreparing(sleeping),
            else => {},
        }
    }
    fn connectSessionBus(self: *Service) void {
        if (!self.session_inhibit or self.stopped) return;
        const source = dbus_loop.acquire(self.allocator, self.io, self.environ, self.loop, .session) catch {
            std.log.warn("idle: session bus unavailable; will retry", .{});
            return;
        };
        self.session_bus = source;
        const connection = source.connection;
        self.screensaver_introspection = dbus.Introspection.parse(self.allocator, screensaver_xml) catch @panic("invalid ScreenSaver XML");
        for (screensaver_paths, 0..) |object_path, i| {
            self.screensaver_regs[i] = connection.exportObject(object_path, &self.screensaver_introspection.?.interfaces[0], &screensaverCall, null, self) catch 0;
            if (self.screensaver_regs[i] == 0) std.log.warn("idle: failed to register ScreenSaver at {s}", .{object_path});
        }
        // Like g_bus_own_name without flags: queue behind any current owner.
        connection.send(.{ .destination = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus", .interface = "org.freedesktop.DBus", .member = "RequestName" }, .{ screensaver_name, @as(u32, 0) }) catch {};
        self.name_signal = connection.subscribe("org.freedesktop.DBus", "org.freedesktop.DBus", "NameOwnerChanged", "/org/freedesktop/DBus", &sessionOwnerChanged, self) catch 0;
    }
    fn disconnectSessionBus(self: *Service) void {
        const source = self.session_bus orelse {
            self.clearScreenSaverInhibitors();
            return;
        };
        const connection = source.connection;
        if (self.name_signal != 0) connection.unsubscribe(self.name_signal);
        self.name_signal = 0;
        connection.send(.{ .destination = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus", .interface = "org.freedesktop.DBus", .member = "ReleaseName" }, .{screensaver_name}) catch {};
        for (&self.screensaver_regs) |*reg| {
            if (reg.* != 0) connection.unregister(reg.*);
            reg.* = 0;
        }
        if (self.screensaver_introspection) |*introspection| introspection.deinit();
        self.screensaver_introspection = null;
        self.clearScreenSaverInhibitors();
        self.cancelCalls(source);
        dbus_loop.release(source);
        self.session_bus = null;
    }
    fn clearScreenSaverInhibitors(self: *Service) void {
        for (self.screensaver_inhibitors.items) |item| self.allocator.free(item.sender);
        self.screensaver_inhibitors.clearRetainingCapacity();
        self.syncInhibition();
    }
    fn hasScreenSaverCookie(self: *const Service, cookie: u32) bool {
        for (self.screensaver_inhibitors.items) |item| if (item.cookie == cookie) return true;
        return false;
    }
    fn senderScreenSaverCount(self: *const Service, sender: []const u8) usize {
        var count: usize = 0;
        for (self.screensaver_inhibitors.items) |item| if (std.mem.eql(u8, item.sender, sender)) {
            count += 1;
        };
        return count;
    }
    fn addScreenSaverInhibitor(self: *Service, sender: []const u8) !u32 {
        if (self.screensaver_inhibitors.items.len >= 256 or self.senderScreenSaverCount(sender) >= 64) return error.TooManyInhibitors;
        var cookie: u32 = 0;
        while (cookie == 0 or self.hasScreenSaverCookie(cookie)) {
            self.screensaver_serial +%= 1;
            if (self.screensaver_serial == 0) self.screensaver_serial = 1;
            cookie = self.screensaver_serial;
        }
        const owned_sender = try self.allocator.dupeSentinel(u8, sender, 0);
        errdefer self.allocator.free(owned_sender);
        try self.screensaver_inhibitors.append(self.allocator, .{ .cookie = cookie, .sender = owned_sender });
        self.syncInhibition();
        return cookie;
    }
    fn removeScreenSaverInhibitor(self: *Service, sender: []const u8, cookie: u32) !void {
        for (self.screensaver_inhibitors.items, 0..) |item, i| if (item.cookie == cookie) {
            if (!std.mem.eql(u8, item.sender, sender)) return error.AccessDenied;
            self.allocator.free(item.sender);
            _ = self.screensaver_inhibitors.swapRemove(i);
            self.syncInhibition();
            return;
        };
        return error.InvalidCookie;
    }
    fn removeScreenSaverSender(self: *Service, sender: []const u8) void {
        var changed = false;
        var i: usize = 0;
        while (i < self.screensaver_inhibitors.items.len) {
            if (std.mem.eql(u8, self.screensaver_inhibitors.items[i].sender, sender)) {
                self.allocator.free(self.screensaver_inhibitors.items[i].sender);
                _ = self.screensaver_inhibitors.swapRemove(i);
                changed = true;
            } else i += 1;
        }
        if (changed) self.syncInhibition();
    }
    fn sessionOwnerChanged(data: ?*anyopaque, message: *const dbus.Message) void {
        const self: *Service = @ptrCast(@alignCast(data));
        const args = message.read(struct { []const u8, []const u8, []const u8 }) catch return;
        if (args[2].len == 0 and std.mem.startsWith(u8, args[0], ":")) self.removeScreenSaverSender(args[0]);
    }
    fn screensaverCall(data: ?*anyopaque, message: *const dbus.Message) void {
        const self: *Service = @ptrCast(@alignCast(data));
        const connection = self.session_bus.?.connection;
        const caller = message.sender orelse "";
        const method = message.member orelse "";
        if (std.mem.eql(u8, method, "Inhibit")) {
            const cookie = self.addScreenSaverInhibitor(caller) catch return connection.replyError(message, "org.freedesktop.DBus.Error.LimitsExceeded", "Too many idle inhibitors") catch {};
            connection.reply(message, .{cookie}) catch {};
        } else if (std.mem.eql(u8, method, "UnInhibit")) {
            const cookie = (message.read(struct { u32 }) catch return)[0];
            self.removeScreenSaverInhibitor(caller, cookie) catch |err| {
                const err_name = if (err == error.AccessDenied) "org.freedesktop.DBus.Error.AccessDenied" else "org.freedesktop.DBus.Error.InvalidArgs";
                return connection.replyError(message, err_name, @errorName(err)) catch {};
            };
            connection.reply(message, .{}) catch {};
        } else if (std.mem.eql(u8, method, "SimulateUserActivity")) {
            self.resetIdleTimer();
            connection.reply(message, .{}) catch {};
        } else {
            connection.replyError(message, "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method") catch {};
        }
    }
    fn prepare(data: ?*anyopaque, message: *const dbus.Message) void {
        const self: *Service = @ptrCast(@alignCast(data));
        self.sleep_serial +%= 1;
        self.setPreparing((message.read(struct { bool }) catch return)[0]);
    }
    fn setPreparing(self: *Service, sleeping: bool) void {
        self.sleeping = sleeping;
        if (sleeping) {
            self.lockScreen();
            if (self.lock_ready) self.release();
        } else self.acquire();
    }
    /// Locks the screen unless it already is, as idleness, suspend or the lock command ask.
    pub fn lockScreen(self: *Service) void {
        if (self.stopped or self.locker != null) return;
        self.lock_ready = false;
        self.locker = screen_lock.Locker.create(self.allocator, self.io, self.environ, self.loop, self.resources, .{ .wallpaper = self.wallpaper, .authenticator = self.authenticator }, .{ .context = self, .locked = &screenLocked, .finished = &lockFinished }) catch |err| {
            std.log.warn("idle: could not lock the screen ({s}); retaining sleep inhibitor", .{@errorName(err)});
            return;
        };
    }
    fn screenLocked(data: ?*anyopaque) void {
        const self: *Service = @ptrCast(@alignCast(data));
        self.lock_ready = true;
        if (self.sleeping) self.release();
    }
    fn lockFinished(data: ?*anyopaque, unlocked: bool) void {
        const self: *Service = @ptrCast(@alignCast(data));
        const locker = self.locker orelse return;
        self.locker = null;
        self.lock_ready = false;
        locker.destroy();
        if (!unlocked) std.log.warn("idle: the lock screen was refused; retaining sleep inhibitor", .{});
        // Unlocked while the system is about to sleep: lock again before it does.
        if (!self.stopped and self.sleeping and unlocked) self.lockScreen();
    }
};

test "ScreenSaver inhibitors track senders and enforce ownership" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const a = std.testing.allocator;
    var service = Service{ .allocator = a, .io = std.testing.io, .environ = environ, .loop = loop, .timeout_ms = 600_000, .resources = undefined, .authenticator = undefined, .session_inhibit = true, .cancel = mainloop.Cancellable.create(loop) };
    defer {
        service.stopped = true;
        service.clearScreenSaverInhibitors();
        service.screensaver_inhibitors.deinit(a);
        service.cancel.unref();
    }
    try std.testing.expect(!service.idleInhibited());
    const first = try service.addScreenSaverInhibitor(":1.10");
    const second = try service.addScreenSaverInhibitor(":1.11");
    try std.testing.expect(first != 0 and second != 0 and first != second);
    try std.testing.expect(service.idleInhibited());
    try std.testing.expectError(error.AccessDenied, service.removeScreenSaverInhibitor(":1.11", first));
    try std.testing.expectError(error.InvalidCookie, service.removeScreenSaverInhibitor(":1.10", 9999));
    try service.removeScreenSaverInhibitor(":1.10", first);
    try std.testing.expect(service.idleInhibited());
    service.removeScreenSaverSender(":1.11");
    try std.testing.expect(!service.idleInhibited());
    service.audio_inhibited = true;
    try std.testing.expect(service.idleInhibited());
    service.audio_inhibited = false;
    try std.testing.expect(!service.idleInhibited());
}
