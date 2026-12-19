//! The desktop-zig executable: the compositor and the shell on it run in one process; other verbs are helpers or forward to that shell.
const std = @import("std");
const linux = std.os.linux;
const panel = @import("desktop-panel.zig");
const notifications = @import("desktop-notifications.zig");
const osd = @import("desktop-osd.zig");
const overview = @import("desktop-overview.zig");
const settings = @import("desktop-settings.zig");
const window = @import("desktop-window.zig");
const compositor = @import("desktop-compositor.zig");
const idle = @import("desktop-idle.zig");
const device_service = @import("desktop-devices.zig");
const dbus = @import("dbus");
const shell_name = "org.dotfiles.Desktop";
const shell_path = "/org/dotfiles/Desktop";
const shell_xml = "<node><interface name='" ++ shell_name ++ "'><method name='Command'><arg type='as' direction='in'/></method></interface></node>";

pub const Session = struct {
    pub const shared_key = "desktop-session";
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    resources: *Resources,
    bus: *dbus.Source,
    devices: ?*device_service.Service = null,
    device_subscription: device_service.Subscriber = undefined,
    device_subscribed: bool = false,
    panels: ?*panel.Service = null,
    notices: ?*notifications.Service = null,
    desktop_portal: ?*portal.Service = null,
    inactivity: ?*idle.Service = null,
    critical: ?*battery.critical.Guard = null,
    media: osd.Server,
    activities: overview.State = .{ .wallpaper = "" },
    screenshots: screenshot.Service,
    dialogs: settings.Service,
    emoji_picker: ?*emoji.Picker = null,
    data: collectors.Service = undefined,
    data_started: bool = false,
    image: ?[]u8 = null,
    timer: u32 = 0,
    serving: bool = false,
    stopping: bool = false,

    fn start(self: *Session, args: []const []const u8) !void {
        if (self.stopping) return error.SessionStopping;
        if (self.serving) return error.AlreadyRunning;
        if (args.len != 1) return error.InvalidSessionArguments;
        if (linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0) != 0) return error.PrctlFailed;
        self.image = try self.allocator.dupe(u8, args[0]);
        self.activities.wallpaper = self.image.?;
        const desk = self.loop.getShared(compositor.Desk, compositor.Desk.key) orelse return error.NoCompositorInProcess;
        if (!desk.setWallpaper(self.image.?)) return error.InvalidImage;
        self.devices = try device_service.Service.create(self.allocator, self.io, self.environ, self.loop);
        self.dialogs.devices = self.devices;
        self.notices = try notifications.Service.create(self.allocator, self.io, self.environ, self.loop, self.resources);
        self.panels = try panel.Service.create(self.allocator, self.io, self.environ, self.loop, self.resources, self.devices.?, self.notices, .{ .context = self, .call = mainloop.erase(refreshUsage) });
        try self.media.start(self.devices.?.audio_service);
        self.inactivity = try idle.Service.create(self.allocator, self.io, self.environ, self.loop, self.resources, self.image.?);
        self.desktop_portal = portal.Service.create(self.allocator, self.io, self.environ, self.loop, self.resources, self.bus.connection, self.inactivity) catch |err| blk: {
            std.log.warn("portal: {s}", .{@errorName(err)});
            break :blk null;
        };
        self.data = .{ .allocator = self.allocator, .io = self.io, .environ = self.environ, .loop = self.loop, .resources = self.resources, .devices = self.devices.?, .panel = self.panels.? };
        self.data.start();
        self.data_started = true;
        self.critical = battery.critical.Guard.create(self.allocator, self.io, self.environ, self.loop) catch |err| blk: {
            std.log.warn("critical battery: {s}; will retry", .{@errorName(err)});
            break :blk null;
        };
        self.device_subscription = .{ .context = self, .changed = mainloop.erase(devicesChanged) };
        self.devices.?.subscribe(&self.device_subscription);
        self.device_subscribed = true;
        devicesChanged(self, self.devices.?, .audio);
        self.serving = true;
        self.timer = self.loop.timeout(5 * 1000, self, maintain);
    }

    fn devicesChanged(self: *Session, source: *device_service.Service, event: device_service.Event) void {
        if (event == .battery) if (self.critical) |guard| guard.update(source.battery_state);
        if (event != .audio) return;
        const inactivity = self.inactivity orelse return;
        const audio_service = source.audio_service orelse return inactivity.setAudioInhibited(false);
        inactivity.setAudioInhibited(audio_service.activeRecording());
    }

    fn maintain(self: *Session) bool {
        self.dialogs.reap();
        if (self.critical == null) if (battery.critical.Guard.create(self.allocator, self.io, self.environ, self.loop)) |guard| {
            self.critical = guard;
            guard.update(self.devices.?.battery_state);
        } else |_| {};
        return true;
    }

    pub fn openOverview(self: *Session) void {
        overview.activate(self.allocator, self.io, self.environ, self.loop, self.resources, &self.activities);
    }
    pub fn openOverviewCorner(self: *Session) void {
        overview.activateCorner(self.allocator, self.io, self.environ, self.loop, self.resources, &self.activities);
    }
    pub fn lockScreen(self: *Session) void {
        if (self.inactivity) |service| service.lockScreen();
    }
    pub fn startScreenshot(self: *Session) void {
        self.screenshots.start();
    }
    pub fn toggleEmoji(self: *Session) !void {
        if (self.emoji_picker == null) self.emoji_picker = try emoji.Picker.create(self.allocator, self.io, self.environ, self.loop, self.resources);
        try self.emoji_picker.?.toggle();
    }
    pub fn showSettings(self: *Session, page: settings.Mode) !void {
        try self.dialogs.show(page);
    }
    pub fn enqueueMedia(self: *Session, kind: osd.Kind, delta: i16) !void {
        if (!self.media.enqueue(.{ .kind = kind, .delta = delta })) return error.QueueFull;
    }

    pub fn PostArgs(comptime method: anytype) type {
        const P = @typeInfo(@TypeOf(@field(Session, @tagName(method)))).@"fn".param_types[1..];
        return switch (P.len) {
            0 => @TypeOf(.{}),
            1 => struct { P[0].? },
            2 => struct { P[0].?, P[1].? },
            else => @compileError("Session.post: too many arguments"),
        };
    }

    pub fn post(loop: *mainloop.MainLoop, comptime method: anytype, args: PostArgs(method)) void {
        const name = @tagName(method);
        const Posted = struct {
            loop: *mainloop.MainLoop,
            args: PostArgs(method),
            fn run(self: *@This()) bool {
                defer self.loop.allocator.destroy(self);
                const session = self.loop.getShared(Session, Session.shared_key) orelse return false;
                if (session.stopping or !session.serving) return false;
                const result = @call(.auto, @field(Session, name), .{session} ++ self.args);
                if (@typeInfo(@TypeOf(result)) == .error_union) result catch |err| {
                    std.log.err("{s}: {s}", .{ name, @errorName(err) });
                    notifications.send(session.allocator, session.io, session.environ, session.loop, .{ .app = "Desktop", .icon = "dialog-error-symbolic", .summary = "Desktop command failed", .body = @errorName(err) });
                };
                return false;
            }
        };
        const posted = loop.allocator.create(Posted) catch return;
        posted.* = .{ .loop = loop, .args = args };
        _ = loop.idle(posted, Posted.run);
    }

    fn deinit(self: *Session) void {
        self.stopping = true;
        self.loop.cancel(&self.timer);
        if (self.device_subscribed) self.devices.?.unsubscribe(&self.device_subscription);
        self.device_subscribed = false;
        if (self.critical) |guard| guard.destroy();
        if (self.desktop_portal) |service| service.destroy();
        if (self.inactivity) |inactivity| inactivity.destroy();
        if (self.data_started) self.data.deinit();
        self.dialogs.deinit();
        self.screenshots.deinit();
        if (self.emoji_picker) |picker| picker.destroy();
        overview.deinit(&self.activities);
        self.media.deinit();
        if (self.panels) |panels| panels.destroy();
        if (self.devices) |devices| devices.destroy();
        if (self.notices) |notices| notices.destroy();
        while (self.loop.iteration(false)) {}
        if (self.image) |image| self.allocator.free(image);
    }
};
fn refreshUsage(session: *Session, kind: []const u8) void {
    if (session.serving and !session.stopping) session.data.refresh(kind);
}
fn quit(running: *bool) bool {
    running.* = false;
    return true;
}
fn command(self: *Session, message: *const dbus.Message) void {
    const connection = self.bus.connection;
    const args = message.read(struct { []const []const u8 }) catch return connection.replyError(message, "org.freedesktop.DBus.Error.InvalidArgs", "Expected (as)") catch {};
    dispatch(self, args[0]) catch |err| return connection.replyError(message, shell_name ++ ".Error.Failed", @errorName(err)) catch {};
    connection.reply(message, .{}) catch {};
}
fn forward(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, args: []const []const u8) error{ NoSessionBus, SessionNotRunning }!void {
    const connection = dbus.Connection.open(allocator, io, environ, .session) catch return error.NoSessionBus;
    defer connection.close();
    const result = connection.callBlockingRaw(.{ .destination = shell_name, .path = shell_path, .interface = shell_name, .member = "Command", .no_auto_start = true }, .{args}, 120000) catch return error.NoSessionBus;
    defer result.deinit();
    const reply = result.message();
    if (reply.kind != .@"error") return;
    const error_name = reply.error_name orelse "";
    if (std.mem.eql(u8, error_name, "org.freedesktop.DBus.Error.ServiceUnknown") or std.mem.eql(u8, error_name, "org.freedesktop.DBus.Error.NameHasNoOwner")) return error.SessionNotRunning;
    std.debug.print("desktop-zig: {s}\n", .{reply.errorText()});
    std.process.exit(1);
}
fn dispatch(self: *Session, args: []const []const u8) !void {
    if (self.stopping) return error.SessionStopping;
    if (args.len == 0) return error.ExpectedCommand;
    if (!self.serving) return error.SessionNotRunning;
    if (args.len == 1 and std.mem.eql(u8, args[0], "ping")) return;
    if (args.len == 1 and std.mem.eql(u8, args[0], "overview")) return self.openOverview();
    if (args.len >= 1 and args.len <= 2 and std.mem.eql(u8, args[0], "settings")) {
        const page: settings.Mode = if (args.len == 1) .network else std.meta.stringToEnum(settings.Mode, args[1]) orelse return error.InvalidCommand;
        return self.showSettings(page);
    }
    return error.InvalidCommand;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const environ = init.environ_map;
    var resources: Resources = .init(allocator, io, environ);
    defer resources.deinit();
    var main_loop: mainloop.MainLoop = .init(allocator, io);
    defer main_loop.deinit();
    const loop = &main_loop;
    try paths.setupDataDirs(environ, allocator);
    const arguments = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arguments);
    var handle: ?*compositor.Handle = null;
    defer {
        if (handle) |started| started.stop();
        while (loop.iteration(false)) {}
        @import("desktop-switcher.zig").deinit(loop);
        window.deinit(loop);
    }
    const verb: []const u8 = if (args.len >= 2) args[1] else "";
    const notify_socket: ?[]const u8 = if (std.mem.eql(u8, verb, "compositor")) blk: {
        const value = environ.get("NOTIFY_SOCKET") orelse break :blk null;
        const copy = try arguments.dupe(u8, value);
        _ = environ.swapRemove("NOTIFY_SOCKET");
        break :blk copy;
    } else null;
    if (std.mem.eql(u8, verb, "compositor")) handle = try compositor.Handle.start(allocator, io, environ, loop, &resources, .session);
    const name = std.fs.path.basename(args[0]);
    if (std.mem.eql(u8, name, "desktop-askpass")) return helperStatus(try runAskpass(init, environ, loop, &resources, args));
    if (std.mem.eql(u8, name, "xdg-open")) return helperStatus(try runOpen(allocator, io, environ, loop, &resources, args[1..]));
    if (std.mem.eql(u8, name, "wl-copy")) return helperStatus(try @import("desktop-clipboard.zig").runCopy(allocator, io, environ, loop, args[1..]));
    if (std.mem.eql(u8, name, "wl-paste")) return helperStatus(try @import("desktop-clipboard.zig").runPaste(allocator, io, environ, loop, args[1..]));
    if (args.len < 2 or std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("Usage: desktop-zig compositor WALLPAPER\n       desktop-zig dm | greeter [FD]\n       desktop-zig overview | settings [sound|network|power] | ping\n       desktop-zig secrets | secrets-login\n       desktop-zig power [ARGS...]\n", .{});
        if (args.len < 2) return error.ExpectedCommand;
        return;
    }
    if (std.mem.eql(u8, args[1], "dm")) {
        if (args.len != 2) return error.InvalidDmArguments;
        return @import("desktop-dm.zig").run(allocator, io, environ);
    }
    if (std.mem.eql(u8, args[1], "greeter")) {
        if (args.len > 3) return error.InvalidGreeterArguments;
        const dm_fd: i32 = if (args.len == 3) std.fmt.parseInt(i32, args[2], 10) catch return error.InvalidGreeterArguments else -1;
        return @import("desktop-greeter.zig").run(allocator, io, environ, loop, &resources, dm_fd);
    }
    if (std.mem.eql(u8, args[1], "secrets")) {
        if (args.len != 2) return error.InvalidSecretsArguments;
        return @import("desktop-secrets.zig").run(allocator, io, environ, loop, &resources);
    }
    if (std.mem.eql(u8, args[1], "secrets-login")) {
        if (args.len != 2) return error.InvalidSecretsArguments;
        if (linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0) != 0) return error.PrctlFailed;
        var password: [4097]u8 = undefined;
        defer std.crypto.secureZero(u8, &password);
        var length: usize = 0;
        while (length < password.len) {
            var buffers = [_][]u8{password[length..]};
            length += std.Io.File.stdin().readStreaming(io, &buffers) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return error.ReadPassword,
            };
        }
        if (length == 0 or length > 4096) return error.InvalidPassword;
        return @import("desktop-secrets.zig").loginUnlock(allocator, io, environ, password[0..length]);
    }
    if (std.mem.eql(u8, args[1], "power")) return @import("desktop-power.zig").runArgs(init, args[1..]);
    if (handle == null) return forward(allocator, io, environ, args[1..]);
    const bus = dbus.acquire(allocator, io, environ, loop, .session) catch return error.NoSessionBus;
    defer dbus.release(bus);
    if ((bus.connection.requestName(shell_name, 4) catch return error.NoSessionBus) != 1) return error.AlreadyRunning;
    var introspection = try dbus.Introspection.parse(allocator, shell_xml);
    defer introspection.deinit();
    var session = Session{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = &resources, .bus = bus, .media = .init(allocator, io, environ, loop), .screenshots = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = &resources }, .dialogs = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = &resources } };
    defer session.deinit();
    const exported = try bus.connection.exportObject(shell_path, &introspection.interfaces[0], mainloop.erase(command), null, &session);
    defer bus.connection.unregister(exported);
    try loop.setShared(Session.shared_key, &session);
    defer loop.removeShared(Session.shared_key);
    var running = true;
    const term = loop.signal(.TERM, &running, quit);
    const interrupt = loop.signal(.INT, &running, quit);
    defer _ = loop.remove(term);
    defer _ = loop.remove(interrupt);
    try session.start(args[2..]);
    if (notify_socket) |socket_path| try announceSession(allocator, environ, bus.connection, socket_path);
    const notices = session.notices.?;
    while (running and !bus.connection.closed and !notices.name_lost) _ = loop.iteration(true);
    if (notices.name_lost) return error.NotificationNameUnavailable;
    if (running) return error.SessionBusDisconnected;
}
const session_variables = [_][]const u8{ "WAYLAND_DISPLAY", "XDG_CURRENT_DESKTOP", "XDG_SESSION_DESKTOP", "XDG_SESSION_TYPE", "PATH", "DISPLAY", "XCURSOR_THEME", "XCURSOR_SIZE", "EDITOR", "NEOVIDE_FORK" };

