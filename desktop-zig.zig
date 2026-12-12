//! The desktop-zig executable: the compositor and the shell on it run in one process; other verbs are helpers or forward to that shell.
const std = @import("std");
const linux = std.os.linux;
const panel = @import("desktop-panel.zig");
pub const notifications = @import("desktop-notifications.zig");
pub const osd = @import("desktop-osd.zig");
const overview = @import("desktop-overview.zig");
pub const settings = @import("desktop-settings.zig");
pub const window = @import("desktop-window.zig");
pub const compositor = @import("desktop-compositor.zig");
pub const widgets = @import("desktop-widgets.zig");
pub const idle = @import("desktop-idle.zig");
const device_service = @import("desktop-devices.zig");
pub const dbus = @import("dbus");
const shell_name = "org.dotfiles.Desktop";
const shell_path = "/org/dotfiles/Desktop";
const shell_xml = dbus_loop.commandXml(shell_name);

const Session = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    resources: *Resources,
    /// The shared session connection that owns org.dotfiles.Desktop.
    bus: *dbus_loop.Source,
    devices: ?*device_service.Service = null,
    device_subscription: device_service.Subscriber = undefined,
    device_subscribed: bool = false,
    panels: ?*panel.Service = null,
    notices: ?*notifications.Service = null,
    /// The XDG desktop portal, on the shell's session connection.
    desktop_portal: ?*portal.Service = null,
    inactivity: ?*idle.Service = null,
    /// Hibernates or powers off at a critically low battery.
    critical: ?*battery.critical.Guard = null,
    media: osd.Server,
    activities: overview.State = .{ .wallpaper = "" },
    screenshots: screenshot.Service,
    dialogs: settings.Service,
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
        self.panels = try panel.Service.create(self.allocator, self.io, self.environ, self.loop, self.resources, self.devices.?, self.notices, .{ .context = self, .call = refreshUsage });
        try self.media.start(self.devices.?.audio_service);
        self.inactivity = try idle.Service.create(self.allocator, self.io, self.environ, self.loop, self.resources, .{ .session_inhibit = true, .wallpaper = self.image.? });
        self.desktop_portal = portal.Service.create(self.allocator, self.io, self.environ, self.loop, self.resources, self.bus.connection, self.inactivity) catch |err| blk: {
            std.log.warn("portal: {s}", .{@errorName(err)});
            break :blk null;
        };
        self.data = .{ .allocator = self.allocator, .io = self.io, .environ = self.environ, .loop = self.loop, .resources = self.resources, .devices = self.devices.?, .panel = self.panels.? };
        self.data.start();
        self.data_started = true;
        self.critical = battery.critical.Guard.create(self.allocator, self.io, self.environ, self.loop, .{}) catch |err| blk: {
            std.log.warn("critical battery: {s}; will retry", .{@errorName(err)});
            break :blk null;
        };
        self.device_subscription = .{ .context = self, .changed = &devicesChanged };
        self.devices.?.subscribe(&self.device_subscription);
        self.device_subscribed = true;
        devicesChanged(self, self.devices.?, .audio);
        self.serving = true;
        self.timer = self.loop.timeoutSeconds(5, self, maintain);
    }

    fn devicesChanged(ptr: ?*anyopaque, source: *device_service.Service, event: device_service.Event) void {
        const self: *Session = @ptrCast(@alignCast(ptr));
        if (event == .battery) if (self.critical) |guard| guard.update(source.battery_state);
        if (event != .audio) return;
        const inactivity = self.inactivity orelse return;
        const audio_service = source.audio_service orelse {
            inactivity.setAudioInhibited(false);
            return;
        };
        inactivity.setAudioInhibited(audio_service.activeRecording());
    }

    fn maintain(self: *Session) bool {
        self.dialogs.reap();
        if (self.critical == null) if (battery.critical.Guard.create(self.allocator, self.io, self.environ, self.loop, .{})) |guard| {
            self.critical = guard;
            guard.update(self.devices.?.battery_state);
        } else |_| {};
        return true;
    }

    fn deinit(self: *Session) void {
        self.stopping = true;
        if (self.timer != 0) _ = self.loop.remove(self.timer);
        if (self.device_subscribed) self.devices.?.unsubscribe(&self.device_subscription);
        self.device_subscribed = false;
        if (self.critical) |guard| guard.destroy();
        if (self.desktop_portal) |service| service.destroy();
        if (self.inactivity) |inactivity| inactivity.destroy();
        if (self.data_started) self.data.deinit();
        self.dialogs.deinit();
        self.screenshots.deinit();
        overview.deinit(&self.activities);
        self.media.deinit();
        if (self.panels) |panels| panels.destroy();
        if (self.devices) |devices| devices.destroy();
        if (self.notices) |notices| notices.destroy();
        // Drain cancelled widget reads while their reference-counted states survive.
        while (self.loop.iteration(false)) {}
        if (self.image) |image| self.allocator.free(image);
    }
};
/// Lets usage widgets ask the session's collectors for a fresh reading.
fn refreshUsage(context: *anyopaque, kind: []const u8) void {
    const session: *Session = @ptrCast(@alignCast(context));
    if (session.serving and !session.stopping) session.data.refresh(kind);
}
/// Clears the main loop's `running` flag on SIGTERM/SIGINT.
fn quit(running: *bool) bool {
    running.* = false;
    return true;
}
/// Runs a command forwarded by another `desktop-zig` invocation.
fn command(ptr: ?*anyopaque, message: *const dbus.Message) void {
    const self: *Session = @ptrCast(@alignCast(ptr));
    const connection = self.bus.connection;
    const args = message.read(struct { []const []const u8 }) catch return connection.replyError(message, "org.freedesktop.DBus.Error.InvalidArgs", "Expected (as)") catch {};
    dispatch(self, args[0]) catch |err| return connection.replyError(message, shell_name ++ ".Error.Failed", @errorName(err)) catch {};
    connection.reply(message, .{}) catch {};
}
fn runCommand(context: *anyopaque, action: commands.Action) anyerror!void {
    const self: *Session = @ptrCast(@alignCast(context));
    if (self.stopping) return error.SessionStopping;
    if (!self.serving) return error.SessionNotRunning;
    return perform(self, action);
}
fn forward(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, args: []const []const u8) !void {
    return dbus_loop.forwardCommand(allocator, io, environ, "desktop-zig", shell_name, shell_path, args);
}
/// Runs a command line forwarded by another `desktop-zig` invocation.
fn dispatch(self: *Session, args: []const []const u8) !void {
    if (self.stopping) return error.SessionStopping;
    if (args.len == 0) return error.ExpectedCommand;
    const verb = args[0];
    if (!self.serving) return error.SessionNotRunning;
    if (std.mem.eql(u8, verb, "ping") and args.len == 1) return;
    return perform(self, commands.Action.parse(args) orelse return error.InvalidCommand);
}
fn perform(self: *Session, action: commands.Action) !void {
    switch (action) {
        .overview => overview.activate(self.allocator, self.io, self.environ, self.loop, self.resources, &self.activities),
        .overview_corner => overview.activateCorner(self.allocator, self.io, self.environ, self.loop, self.resources, &self.activities),
        .lock => (self.inactivity orelse return error.SessionNotRunning).lockScreen(),
        .screenshot => self.screenshots.start(),
        .settings => |page| try self.dialogs.show(page),
        .media => |work| if (!self.media.enqueue(work)) return error.QueueFull,
    }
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
    // Consume NOTIFY_SOCKET before starting threads so children never inherit it.
    const notify_socket: ?[]const u8 = if (std.mem.eql(u8, verb, "compositor")) blk: {
        const value = environ.get("NOTIFY_SOCKET") orelse break :blk null;
        const copy = try arguments.dupe(u8, value);
        _ = environ.swapRemove("NOTIFY_SOCKET");
        break :blk copy;
    } else null;
    if (std.mem.eql(u8, verb, "compositor") or std.mem.eql(u8, verb, "compositor-only")) {
        handle = try compositor.Handle.start(allocator, io, environ, loop, &resources, if (std.mem.eql(u8, verb, "compositor-only")) .headless else .session);
        if (std.mem.eql(u8, verb, "compositor-only")) {
            handle.?.wait();
            handle = null;
            return;
        }
    }
    const name = std.fs.path.basename(args[0]);
    // Executable aliases implement the SSH askpass, xdg-open and clipboard tool interfaces.
    if (std.mem.eql(u8, name, "desktop-askpass")) return helperStatus(try runAskpass(init, environ, loop, &resources, args));
    if (std.mem.eql(u8, name, "xdg-open")) return helperStatus(try runOpen(allocator, io, environ, loop, &resources, args[1..]));
    if (std.mem.eql(u8, name, "wl-copy")) return helperStatus(try @import("desktop-clipboard.zig").runCopy(allocator, io, environ, loop, args[1..]));
    if (std.mem.eql(u8, name, "wl-paste")) return helperStatus(try @import("desktop-clipboard.zig").runPaste(allocator, io, environ, loop, args[1..]));
    if (args.len < 2 or std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("Usage: desktop-zig compositor WALLPAPER | compositor-only\n       desktop-zig dm | greeter [FD]\n       desktop-zig overview | overview-corner | settings sound|network|power | volume up|down|mute\n       desktop-zig microphone mute | brightness up|down | ping\n       desktop-zig lock | screenshot\n       desktop-zig secrets | secrets-login | audio-session\n       desktop-zig power [ARGS...]\n", .{});
        if (args.len < 2) return error.ExpectedCommand;
        return;
    }
    if (std.mem.eql(u8, args[1], "dm")) {
        if (args.len != 2) return error.InvalidDmArguments;
        return @import("desktop-dm.zig").run(allocator, io, environ);
    }
    if (std.mem.eql(u8, args[1], "greeter")) {
        // The display manager passes the descriptor of its control socket.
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
    if (std.mem.eql(u8, args[1], "audio-session")) {
        if (args.len != 2) return error.InvalidAudioSessionArguments;
        return @import("desktop-audio-session.zig").run(allocator, io, environ);
    }
    if (std.mem.eql(u8, args[1], "power")) return @import("desktop-power.zig").runArgs(init, args[1..]);
    // Every other command goes to the running shell.
    if (handle == null) return forward(allocator, io, environ, args[1..]);
    const bus = dbus_loop.acquire(allocator, io, environ, loop, .session) catch return error.NoSessionBus;
    defer dbus_loop.release(bus);
    // A second compositor must not start another shell.
    if ((bus.connection.requestName(shell_name, 4) catch return error.NoSessionBus) != 1) return error.AlreadyRunning;
    var introspection = try dbus.Introspection.parse(allocator, shell_xml);
    defer introspection.deinit();
    var session = Session{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = &resources, .bus = bus, .media = .init(allocator, io, environ, loop), .screenshots = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = &resources }, .dialogs = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = &resources } };
    defer session.deinit();
    const exported = try bus.connection.exportObject(shell_path, &introspection.interfaces[0], &command, null, &session);
    defer bus.connection.unregister(exported);
    // The compositor thread in this process hands its key bindings straight to the shell.
    var shell_commands: commands.Shell = .{ .context = &session, .run = &runCommand };
    try loop.setShared(commands.Shell.key, &shell_commands);
    defer loop.removeShared(commands.Shell.key);
    var running = true;
    const term = loop.signal(mainloop.SIGTERM, &running, quit);
    const interrupt = loop.signal(mainloop.SIGINT, &running, quit);
    defer _ = loop.remove(term);
    defer _ = loop.remove(interrupt);
    try session.start(args[2..]);
    // Under the systemd user unit, graphical session units start once the shell
    // owns its bus names, so autostarted applications find the portal and the
    // notification server.
    if (notify_socket) |socket_path| try announceSession(allocator, environ, bus.connection, socket_path);
    // The shell quits when another process takes the notification name.
    const notices = session.notices.?;
    while (running and !bus.connection.closed and !notices.name_lost) _ = loop.iteration(true);
    if (notices.name_lost) return error.NotificationNameUnavailable;
    if (running) return error.SessionBusDisconnected;
}
/// Variables that units in graphical-session.target need from this session.
const session_variables = [_][]const u8{ "WAYLAND_DISPLAY", "XDG_CURRENT_DESKTOP", "XDG_SESSION_DESKTOP", "XDG_SESSION_TYPE", "PATH", "DISPLAY", "XCURSOR_THEME", "XCURSOR_SIZE", "EDITOR", "NEOVIDE_FORK" };

