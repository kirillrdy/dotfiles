//! Session shell. Compositor-specific operations stay behind Wayland protocols.
const std = @import("std");
const linux = std.os.linux;
pub const env = @import("desktop-env");
const Environment = env.Environment;
pub const users = @import("desktop-users.zig");
const panel = @import("desktop-panel.zig");
const wallpaper = @import("desktop-wallpaper.zig");
pub const notifications = @import("desktop-notifications.zig");
pub const osd = @import("desktop-osd.zig");
const overview = @import("desktop-overview.zig");
pub const settings = @import("desktop-settings.zig");
pub const window = @import("desktop-window.zig");
const collectors = @import("desktop-collectors.zig");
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
    environ: *Environment,
    loop: *mainloop.MainLoop,
    resources: *Resources,
    /// The shared session connection that owns org.dotfiles.Desktop.
    bus: *dbus_loop.Source,
    devices: ?*device_service.Service = null,
    device_subscription: device_service.Subscriber = undefined,
    device_subscribed: bool = false,
    panels: ?*panel.Service = null,
    background: ?*wallpaper.Service = null,
    notices: ?*notifications.Service = null,
    /// The XDG desktop portal, on the shell's session connection.
    desktop_portal: ?*portal.Service = null,
    inactivity: ?*idle.Service = null,
    /// Hibernates or powers off at a critically low battery.
    critical: ?*critical_battery.Guard = null,
    media: osd.Server,
    activities: overview.State = .{ .wallpaper = "" },
    dialogs: settings.Service,
    data: collectors.Service = undefined,
    data_started: bool = false,
    image: ?[:0]u8 = null,
    timer: u32 = 0,
    serving: bool = false,
    stopping: bool = false,

    fn start(self: *Session, args: []const []const u8) !void {
        if (self.stopping) return error.SessionStopping;
        if (self.serving) return error.AlreadyRunning;
        if (args.len != 1 and args.len != 2) return error.InvalidServeArguments;
        if (linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0) != 0) return error.PrctlFailed;
        self.image = try self.allocator.dupeSentinel(u8, args[0], 0);
        self.activities.wallpaper = self.image.?.ptr;
        var temporary = std.heap.ArenaAllocator.init(self.allocator);
        defer temporary.deinit();
        const alloc = temporary.allocator();
        const config = try alloc.dupeSentinel(u8, if (args.len > 1) args[1] else "/etc/xdg/desktop-panel/config.json", 0);
        self.background = try wallpaper.Service.create(self.allocator, self.io, self.environ, self.loop, self.image.?);
        self.devices = try device_service.Service.create(self.allocator, self.io, self.environ, self.loop);
        self.dialogs.devices = self.devices;
        self.notices = try notifications.Service.create(self.allocator, self.io, self.environ, self.loop, self.resources);
        self.panels = try panel.Service.create(self.allocator, self.io, self.environ, self.loop, self.resources, config, self.devices.?, self.notices, .{ .context = self, .call = refreshUsage });
        try self.media.start(self.devices.?.audio_service);
        self.inactivity = try idle.Service.create(self.allocator, self.io, self.environ, self.loop, .{ .session_inhibit = true, .wallpaper = self.image.? });
        self.desktop_portal = portal.Service.create(self.allocator, self.io, self.environ, self.loop, self.resources, self.bus.connection, self.inactivity) catch |err| blk: {
            std.log.warn("portal: {s}", .{@errorName(err)});
            break :blk null;
        };
        self.data = .{ .allocator = self.allocator, .io = self.io, .environ = self.environ, .loop = self.loop, .resources = self.resources, .devices = self.devices.?, .panel = self.panels.? };
        self.data.start();
        self.data_started = true;
        self.critical = critical_battery.Guard.create(self.allocator, self.io, self.environ, self.loop, .{}) catch |err| blk: {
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
        if (self.critical == null) if (critical_battery.Guard.create(self.allocator, self.io, self.environ, self.loop, .{})) |guard| {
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
        overview.deinit(&self.activities);
        self.media.deinit();
        if (self.panels) |panels| panels.destroy();
        if (self.devices) |devices| devices.destroy();
        if (self.notices) |notices| notices.destroy();
        if (self.background) |background| background.destroy();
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
fn forward(a: std.mem.Allocator, io: std.Io, environ: *Environment, args: []const []const u8) !void {
    return dbus_loop.forwardCommand(a, io, environ, "desktop-zig", shell_name, shell_path, args);
}
/// Runs a command line forwarded by another `desktop-zig` invocation.
fn dispatch(self: *Session, args: []const []const u8) !void {
    if (self.stopping) return error.SessionStopping;
    if (args.len == 0) return error.ExpectedCommand;
    const verb = args[0];
    if (std.mem.eql(u8, verb, "serve")) return self.start(args[1..]);
    if (!self.serving) return error.SessionNotRunning;
    if (std.mem.eql(u8, verb, "refresh") and args.len == 2) {
        if (!panel_data.isUsage(args[1]) and !std.mem.eql(u8, args[1], "status")) return error.InvalidSource;
        self.data.refresh(args[1]);
    } else if (std.mem.eql(u8, verb, "ping") and args.len == 1) {
        return;
    } else return perform(self, commands.Action.parse(args) orelse return error.InvalidCommand);
}
fn perform(self: *Session, action: commands.Action) !void {
    switch (action) {
        .overview => overview.activate(self.allocator, self.io, self.environ, self.loop, self.resources, &self.activities),
        .overview_corner => overview.activateCorner(self.allocator, self.io, self.environ, self.loop, self.resources, &self.activities),
        .settings => |page| try self.dialogs.show(page),
        .media => |work| if (!self.media.enqueue(work)) return error.QueueFull,
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const io = init.io;
    var process_environment: Environment = .init(a, init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var resources: Resources = .init(a, std.heap.page_allocator, io, environ);
    defer resources.deinit();
    var main_loop: mainloop.MainLoop = .init(a, io);
    defer main_loop.deinit();
    const loop = &main_loop;
    try @import("desktop-runtime.zig").setup(environ, a);
    const arguments = init.arena.allocator();
    var args = try init.minimal.args.toSlice(arguments);
    var compositor: ?*@import("desktop-compositor.zig").Handle = null;
    defer {
        if (compositor) |handle| handle.stop();
        while (loop.iteration(false)) {}
        @import("desktop-switcher.zig").deinit(loop);
        window.deinit(loop);
    }
    const verb: []const u8 = if (args.len >= 2) args[1] else "";
    // `session` is `compositor` run as the systemd user unit that binds graphical-session.target.
    if (std.mem.eql(u8, verb, "compositor") or std.mem.eql(u8, verb, "session") or std.mem.eql(u8, verb, "compositor-only")) {
        compositor = try @import("desktop-compositor.zig").Handle.start(a, io, environ, loop, &resources, if (std.mem.eql(u8, verb, "compositor-only")) .headless else .session);
        if (std.mem.eql(u8, verb, "compositor-only")) {
            compositor.?.wait();
            compositor = null;
            return;
        }
        const forwarded = try arguments.dupe([:0]const u8, args);
        forwarded[1] = "serve";
        args = forwarded;
    }
    const name = std.fs.path.basename(args[0]);
    // Executable aliases implement the SSH askpass, xdg-open, clipboard and screenshot tool interfaces.
    if (std.mem.eql(u8, name, "desktop-askpass")) return helperStatus(try @import("desktop-askpass.zig").runArgs(init, environ, loop, &resources, args));
    if (std.mem.eql(u8, name, "xdg-open")) return helperStatus(try runOpen(a, io, environ, loop, &resources, args[1..]));
    if (std.mem.eql(u8, name, "wl-copy")) return helperStatus(try @import("desktop-clipboard.zig").runCopy(a, io, environ, loop, args[1..]));
    if (std.mem.eql(u8, name, "wl-paste")) return helperStatus(try @import("desktop-clipboard.zig").runPaste(a, io, environ, loop, args[1..]));
    if (std.mem.eql(u8, name, "grim") or std.mem.eql(u8, name, "slurp")) {
        const forwarded = try arguments.dupe([]const u8, args);
        forwarded[0] = name;
        return helperStatus(try @import("desktop-screenshot.zig").runArgs(init, environ, loop, &resources, forwarded));
    }
    if (args.len < 2 or std.mem.eql(u8, args[1], "--help")) {
        std.debug.print("Usage: desktop-zig compositor|session WALLPAPER\n       desktop-zig dm | greeter [FD]\n       desktop-zig serve WALLPAPER [PANEL_CONFIG]\n       desktop-zig overview | settings sound|network|power | volume up|down|mute\n       desktop-zig microphone mute | brightness up|down | refresh codex|claude|antigravity|status | ping\n       desktop-zig lock [--daemonize]\n       desktop-zig secrets | secrets-login\n       desktop-zig portal | askpass|power|screenshot [ARGS...]\n", .{});
        if (args.len < 2) return error.ExpectedCommand;
        return;
    }
    if (std.mem.eql(u8, args[1], "dm")) {
        if (args.len != 2) return error.InvalidDmArguments;
        return @import("desktop-dm.zig").run(a, io, environ);
    }
    if (std.mem.eql(u8, args[1], "greeter")) {
        // The display manager passes the descriptor of its control socket.
        if (args.len > 3) return error.InvalidGreeterArguments;
        const dm_fd: c_int = if (args.len == 3) std.fmt.parseInt(c_int, args[2], 10) catch return error.InvalidGreeterArguments else -1;
        return @import("desktop-greeter.zig").run(a, io, environ, loop, &resources, dm_fd);
    }
    if (std.mem.eql(u8, args[1], "secrets")) {
        if (args.len != 2) return error.InvalidSecretsArguments;
        return @import("desktop-secrets.zig").run(a, io, environ, loop, &resources);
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
        return @import("desktop-secrets.zig").loginUnlock(a, io, environ, password[0..length]);
    }
    if (std.mem.eql(u8, args[1], "portal")) return @import("desktop-portal.zig").run(a, io, environ, loop, &resources);
    if (std.mem.eql(u8, args[1], "audio-session")) {
        if (args.len != 2) return error.InvalidAudioSessionArguments;
        return @import("desktop-audio-session.zig").run(a, io, environ);
    }
    if (std.mem.eql(u8, args[1], "power")) return @import("desktop-power.zig").runArgs(init, args[1..]);
    if (std.mem.eql(u8, args[1], "open")) return helperStatus(try runOpen(a, io, environ, loop, &resources, args[2..]));
    if (std.mem.eql(u8, args[1], "wl-copy")) return helperStatus(try @import("desktop-clipboard.zig").runCopy(a, io, environ, loop, args[2..]));
    if (std.mem.eql(u8, args[1], "wl-paste")) return helperStatus(try @import("desktop-clipboard.zig").runPaste(a, io, environ, loop, args[2..]));
    if (std.mem.eql(u8, args[1], "askpass")) return helperStatus(try @import("desktop-askpass.zig").runArgs(init, environ, loop, &resources, args[1..]));
    if (std.mem.eql(u8, args[1], "screenshot")) return helperStatus(try @import("desktop-screenshot.zig").runArgs(init, environ, loop, &resources, args[1..]));
    if (std.mem.eql(u8, args[1], "lock")) return @import("desktop-lock.zig").run(a, io, environ, loop, &resources, args[0], args[2..]);
    // Every command but serve goes to the running shell.
    if (!std.mem.eql(u8, args[1], "serve")) return forward(a, io, environ, args[1..]);
    const bus = dbus_loop.acquire(a, io, environ, loop, .session) catch return error.NoSessionBus;
    defer dbus_loop.release(bus);
    // A second serve must not create another shell: forwarded, the running one rejects it.
    if ((bus.connection.requestName(shell_name, 4) catch return error.NoSessionBus) != 1) return forward(a, io, environ, args[1..]);
    var introspection = try dbus.Introspection.parse(a, shell_xml);
    defer introspection.deinit();
    var session = Session{ .allocator = a, .io = io, .environ = environ, .loop = loop, .resources = &resources, .bus = bus, .media = .init(a, io, environ, loop), .dialogs = .{ .allocator = a, .io = io, .environ = environ, .loop = loop, .resources = &resources } };
    defer session.deinit();
    const exported = try bus.connection.exportObject(shell_path, &introspection.interfaces[0], &command, null, &session);
    defer bus.connection.unregister(exported);
    // The compositor thread in this process hands its key bindings straight to the shell.
    var shell_commands: commands.Shell = .{ .context = &session, .run = &runCommand };
    try loop.setShared(commands.Shell.key, &shell_commands);
    defer loop.setShared(commands.Shell.key, null) catch unreachable;
    var running = true;
    const term = loop.signal(mainloop.SIGTERM, &running, quit);
    const interrupt = loop.signal(mainloop.SIGINT, &running, quit);
    defer _ = loop.remove(term);
    defer _ = loop.remove(interrupt);
    try dispatch(&session, args[1..]);
    // Graphical session units start once the shell owns its bus names, so
    // autostarted applications find the portal and the notification server.
    if (std.mem.eql(u8, verb, "session")) try announceSession(a, environ, bus.connection);
    // The shell quits when another process takes the notification name.
    const notices = session.notices.?;
    while (running and !bus.connection.closed and !notices.name_lost) _ = loop.iteration(true);
    if (notices.name_lost) return error.NotificationNameUnavailable;
    if (running) return error.SessionBusDisconnected;
}
/// Variables that units in graphical-session.target need from this session.
const session_variables = [_][]const u8{ "WAYLAND_DISPLAY", "XDG_CURRENT_DESKTOP", "XDG_SESSION_DESKTOP", "XDG_SESSION_TYPE", "PATH", "DISPLAY", "XCURSOR_THEME", "XCURSOR_SIZE", "GI_TYPELIB_PATH", "GDK_PIXBUF_MODULE_FILE", "EDITOR", "NEOVIDE_FORK" };

/// Gives the user manager this session's variables, unsetting those this
/// session lacks so a previous session's do not linger, then tells systemd
/// the unit is ready, which starts graphical-session.target.
fn announceSession(a: std.mem.Allocator, environ: *Environment, connection: *dbus.Connection) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var unset: std.ArrayList([]const u8) = .empty;
    var assignments: std.ArrayList([]const u8) = .empty;
    for (session_variables) |name| if (environ.get(name)) |value| {
        try assignments.append(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "{s}={s}", .{ name, value }));
    } else try unset.append(arena.allocator(), name);
    const reply = connection.callBlocking(.{ .destination = "org.freedesktop.systemd1", .path = "/org/freedesktop/systemd1", .interface = "org.freedesktop.systemd1.Manager", .member = "UnsetAndSetEnvironment" }, .{ @as([]const []const u8, unset.items), @as([]const []const u8, assignments.items) }, 10000) catch return error.SessionEnvironmentFailed;
    reply.deinit();
    try notifyReady(environ);
}

/// Sends READY=1 to systemd's notification socket, as sd_notify does.
fn notifyReady(environ: *Environment) !void {
    const socket_path = environ.get("NOTIFY_SOCKET") orelse return error.NotStartedBySystemd;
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
    // Applications this session starts must not report to the unit's socket.
    try environ.unset("NOTIFY_SOCKET");
}
fn runOpen(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources, args: []const [:0]const u8) !u8 {
    if (args.len != 1 or args[0].len == 0) return 1;
    var arena_state = std.heap.ArenaAllocator.init(a);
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
    @import("desktop-appinfo.zig").launchDefaultForUri(environ, a, resources, loop, uri, .{}, &State.finished, &state) catch return 1;
    while (!state.done) _ = loop.iteration(true);
    return if (state.ok) 0 else 1;
}
fn helperStatus(status: u8) void {
    if (status != 0) std.process.exit(status);
}

// Shared production namespace for isolated protocol and lifecycle clients.
pub const mainloop = @import("desktop-loop");
pub const keyboard = @import("desktop-keyboard.zig");
pub const imaging = @import("desktop-image.zig");
pub const paths = @import("desktop-paths.zig");
pub const appinfo = @import("desktop-appinfo.zig");
pub const capture = @import("desktop-capture.zig");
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
pub const critical_battery = @import("desktop-critical-battery.zig");
pub const backlight = @import("desktop-backlight.zig");
pub const wayland = @import("desktop-wayland-client.zig");
pub const quick = @import("desktop-quick-settings.zig");
pub const panel_data = @import("desktop-panel-data.zig");
pub const askpass = @import("desktop-askpass.zig");
pub const screenshot = @import("desktop-screenshot.zig");
pub const lock = @import("desktop-lock.zig");
pub const auth = @import("desktop-lock-auth.zig");
pub const apps = @import("desktop-apps.zig");
pub const dash_view = @import("desktop-dash-view.zig");
pub const chooser = @import("desktop-portal-file-chooser.zig");
pub const runtime = @import("desktop-runtime.zig");
pub const icons = @import("desktop-icons.zig");
pub const Resources = @import("desktop-resources.zig").Resources;
pub const form = @import("desktop-form.zig");
pub const auth_dialog = @import("desktop-auth-dialog.zig");
pub const session_actions = @import("desktop-session.zig");
pub const commands = @import("desktop-command.zig");
pub const dbus_loop = @import("desktop-dbus-loop.zig");