fn announceSession(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map, connection: *dbus.Connection, socket_path: []const u8) !void {
    var unset: std.ArrayList([]const u8) = .empty;
    defer unset.deinit(allocator);
    var assignments: std.ArrayList([]const u8) = .empty;
    defer {
        for (assignments.items) |assignment| allocator.free(assignment);
        assignments.deinit(allocator);
    }
    try unset.ensureTotalCapacity(allocator, session_variables.len);
    try assignments.ensureTotalCapacity(allocator, session_variables.len);
    for (session_variables) |name| if (environ.get(name)) |value| {
        assignments.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s}={s}", .{ name, value }));
    } else unset.appendAssumeCapacity(name);
    const reply = connection.callBlocking(.{ .destination = "org.freedesktop.systemd1", .path = "/org/freedesktop/systemd1", .interface = "org.freedesktop.systemd1.Manager", .member = "UnsetAndSetEnvironment" }, .{ @as([]const []const u8, unset.items), @as([]const []const u8, assignments.items) }, 10000) catch return error.SessionEnvironmentFailed;
    reply.deinit();
    try notifyReady(connection.io, socket_path);
}

fn notifyReady(io: std.Io, socket_path: []const u8) !void {
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    if (socket_path.len == 0 or socket_path.len >= address.path.len) return error.InvalidNotifySocket;
    @memcpy(address.path[0..socket_path.len], socket_path);
    if (address.path[0] == '@') address.path[0] = 0;
    const opened = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(opened) != .SUCCESS) return error.NotifyFailed;
    const fd: i32 = @intCast(opened);
    defer std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, io);
    const message = "READY=1";
    const length: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + socket_path.len);
    if (linux.errno(linux.sendto(fd, message, message.len, 0, @ptrCast(&address), length)) != .SUCCESS) return error.NotifyFailed;
}
fn runOpen(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, args: []const [:0]const u8) !u8 {
    if (args.len != 1 or args[0].len == 0) return 1;
    const target: []const u8 = args[0];
    const is_uri = std.mem.indexOfScalar(u8, target, ':') != null and target[0] != '/' and target[0] != '.';
    var real_path: ?[:0]u8 = null;
    defer if (real_path) |path| allocator.free(path);
    var file_uri: ?[]u8 = null;
    defer if (file_uri) |owned| allocator.free(owned);
    const uri = if (is_uri) target else blk: {
        real_path = std.Io.Dir.cwd().realPathFileAlloc(io, target, allocator) catch if (target[0] == '/') null else return 1;
        file_uri = @import("desktop-paths.zig").fileUri(allocator, real_path orelse target) catch return 1;
        break :blk file_uri.?;
    };
    const State = struct {
        done: bool = false,
        ok: bool = false,
        fn finished(self: *@This(), ok: bool) void {
            self.ok = ok;
            self.done = true;
        }
    };
    var state: State = .{};
    @import("desktop-appinfo.zig").launchDefaultForUri(environ, allocator, resources, loop, uri, .{}, mainloop.erase(State.finished), &state) catch return 1;
    while (!state.done) _ = loop.iteration(true);
    return if (state.ok) 0 else 1;
}
fn runAskpass(init: std.process.Init, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, args: []const []const u8) !u8 {
    if (linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0) != 0) return 1;
    const text = if (args.len > 1) args[1] else "Enter your SSH passphrase:";
    const hint = environ.get("SSH_ASKPASS_PROMPT");
    const dialog = auth_dialog.Dialog.create(init.gpa, init.io, environ, loop, resources, askpass_view.Mode.fromHint(hint), text, .{}) catch return 1;
    defer dialog.destroy();
    dialog.run();
    return dialog.writeAnswer(init.io, std.Io.File.stdout());
}
fn helperStatus(status: u8) void {
    if (status != 0) std.process.exit(status);
}