/// Gives the user manager this session's variables, unsetting those this
/// session lacks so a previous session's do not linger, then tells systemd
/// the unit is ready, which starts graphical-session.target.
fn announceSession(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map, connection: *dbus.Connection, socket_path: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var unset: std.ArrayList([]const u8) = .empty;
    var assignments: std.ArrayList([]const u8) = .empty;
    for (session_variables) |name| if (environ.get(name)) |value| {
        try assignments.append(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "{s}={s}", .{ name, value }));
    } else try unset.append(arena.allocator(), name);
    const reply = connection.callBlocking(.{ .destination = "org.freedesktop.systemd1", .path = "/org/freedesktop/systemd1", .interface = "org.freedesktop.systemd1.Manager", .member = "UnsetAndSetEnvironment" }, .{ @as([]const []const u8, unset.items), @as([]const []const u8, assignments.items) }, 10000) catch return error.SessionEnvironmentFailed;
    reply.deinit();
    try notifyReady(socket_path);
}

/// Sends READY=1 to systemd's notification socket, as sd_notify does.
fn notifyReady(socket_path: []const u8) !void {
    var address: linux.sockaddr.un = .{ .path = @splat(0) };
    if (socket_path.len == 0 or socket_path.len >= address.path.len) return error.InvalidNotifySocket;
    @memcpy(address.path[0..socket_path.len], socket_path);
    // A leading '@' names an abstract socket.
    if (address.path[0] == '@') address.path[0] = 0;
    const opened = linux.socket(linux.AF.UNIX, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(opened) != .SUCCESS) return error.NotifyFailed;
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);
    const message = "READY=1";
    const length: linux.socklen_t = @intCast(@offsetOf(linux.sockaddr.un, "path") + socket_path.len);
    if (linux.errno(linux.sendto(fd, message, message.len, 0, @ptrCast(&address), length)) != .SUCCESS) return error.NotifyFailed;
}
fn runOpen(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, args: []const [:0]const u8) !u8 {
    if (args.len != 1 or args[0].len == 0) return 1;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const target: []const u8 = args[0];
    const is_uri = std.mem.indexOfScalar(u8, target, ':') != null and target[0] != '/' and target[0] != '.';
    const uri = if (is_uri) target else blk: {
        const abs = std.Io.Dir.cwd().realPathFileAlloc(io, target, arena) catch if (target[0] == '/') target else return 1;
        break :blk @import("desktop-paths.zig").fileUri(arena, abs) catch return 1;
    };
    const State = struct {
        done: bool = false,
        ok: bool = false,
        fn finished(data: ?*anyopaque, ok: bool) void {
            const self: *@This() = @ptrCast(@alignCast(data));
            self.ok = ok;
            self.done = true;
        }
    };
    var state: State = .{};
    @import("desktop-appinfo.zig").launchDefaultForUri(environ, allocator, resources, loop, uri, .{}, &State.finished, &state) catch return 1;
    while (!state.done) _ = loop.iteration(true);
    return if (state.ok) 0 else 1;
}
fn runAskpass(init: std.process.Init, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, args: []const []const u8) !u8 {
    // Passwords should not appear in a core dump or another process's ptrace
    // view. No password is copied into argv, an environment variable or a file.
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

// Shared production namespace for isolated protocol and lifecycle clients.
pub const mainloop = @import("desktop-loop");
pub const keyboard = @import("desktop-keyboard.zig");
pub const paths = @import("desktop-paths.zig");
pub const appinfo = @import("desktop-appinfo.zig");
pub const decode = @import("desktop-decode.zig");
pub const png = @import("desktop-png.zig");
pub const power = @import("desktop-power.zig");
pub const secrets = @import("desktop-secrets.zig");
pub const portal = @import("desktop-portal.zig");
pub const network = @import("desktop-network.zig");
pub const audio = @import("desktop-audio.zig");
pub const audio_pod = @import("desktop-audio-pod.zig");
pub const pipewire_node = @import("desktop-pipewire-node.zig");
pub const spa = @import("desktop-spa.zig");
pub const battery = @import("desktop-battery.zig");
pub const backlight = @import("desktop-backlight.zig");
pub const wayland = @import("desktop-surface.zig");
pub const quick = @import("desktop-quick-settings.zig");
pub const panel_data = @import("desktop-panel-data.zig");
pub const askpass_view = @import("desktop-askpass-view.zig");
pub const password_entry = @import("desktop-password-entry.zig");
pub const screenshot = @import("desktop-screenshot.zig");
pub const lock = @import("desktop-lock.zig");
pub const apps = @import("desktop-apps.zig");
pub const dash_view = @import("desktop-dash-view.zig");
pub const chooser = @import("desktop-portal-file-chooser.zig");
pub const icons = @import("desktop-icons.zig");
pub const Resources = @import("desktop-resources.zig").Resources;
pub const form = @import("desktop-form.zig");
pub const auth_dialog = @import("desktop-auth-dialog.zig");
pub const session_actions = @import("desktop-session.zig");
pub const commands = @import("desktop-command.zig");
pub const dbus_loop = @import("desktop-dbus-loop.zig");

// Shared collectors: blocking device and API queries run on background threads.
const collectors = struct {
    const data = @import("desktop-panel-data.zig");
    const devices = @import("desktop-devices.zig");
    const kinds = [_][]const u8{ "monitors", "status", "disk", "codex", "claude", "antigravity" };
    const intervals = [_]u32{ 1, 10, 10, 240, 240, 240 }; // Half-second ticks.

    pub const Service = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        loop: *mainloop.MainLoop,
        /// The local time zone for usage times.
        resources: *Resources,
        panel: *panel.Service,
        sources: [kinds.len]Source = undefined,
        timer: u32 = 0,
        dead: bool = false,
        revision: u64 = 0,
        devices: *devices.Service,
        subscription: devices.Subscriber = undefined,
        battery_alerts: battery.Alerts = .{},
        /// WB_PANEL_DEMO=1 shows fixed values for screenshots instead of live data.
        demo: bool = false,

        pub fn start(self: *Service) void {
            self.demo = std.mem.eql(u8, self.environ.get("WB_PANEL_DEMO") orelse "", "1");
            for (&self.sources, 0..) |*source, i| source.* = .{ .owner = self, .index = i };
            self.subscription = .{ .context = self, .changed = &deviceChanged };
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

        fn tick(self: *Service) bool {
            const revision = self.panel.revision();
            for (&self.sources, kinds) |*source, kind| {
                // Initialize new panels without repeatedly repainting unchanged data.
                if (revision != self.revision) source.publish(kind);
                if (source.remaining > 0) source.remaining -= 1;
                if (source.remaining == 0 and !source.busy) source.launch();
            }
            self.revision = revision;
            return true;
        }

        fn deviceChanged(ptr: ?*anyopaque, service: *devices.Service, event: devices.Event) void {
            const self: *Service = @ptrCast(@alignCast(ptr));
            if (self.dead) return;
            if (event == .battery) if (self.battery_alerts.update(service.battery_state)) |level| battery.notifyWarning(self.allocator, self.io, self.environ, self.loop, level);
            self.sources[1].publish("status");
        }
        pub fn deinit(self: *Service) void {
            self.dead = true;
            self.devices.unsubscribe(&self.subscription);
            if (self.timer != 0) _ = self.loop.remove(self.timer);
            for (&self.sources) |*source| {
                while (source.busy) _ = self.loop.iteration(true);
                if (source.cached) |output| output.destroy();
            }
        }
    };
    const Source = struct {
        owner: *Service,
        index: usize,
        remaining: u32 = 0,
        busy: bool = false,
        usage_error: []const u8 = "",
        cached: ?*Output = null,
        monitor: ?data.Monitor = null, // Accessed only by this source's worker.

        fn publish(self: *Source, kind: []const u8) void {
            const placeholder = [_]data.Item{.{ .icon = data.usageIcon(kind), .text = "—" }};
            var update = if (self.cached) |output| output.value else if (self.usage_error.len != 0) data.Update{ .items = &placeholder } else return;
            if (self.usage_error.len != 0) {
                update.tooltip = self.usage_error;
                update.@"error" = self.usage_error;
            }
            var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
            defer arena.deinit();
            const alloc = arena.allocator();
            if (self.index == 1 and !self.owner.demo) {
                if (self.owner.devices.network_client) |client| data.addNetwork(alloc, &update, client.state()) catch return;
                data.addAudio(alloc, &update, if (self.owner.devices.audio_service) |service| service.state(.output) else null, if (self.owner.devices.audio_service) |service| service.state(.input) else null) catch return;
                data.addBattery(alloc, &update, self.owner.devices.battery_state) catch return;
            }
            self.owner.panel.update(kind, update);
        }
        fn launch(self: *Source) void {
            self.busy = true;
            self.remaining = intervals[self.index];
            self.owner.loop.background(self, work, done);
        }

        fn work(self: *Source) ?*Output {
            const output = self.owner.allocator.create(Output) catch return null;
            output.* = .{ .allocator = self.owner.allocator, .arena = std.heap.ArenaAllocator.init(self.owner.allocator), .value = undefined };
            const alloc = output.arena.allocator();
            const result = blk: {
                if (self.index == 0) {
                    if (self.monitor == null) self.monitor = data.Monitor.init(alloc, self.owner.io) catch break :blk null;
                    break :blk self.monitor.?.sample(alloc, self.owner.io, self.owner.demo) catch null;
                }
                break :blk data.sample(alloc, self.owner.io, self.owner.environ, self.owner.resources.localZone(), kinds[self.index], self.owner.demo) catch null;
            };
            // Transfer the arena and its typed update to the main thread.
            if (result) |value| {
                output.value = value;
                return output;
            }
            output.destroy();
            return null;
        }

        fn done(self: *Source, output: ?*Output) void {
            self.busy = false;
            const kind = kinds[self.index];
            if (output) |out| {
                if (self.cached) |old| old.destroy();
                self.cached = out;
                self.usage_error = "";
            } else if (data.isUsage(kind)) {
                self.usage_error = "Usage refresh failed";
            }
            if (!self.owner.dead and (output != null or self.usage_error.len != 0)) self.publish(kind);
        }
    };
    const Output = struct {
        allocator: std.mem.Allocator,
        arena: std.heap.ArenaAllocator,
        value: data.Update,
        fn destroy(self: *Output) void {
            self.arena.deinit();
            self.allocator.destroy(self);
        }
    };
};