const mainloop = @import("desktop-loop");
const paths = @import("desktop-paths.zig");
const portal = @import("desktop-portal.zig");
const battery = @import("desktop-battery.zig");
const askpass_view = @import("desktop-askpass-view.zig");
const screenshot = @import("desktop-screenshot.zig");
const emoji = @import("desktop-emoji.zig");
const Resources = @import("desktop-resources.zig").Resources;
const auth_dialog = @import("desktop-auth-dialog.zig");

const collectors = struct {
    const data = @import("desktop-panel-data.zig");
    const devices = @import("desktop-devices.zig");
    const kinds = [_][]const u8{ "monitors", "disk", "codex", "claude", "antigravity" };
    const intervals = [_]u32{ 1, 10, 240, 240, 240 };

    pub const Service = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        loop: *mainloop.MainLoop,
        resources: *Resources,
        panel: *panel.Service,
        sources: [kinds.len]Source = undefined,
        timer: u32 = 0,
        dead: bool = false,
        revision: u64 = 0,
        devices: *devices.Service,
        subscription: devices.Subscriber = undefined,
        battery_alerts: battery.Alerts = .{},

        pub fn start(self: *Service) void {
            for (&self.sources, 0..) |*source, i| source.* = .{ .owner = self, .index = i };
            self.subscription = .{ .context = self, .changed = mainloop.erase(deviceChanged) };
            self.devices.subscribe(&self.subscription);
            _ = tick(self);
            self.timer = self.loop.timeout(500, self, tick);
        }

        pub fn refresh(self: *Service, kind: []const u8) void {
            if (self.dead) return;
            for (&self.sources, kinds) |*source, name| if (std.mem.eql(u8, kind, name)) {
                source.remaining = 0;
                if (!source.busy) source.launch();
            };
        }

        fn publishStatus(self: *Service) void {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            var update: data.Update = .{ .items = &.{} };
            if (self.devices.network_service) |service| data.addNetwork(alloc, &update, &service.state) catch return;
            data.addAudio(alloc, &update, if (self.devices.audio_service) |service| service.state(.output) else null, if (self.devices.audio_service) |service| service.state(.input) else null) catch return;
            data.addBattery(alloc, &update, self.devices.battery_state) catch return;
            self.panel.update("status", update);
        }

        fn tick(self: *Service) bool {
            const revision = self.panel.revision;
            if (revision != self.revision) self.publishStatus();
            for (&self.sources, kinds) |*source, kind| {
                if (revision != self.revision) source.publish(kind);
                if (source.remaining > 0) source.remaining -= 1;
                if (source.remaining == 0 and !source.busy) source.launch();
            }
            self.revision = revision;
            return true;
        }

        fn deviceChanged(self: *Service, service: *devices.Service, event: devices.Event) void {
            if (self.dead) return;
            if (event == .battery) if (self.battery_alerts.update(service.battery_state)) |level| battery.notifyWarning(self.allocator, self.io, self.environ, self.loop, level);
            self.publishStatus();
        }
        pub fn deinit(self: *Service) void {
            self.dead = true;
            self.devices.unsubscribe(&self.subscription);
            self.loop.cancel(&self.timer);
            for (&self.sources) |*source| {
                while (source.busy) _ = self.loop.iteration(true);
                if (source.cached) |*cached| cached.arena.deinit();
            }
        }
    };
    const Source = struct {
        owner: *Service,
        index: usize,
        remaining: u32 = 0,
        busy: bool = false,
        usage_error: []const u8 = "",
        cached: ?Output = null,
        monitor: ?data.Monitor = null,

        fn publish(self: *Source, kind: []const u8) void {
            const placeholder = [_]data.Item{.{ .icon = data.usageIcon(kind), .text = "—" }};
            var update = if (self.cached) |cached| cached.value else if (self.usage_error.len != 0) data.Update{ .items = &placeholder } else return;
            if (self.usage_error.len != 0) {
                update.tooltip = self.usage_error;
                update.@"error" = self.usage_error;
            }
            self.owner.panel.update(kind, update);
        }
        fn launch(self: *Source) void {
            self.busy = true;
            self.remaining = intervals[self.index];
            self.owner.loop.background(self, work, done);
        }

        fn work(self: *Source) ?Output {
            var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
            const alloc = arena.allocator();
            const result = blk: {
                if (self.index == 0) {
                    if (self.monitor == null) self.monitor = data.Monitor.init(alloc, self.owner.io) catch break :blk null;
                    break :blk self.monitor.?.sample(alloc, self.owner.io) catch null;
                }
                break :blk data.sample(alloc, self.owner.io, self.owner.environ, self.owner.resources.localZone(), kinds[self.index]) catch null;
            };
            if (result) |value| return .{ .arena = arena, .value = value };
            arena.deinit();
            return null;
        }

        fn done(self: *Source, output: ?Output) void {
            self.busy = false;
            const kind = kinds[self.index];
            if (output) |out| {
                if (self.cached) |*old| old.arena.deinit();
                self.cached = out;
                self.usage_error = "";
            } else if (data.isUsage(kind)) {
                self.usage_error = "Usage refresh failed";
            }
            if (!self.owner.dead and (output != null or self.usage_error.len != 0)) self.publish(kind);
        }
    };
    const Output = struct { arena: std.heap.ArenaAllocator, value: data.Update };
};
