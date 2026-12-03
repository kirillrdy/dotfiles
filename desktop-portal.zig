//! Native portal broker, dialogs and capture for host desktop applications.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const env = @import("desktop-env");
const linux = std.os.linux;
const mainloop = @import("desktop-loop");
const netmon = @import("desktop-netmon.zig");
const appinfo = @import("desktop-appinfo.zig");
const dbus = @import("dbus");
const dbus_loop = @import("desktop-dbus-loop.zig");
const path = "/org/freedesktop/portal/desktop";
const public = "org.freedesktop.portal.";
const Account = @import("desktop-portal-account.zig").Dialog;
const FileChooser = @import("desktop-portal-file-chooser.zig").Dialog;
const Resources = @import("desktop-resources.zig").Resources;
const Notifications = @import("desktop-portal-notification.zig").Service;
const Settings = @import("desktop-portal-settings.zig").Service;
const Email = @import("desktop-portal-email.zig");
const Capture = @import("desktop-portal-capture.zig");
const Video = @import("desktop-portal-screencast.zig");
const idle = @import("desktop-idle.zig");
/// The shell's idle service; a portal inhibitor is one more ScreenSaver client.
fn screensaver(member: []const u8) dbus.Connection.Call {
    return .{ .destination = "org.freedesktop.ScreenSaver", .path = "/org/freedesktop/ScreenSaver", .interface = "org.freedesktop.ScreenSaver", .member = member };
}
const bus = "org.freedesktop.DBus";
const bus_path = "/org/freedesktop/DBus";
const portal_options = @import("desktop-portal-options.zig");
const Dict = portal_options.Dict;
const dictionary = portal_options.fromValue;
fn option(options: Dict, key: []const u8) ?dbus.Value {
    return portal_options.lookup(options.entries, key);
}
fn errorReply(connection: *dbus.Connection, message: *const dbus.Message, text_value: []const u8) void {
    connection.replyError(message, "org.freedesktop.portal.Error.Failed", text_value) catch {};
}
fn validToken(value: []const u8) bool {
    if (value.len == 0 or value.len > 128) return false;
    for (value) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    return true;
}
const Client = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    sender: [:0]const u8,
    component: [:0]const u8,
    app: [:0]const u8,
    registered: bool = false,
    fn destroy(self: *Client) void {
        self.arena.deinit();
        self.allocator.destroy(self);
    }
};
const State = enum { creating, created, selecting, selected, starting, started };
const Session = struct {
    server: *Server,
    arena: std.heap.ArenaAllocator,
    owner: [:0]const u8,
    handle: [:0]const u8,
    registration: u32 = 0,
    state: State = .creating,
    cursor: bool = false,
    stream: ?*Video.Stream = null,
    pending: ?*Request = null,
    width: i32 = 0,
    height: i32 = 0,
    fn destroy(self: *Session) void {
        if (self.stream) |stream| stream.destroy();
        self.server.connection.unregister(self.registration);
        self.arena.deinit();
        self.server.allocator.destroy(self);
    }
};
const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    resources: *Resources,
    connection: *dbus.Connection,
    introspection: dbus.Introspection,
    registrations: std.ArrayList(u32) = .empty,
    subscriptions: std.ArrayList(u32) = .empty,
    clients: std.ArrayList(*Client) = .empty,
    requests: std.ArrayList(*Request) = .empty,
    sessions: std.ArrayList(*Session) = .empty,
    settings: ?*Settings = null,
    notifications: ?*Notifications = null,
    /// Null when rtnetlink is unavailable; every host then counts as reachable, as with GIO's fallback.
    network: ?*netmon.Monitor = null,
    /// In-process idle service when hosted by the shell; avoids D-Bus ScreenSaver self-calls.
    inactivity: ?*idle.Service = null,
    /// Whether a request or a started screencast should keep the session awake.
    idle_inhibited: bool = false,
    /// The session's ScreenSaver cookie held for `idle_inhibited`, and the Inhibit call awaiting one.
    screensaver_cookie: u32 = 0,
    screensaver_call: u32 = 0,
    serial: u64 = 0,
    quitting: bool = false,

    fn info(self: *Server, name: []const u8) *const dbus.InterfaceInfo {
        return self.introspection.find(name).?;
    }
    fn start(self: *Server) !void {
        for (self.introspection.interfaces) |*item| {
            if (std.mem.eql(u8, item.name, public ++ "Request") or std.mem.eql(u8, item.name, public ++ "Session")) continue;
            try self.registrations.append(self.allocator, try self.connection.exportObject(path, item, &methodCall, &getProperty, self));
        }
        try self.subscriptions.append(self.allocator, try self.connection.subscribe(bus, bus, "NameOwnerChanged", bus_path, &ownerChanged, self));
        self.settings = try Settings.create(self.allocator, self.io, self.environ, self.loop, self.resources.dirs(), self.connection);
        self.notifications = try Notifications.create(self.allocator, self.connection);
        self.network = netmon.Monitor.create(self.allocator, self.io, self.loop, &networkChanged, self) catch null;
    }
    fn deinit(self: *Server) void {
        self.quitting = true;
        if (self.settings) |settings| settings.destroy();
        if (self.notifications) |notifications| notifications.destroy();
        if (self.network) |monitor| monitor.destroy();
        self.network = null;
        for (self.subscriptions.items) |id| self.connection.unsubscribe(id);
        self.cancelRequests(null);
        while (self.requests.items.len > 0) _ = self.loop.iteration(true);
        while (self.sessions.items.len > 0) self.closeSession(self.sessions.items[0]);
        if (self.inactivity) |inactivity| inactivity.setPortalInhibited(false);
        if (self.screensaver_call != 0) self.connection.cancel(self.screensaver_call);
        if (self.screensaver_cookie != 0) self.connection.send(screensaver("UnInhibit"), .{self.screensaver_cookie}) catch {};
        for (self.registrations.items) |id| self.connection.unregister(id);
        for (self.clients.items) |client| client.destroy();
        self.registrations.deinit(self.allocator);
        self.subscriptions.deinit(self.allocator);
        self.requests.deinit(self.allocator);
        self.sessions.deinit(self.allocator);
        self.clients.deinit(self.allocator);
    }
    fn cancelRequests(self: *Server, owner: ?[]const u8) void {
        var index: usize = 0;
        while (index < self.requests.items.len) {
            const request = self.requests.items[index];
            if (owner == null or std.mem.eql(u8, request.owner, owner.?)) request.close();
            if (index < self.requests.items.len and self.requests.items[index] == request) index += 1;
        }
    }
    fn getClient(self: *Server, sender: []const u8) !*Client {
        for (self.clients.items) |item| if (std.mem.eql(u8, item.sender, sender)) return item;
        if (self.clients.items.len >= 128) return error.TooManyClients;
        const reply = self.connection.callBlocking(.{ .destination = bus, .path = bus_path, .interface = bus, .member = "GetConnectionUnixProcessID" }, .{sender}, 1000) catch return error.UnknownClient;
        defer reply.deinit();
        const pid = (reply.message().read(struct { u32 }) catch return error.UnknownClient)[0];
        var buffer: [128]u8 = undefined;
        const flatpak = try std.fmt.bufPrintSentinel(&buffer, "/proc/{d}/root/.flatpak-info", .{pid}, 0);
        const io = self.io;
        if (std.Io.Dir.cwd().openFile(io, flatpak, .{})) |file| {
            file.close(io);
            return error.SandboxedClientUnsupported;
        } else |err| if (err != error.FileNotFound) return error.CannotIdentifyClient;
        const environ = try std.fmt.bufPrintSentinel(&buffer, "/proc/{d}/environ", .{pid}, 0);
        const contents = @import("desktop-paths.zig").readFile(self.allocator, io, environ, 1 << 20) catch return error.CannotIdentifyClient;
        defer self.allocator.free(contents);
        var entries = std.mem.splitScalar(u8, contents, 0);
        while (entries.next()) |entry| if (std.mem.startsWith(u8, entry, "SNAP=")) return error.SandboxedClientUnsupported;
        const item = try self.allocator.create(Client);
        errdefer self.allocator.destroy(item);
        item.registered = false;
        item.allocator = self.allocator;
        item.arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer item.arena.deinit();
        const alloc = item.arena.allocator();
        item.sender = try alloc.dupeSentinel(u8, sender, 0);
        item.component = try alloc.dupeSentinel(u8, std.mem.trimStart(u8, item.sender, ":"), 0);
        for (@constCast(item.component)) |*ch| if (ch.* == '.') {
            ch.* = '_';
        };
        item.app = try std.fmt.allocPrintSentinel(alloc, "org.dotfiles.portal.client{s}", .{item.component}, 0);
        try self.clients.append(self.allocator, item);
        return item;
    }
    fn session(self: *Server, handle: []const u8, sender: []const u8) ?*Session {
        for (self.sessions.items) |item| if (std.mem.eql(u8, item.handle, handle) and std.mem.eql(u8, item.owner, sender)) return item;
        return null;
    }
    fn closeSession(self: *Server, item: *Session) void {
        if (item.pending) |request| {
            item.pending = null;
            request.session_handle = null;
            request.close();
        }
        self.connection.emitTo(item.owner, item.handle, public ++ "Session", "Closed", .{Dict{ .entries = &.{} }}) catch {};
        for (self.sessions.items, 0..) |current, i| if (current == item) {
            _ = self.sessions.swapRemove(i);
            break;
        };
        item.destroy();
        self.updateIdleInhibition();
    }
    fn hasIdleInhibitor(self: *const Server) bool {
        for (self.requests.items) |item| if (!item.closed and item.kind == .inhibit and item.inhibit_idle) return true;
        for (self.sessions.items) |item| if (item.state == .started) return true;
        return false;
    }
    fn updateIdleInhibition(self: *Server) void {
        if (self.quitting) return;
        const next = self.hasIdleInhibitor();
        if (next == self.idle_inhibited) return;
        self.idle_inhibited = next;
        self.syncScreenSaver();
    }
    /// Holds one ScreenSaver inhibitor in the shell while `idle_inhibited`. When
    /// hosted inside the shell, updates `idle.Service` directly without D-Bus.
    fn syncScreenSaver(self: *Server) void {
        if (self.inactivity) |inactivity| return inactivity.setPortalInhibited(self.idle_inhibited);
        if (self.screensaver_call != 0) return;
        if (self.idle_inhibited and self.screensaver_cookie == 0) {
            self.screensaver_call = self.connection.call(screensaver("Inhibit"), .{ "xdg-desktop-portal", "Application requested inhibition" }, 5000, &screensaverInhibited, self) catch 0;
        } else if (!self.idle_inhibited and self.screensaver_cookie != 0) {
            self.connection.send(screensaver("UnInhibit"), .{self.screensaver_cookie}) catch {};
            self.screensaver_cookie = 0;
        }
    }
    fn screensaverInhibited(data: ?*anyopaque, reply: dbus.Reply) void {
        const self: *Server = @ptrCast(@alignCast(data));
        self.screensaver_call = 0;
        switch (reply) {
            .ok => |message| self.screensaver_cookie = (message.read(struct { u32 }) catch return)[0],
            .failed => |failure| return std.log.warn("portal: ScreenSaver.Inhibit: {s}", .{failure.text}),
        }
        self.syncScreenSaver();
    }
    fn createSession(self: *Server, client_info: *Client, options: Dict) !*Session {
        if (self.sessions.items.len >= 64) return error.TooManySessions;
        const token = option(options, "session_handle_token");
        self.serial +%= 1;
        var buffer: [64]u8 = undefined;
        const suffix = if (token) |value| blk: {
            if (value != .string or !validToken(value.string)) return error.InvalidSessionToken;
            break :blk value.string;
        } else try std.fmt.bufPrint(&buffer, "session{d}", .{self.serial});
        const item = try self.allocator.create(Session);
        errdefer self.allocator.destroy(item);
        item.* = .{ .server = self, .arena = std.heap.ArenaAllocator.init(self.allocator), .owner = undefined, .handle = undefined };
        errdefer item.arena.deinit();
        const alloc = item.arena.allocator();
        item.owner = try alloc.dupeSentinel(u8, client_info.sender, 0);
        item.handle = try std.fmt.allocPrintSentinel(alloc, "/org/freedesktop/portal/desktop/session/{s}/{s}", .{ client_info.component, suffix }, 0);
        if (self.session(item.handle, item.owner) != null) return error.DuplicateSession;
        item.registration = self.connection.exportObject(item.handle, self.info(public ++ "Session"), &closeSessionCall, null, item) catch 0;
        if (item.registration == 0) return error.SessionRegistrationFailed;
        errdefer self.connection.unregister(item.registration);
        try self.sessions.append(self.allocator, item);
        return item;
    }
    fn ownerChanged(data: ?*anyopaque, message: *const dbus.Message) void {
        const self: *Server = @ptrCast(@alignCast(data));
        const args = message.read(struct { []const u8, []const u8, []const u8 }) catch return;
        const name = args[0];
        if (args[2].len != 0) return;
        if (!std.mem.startsWith(u8, name, ":")) return;
        self.cancelRequests(name);
        var i: usize = 0;
        while (i < self.sessions.items.len) {
            const item = self.sessions.items[i];
            if (std.mem.eql(u8, item.owner, name)) self.closeSession(item) else i += 1;
        }
        for (self.clients.items, 0..) |client_info, index| if (std.mem.eql(u8, client_info.sender, name)) {
            _ = self.clients.swapRemove(index);
            client_info.destroy();
            break;
        };
    }
    fn networkChanged(data: ?*anyopaque) void {
        const self: *Server = @ptrCast(@alignCast(data));
        self.connection.emit(path, public ++ "NetworkMonitor", "changed", .{}) catch {};
    }
};
const Kind = enum { direct, uri, inhibit, dialog };
const Request = struct {
    server: *Server,
    arena: std.heap.ArenaAllocator,
    owner: [:0]const u8,
    app: [:0]const u8,
    handle: [:0]const u8,
    interface: [:0]const u8,
    method: [:0]const u8,
    session_handle: ?[:0]const u8 = null,
    cancel: *mainloop.Cancellable,
    registration: u32 = 0,
    kind: Kind,
    /// A held NetworkMonitor.CanReach call, answered when the probe finishes.
    invocation: ?dbus.Invocation = null,
    reach: ?*netmon.Reach = null,
    closed: bool = false,
    inhibit_idle: bool = false,
    inhibitor_fd: c_int = -1,
    dialog: ?*FileChooser = null,
    account: ?*Account = null,
    screenshot: ?*Capture.Operation = null,
    picker: ?*Capture.Picker = null,
    idle: u32 = 0,

    fn create(server: *Server, client_info: *Client, interface: []const u8, method: []const u8, options: Dict, kind: Kind) !*Request {
        if (server.requests.items.len >= 128) return error.TooManyRequests;
        var count: usize = 0;
        for (server.requests.items) |item| if (std.mem.eql(u8, item.owner, client_info.sender)) {
            count += 1;
        };
        if (count >= 32) return error.TooManyClientRequests;
        const item = try server.allocator.create(Request);
        errdefer server.allocator.destroy(item);
        item.* = .{ .server = server, .arena = std.heap.ArenaAllocator.init(server.allocator), .owner = undefined, .app = undefined, .handle = undefined, .interface = undefined, .method = undefined, .cancel = mainloop.Cancellable.create(server.loop), .kind = kind };
        errdefer {
            item.arena.deinit();
            item.cancel.unref();
        }
        const alloc = item.arena.allocator();
        item.owner = try alloc.dupeSentinel(u8, client_info.sender, 0);
        item.app = try alloc.dupeSentinel(u8, client_info.app, 0);
        item.interface = try alloc.dupeSentinel(u8, interface, 0);
        item.method = try alloc.dupeSentinel(u8, method, 0);
        const token = if (kind != .direct) option(options, "handle_token") else null;
        if (token) |value| if (value != .string) return error.InvalidHandleToken;
        server.serial +%= 1;
        const suffix = if (token) |value| value.string else try std.fmt.allocPrint(alloc, "request{d}", .{server.serial});
        if (!validToken(suffix)) return error.InvalidHandleToken;
        item.handle = try std.fmt.allocPrintSentinel(alloc, "/org/freedesktop/portal/desktop/request/{s}/{s}", .{ client_info.component, suffix }, 0);
        for (server.requests.items) |existing| if (std.mem.eql(u8, existing.handle, item.handle)) return error.DuplicateHandle;
        if (kind != .direct) {
            item.registration = server.connection.exportObject(item.handle, server.info(public ++ "Request"), &closeRequest, null, item) catch 0;
            if (item.registration == 0) return error.RequestRegistrationFailed;
        }
        errdefer if (item.registration != 0) {
            server.connection.unregister(item.registration);
        };
        try server.requests.append(server.allocator, item);
        return item;
    }
    fn close(self: *Request) void {
        if (self.closed) return;
        self.closed = true;
        if (self.registration != 0) {
            self.server.connection.unregister(self.registration);
            self.registration = 0;
        }
        self.cancel.cancel();
        if (self.reach) |reach| reach.cancel();
        if (self.session_handle) |handle| if (self.server.session(handle, self.owner)) |session_info| {
            session_info.pending = null;
            self.server.closeSession(session_info);
        };
        if (self.kind == .dialog) {
            self.destroy();
            return;
        }
        if (self.kind == .inhibit) {
            self.inhibit_idle = false;
            self.server.updateIdleInhibition();
            if (self.inhibitor_fd >= 0) {
                _ = linux.close(self.inhibitor_fd);
                self.destroy();
            }
            return;
        }
    }
    fn destroy(self: *Request) void {
        const server = self.server;
        const had_idle = self.inhibit_idle;
        self.inhibit_idle = false;
        if (self.idle != 0) _ = self.server.loop.remove(self.idle);
        if (self.picker) |picker| picker.destroy();
        if (self.session_handle) |handle| if (self.server.session(handle, self.owner)) |session_info| {
            if (session_info.pending == self) session_info.pending = null;
        };
        if (self.dialog) |dialog| dialog.destroy();
        if (self.account) |dialog| dialog.destroy();
        if (self.screenshot) |operation| operation.destroy();
        if (self.registration != 0) self.server.connection.unregister(self.registration);
        if (self.invocation) |*invocation| invocation.release(self.server.connection.allocator);
        if (self.reach) |reach| reach.abandon();
        self.cancel.unref();
        for (self.server.requests.items, 0..) |item, index| if (item == self) {
            _ = self.server.requests.swapRemove(index);
            break;
        };
        self.arena.deinit();
        server.allocator.destroy(self);
        if (had_idle) server.updateIdleInhibition();
    }
    fn respond(self: *Request, code: u32, results: Dict) void {
        if (!self.closed and !self.server.quitting) self.server.connection.emitTo(self.owner, self.handle, public ++ "Request", "Response", .{ code, results }) catch {};
    }
    fn nativeFinished(self: *Request) bool {
        self.idle = 0;
        defer self.destroy();
        const session_info = self.server.session(self.session_handle.?, self.owner) orelse return false;
        const handle = [_]Dict.Entry{.{ .key = "session_handle", .value = .{ .string = session_info.handle } }};
        if (std.mem.eql(u8, self.method, "CreateSession")) {
            session_info.state = .created;
            self.respond(0, .{ .entries = &handle });
        } else {
            session_info.state = .selected;
            self.respond(0, portal_options.empty);
        }
        return false;
    }
    fn picked(data: ?*anyopaque, chosen: ?Capture.Picked, _: bool) void {
        const self: *Request = @ptrCast(@alignCast(data));
        const session_info = self.server.session(self.session_handle.?, self.owner) orelse return;
        if (chosen) |output| {
            session_info.width = output.width;
            session_info.height = output.height;
            session_info.stream = Video.Stream.create(self.server.allocator, self.server.io, self.server.environ, self.server.loop, output.name, session_info.cursor, &streamReady, session_info) catch {
                streamReady(session_info, null);
                return;
            };
        } else {
            self.respond(1, portal_options.empty);
            self.destroy();
            session_info.server.closeSession(session_info);
        }
    }
    fn streamReady(data: ?*anyopaque, node: ?u32) void {
        const session_info: *Session = @ptrCast(@alignCast(data));
        const server = session_info.server;
        if (node) |id| {
            const request = session_info.pending orelse return;
            session_info.state = .started;
            server.updateIdleInhibition();
            // streams: a(ua{sv}) of the PipeWire node and its properties.
            const size = [_]dbus.Value{ .{ .int32 = session_info.width }, .{ .int32 = session_info.height } };
            const properties = [_]Dict.Entry{ .{ .key = "source_type", .value = .{ .uint32 = 1 } }, .{ .key = "size", .value = .{ .structure = &size } } };
            // Results are a{sv}, so the stream's own dictionary is built as a dynamic value.
            var property_items: [2]dbus.Value = undefined;
            var property_pairs: [2][2]dbus.Value = undefined;
            var boxed: [2]dbus.Value = .{ properties[0].value, properties[1].value };
            for (&property_items, &property_pairs, properties, &boxed) |*item, *pair, entry, *value| {
                pair.* = .{ .{ .string = entry.key }, .{ .variant = value } };
                item.* = .{ .dict_entry = pair };
            }
            const stream = [_]dbus.Value{ .{ .uint32 = id }, .{ .array = .{ .element = "{sv}", .items = &property_items } } };
            const stream_list = [_]dbus.Value{.{ .structure = &stream }};
            const results = [_]Dict.Entry{.{ .key = "streams", .value = .{ .array = .{ .element = "(ua{sv})", .items = &stream_list } } }};
            request.respond(0, .{ .entries = &results });
            request.destroy();
        } else {
            if (session_info.pending) |request| {
                request.respond(2, portal_options.empty);
                request.destroy();
            }
            server.closeSession(session_info);
        }
    }
    fn dialogFinished(data: ?*anyopaque, code: u32, results: Dict) void {
        const self: *Request = @ptrCast(@alignCast(data));
        self.respond(code, results);
        self.destroy();
    }
    fn inhibitorFinished(data: ?*anyopaque, reply: dbus.Reply) void {
        const self: *Request = @ptrCast(@alignCast(data));
        if (!self.closed and !self.server.quitting) switch (reply) {
            .ok => |message| if (message.read(struct { dbus.Fd })) |args| {
                // The reply owns its descriptor; keep a duplicate for the lifetime of the inhibition.
                const fd = linux.fcntl(args[0].value, linux.F.DUPFD_CLOEXEC, 0);
                if (linux.errno(fd) == .SUCCESS) {
                    self.inhibitor_fd = @intCast(fd);
                    return;
                }
            } else |_| {},
            .failed => {},
        };
        self.respond(2, portal_options.empty);
        self.destroy();
    }
    fn networkFinished(data: ?*anyopaque, ok: bool) void {
        const self: *Request = @ptrCast(@alignCast(data));
        self.reach = null;
        defer self.destroy();
        const connection = self.server.connection;
        if (self.invocation) |*invocation| {
            if (!self.closed and !self.server.quitting) connection.answer(invocation, .{ok}) catch {} else connection.answerError(invocation, "org.freedesktop.portal.Error.Failed", "Request cancelled") catch {};
            self.invocation = null;
        }
    }
    fn uriFinished(data: ?*anyopaque, ok: bool) void {
        const self: *Request = @ptrCast(@alignCast(data));
        defer self.destroy();
        self.respond(if (ok) 0 else 2, portal_options.empty);
    }
    /// Opens `uri` with its default handler and answers the request when it has started.
    fn launchUri(self: *Request, uri: []const u8, activation_token: ?[]const u8) void {
        appinfo.launchDefaultForUri(self.server.environ, self.server.allocator, self.server.resources, self.server.loop, uri, .{ .activation_token = activation_token, .cancellable = self.cancel }, &uriFinished, self) catch uriFinished(self, false);
    }
};

/// A string argument as a C string for GLib, allocated from the message's arena.
fn cstring(message: *const dbus.Message, value: dbus.Value) ![:0]const u8 {
    return message.arena.dupeSentinel(u8, value.string, 0);
}
fn screencast(server: *Server, client_info: *Client, method: []const u8, args: []const dbus.Value, message: *const dbus.Message) !void {
    const options = try dictionary(message.arena, args[args.len - 1]);
    const session_info = if (std.mem.eql(u8, method, "CreateSession")) try server.createSession(client_info, options) else server.session(args[0].object_path, client_info.sender) orelse return error.InvalidSession;
    errdefer if (std.mem.eql(u8, method, "CreateSession")) server.closeSession(session_info);
    if (!std.mem.eql(u8, method, "CreateSession")) {
        const needed: State = if (std.mem.eql(u8, method, "SelectSources")) .created else .selected;
        if (session_info.state != needed) return error.InvalidSessionState;
    }
    if (std.mem.eql(u8, method, "SelectSources")) {
        if (option(options, "types")) |types| if (types != .uint32 or types.uint32 & 1 == 0) return error.UnsupportedSourceTypes;
        if (option(options, "cursor_mode")) |cursor| {
            if (cursor != .uint32) return error.InvalidCursorMode;
            if (cursor.uint32 != 1 and cursor.uint32 != 2) return error.UnsupportedCursorMode;
            session_info.cursor = cursor.uint32 == 2;
        }
        if (option(options, "multiple")) |multiple| if (multiple != .boolean) return error.InvalidMultipleOption;
    }
    const request = try Request.create(server, client_info, "ScreenCast", method, options, .dialog);
    errdefer request.destroy();
    request.session_handle = try request.arena.allocator().dupeSentinel(u8, session_info.handle, 0);
    session_info.pending = request;
    if (std.mem.eql(u8, method, "Start")) {
        request.picker = try Capture.Picker.create(server.allocator, server.io, server.environ, server.loop, server.resources, client_info.app, try cstring(message, args[1]), "Share your screen", false, &Request.picked, request);
        session_info.state = .starting;
    } else {
        session_info.state = if (std.mem.eql(u8, method, "CreateSession")) .creating else .selecting;
        request.idle = request.server.loop.idle(request, Request.nativeFinished);
    }
    replyHandle(server, message, request.handle);
}
fn screenshot(server: *Server, client_info: *Client, method: []const u8, args: []const dbus.Value, message: *const dbus.Message) !void {
    const options = try dictionary(message.arena, args[1]);
    const request = try Request.create(server, client_info, "Screenshot", method, options, .dialog);
    errdefer request.destroy();
    request.screenshot = try Capture.Operation.create(server.allocator, server.io, server.environ, server.loop, server.resources, client_info.app, try cstring(message, args[0]), method, options, &Request.dialogFinished, request);
    replyHandle(server, message, request.handle);
}
fn chooseFile(server: *Server, client_info: *Client, method: []const u8, args: []const dbus.Value, message: *const dbus.Message) !void {
    const options = try dictionary(message.arena, args[2]);
    const request = try Request.create(server, client_info, "FileChooser", method, options, .dialog);
    errdefer request.destroy();
    request.dialog = try FileChooser.create(server.allocator, server.io, server.environ, server.loop, server.resources, method, try cstring(message, args[0]), try cstring(message, args[1]), options, &Request.dialogFinished, request);
    replyHandle(server, message, request.handle);
}
fn userInformation(server: *Server, client_info: *Client, args: []const dbus.Value, message: *const dbus.Message) !void {
    const options = try dictionary(message.arena, args[1]);
    const request = try Request.create(server, client_info, "Account", "GetUserInformation", options, .dialog);
    errdefer request.destroy();
    request.account = try Account.create(server.allocator, server.io, server.environ, server.loop, server.resources, client_info.app, try cstring(message, args[0]), options, &Request.dialogFinished, request);
    replyHandle(server, message, request.handle);
}
fn openRemote(environ: *Environment, server: *Server, client_info: *Client, args: []const dbus.Value, message: *const dbus.Message) !void {
    const session_info = server.session(args[0].object_path, client_info.sender) orelse return error.InvalidSession;
    if (session_info.state != .started) return error.InvalidSessionState;
    // Host clients already have access to this socket. Sandboxed callers are
    // rejected before dispatch rather than receiving an unrestricted remote.
    const runtime = environ.get("XDG_RUNTIME_DIR") orelse return error.NoRuntimeDirectory;
    const remote: []const u8 = environ.get("PIPEWIRE_REMOTE") orelse "pipewire-0";
    var path_buf: [std.Io.net.UnixAddress.max_len]u8 = undefined;
    const socket_path = if (std.mem.startsWith(u8, remote, "/"))
        std.fmt.bufPrint(&path_buf, "{s}", .{remote}) catch return error.SocketPathTooLong
    else
        std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ runtime, remote }) catch return error.SocketPathTooLong;
    const address = std.Io.net.UnixAddress.init(socket_path) catch return error.SocketPathTooLong;
    var stream = address.connect(server.io) catch return error.PipeWireUnavailable;
    defer stream.close(server.io);
    server.connection.reply(message, .{dbus.Fd{ .value = stream.socket.handle }}) catch {};
}
fn openUri(server: *Server, client_info: *Client, method: []const u8, args: []const dbus.Value, message: *const dbus.Message) !void {
    if (std.mem.eql(u8, method, "SchemeSupported")) {
        const app = appinfo.defaultForScheme(server.allocator, server.resources, args[0].string);
        defer if (app) |value| value.unref();
        server.connection.reply(message, .{app != null}) catch {};
        return;
    }
    const options = try dictionary(message.arena, args[2]);
    const request = try Request.create(server, client_info, "OpenURI", method, options, .uri);
    errdefer request.destroy();
    var uri: []const u8 = undefined;
    if (std.mem.eql(u8, method, "OpenURI")) {
        uri = try request.arena.allocator().dupeSentinel(u8, args[1].string, 0);
        if (std.mem.indexOfScalar(u8, uri, ':') == null) return error.InvalidUri;
    } else {
        // The handle carries the descriptor number; the message owns it, so work on a duplicate.
        const passed = args[1].fd;
        if (std.mem.indexOfScalar(i32, message.fds, passed) == null) return error.InvalidFileDescriptor;
        const fd_rc = linux.fcntl(passed, linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(fd_rc) != .SUCCESS) return error.InvalidFileDescriptor;
        const fd: linux.fd_t = @intCast(fd_rc);
        defer _ = linux.close(fd);
        const proc_path = try std.fmt.allocPrintSentinel(request.arena.allocator(), "/proc/self/fd/{d}", .{fd}, 0);
        const files = @import("desktop-paths.zig");
        const arena = request.arena.allocator();
        const target = files.readLink(arena, server.io, proc_path) catch return error.InvalidFileDescriptor;
        if (!std.mem.startsWith(u8, target, "/")) return error.InvalidFileDescriptor;
        var filename: []const u8 = target;
        if (std.mem.eql(u8, method, "OpenDirectory") and !files.isDirectory(server.io, filename)) filename = std.fs.path.dirname(filename) orelse "/";
        uri = try files.fileUri(arena, filename);
    }
    replyHandle(server, message, request.handle);
    request.launchUri(uri, null);
}
fn composeEmail(server: *Server, client_info: *Client, args: []const dbus.Value, message: *const dbus.Message) !void {
    const options = try dictionary(message.arena, args[1]);
    const request = try Request.create(server, client_info, "Email", "ComposeEmail", options, .uri);
    errdefer request.destroy();
    const uri = try Email.composeUri(request.arena.allocator(), server.io, options, message.fds);
    const token = try Email.activationToken(options);
    replyHandle(server, message, request.handle);
    request.launchUri(uri, token);
}
fn inhibit(server: *Server, client_info: *Client, args: []const dbus.Value, message: *const dbus.Message) !void {
    const flags = args[1].uint32;
    if (flags == 0 or flags & ~@as(u32, 15) != 0 or flags & 2 != 0) return error.NotSupported;
    const options = try dictionary(message.arena, args[2]);
    const request = try Request.create(server, client_info, "Inhibit", "Inhibit", options, .inhibit);
    errdefer request.destroy();
    var buffer: [64]u8 = undefined;
    var used: usize = 0;
    for ([_]u32{ 1, 4, 8 }, [_][]const u8{ "shutdown", "sleep", "idle" }) |flag, name| if (flags & flag != 0) {
        if (used != 0) {
            buffer[used] = ':';
            used += 1;
        }
        @memcpy(buffer[used..][0..name.len], name);
        used += name.len;
    };
    const why: []const u8 = if (option(options, "reason")) |reason| (if (reason == .string) reason.string else "Application requested inhibition") else "Application requested inhibition";
    request.inhibit_idle = flags & 8 != 0;
    replyHandle(server, message, request.handle);
    server.updateIdleInhibition();
    dbus_loop.request(server.allocator, server.io, server.environ, server.loop, .system, .{ .destination = "org.freedesktop.login1", .path = "/org/freedesktop/login1", .interface = "org.freedesktop.login1.Manager", .member = "Inhibit" }, .{ buffer[0..used], @as([]const u8, request.app), why, "block" }, 10000, request.cancel, &Request.inhibitorFinished, request);
}
fn network(server: *Server, client_info: *Client, method: []const u8, args: []const dbus.Value, message: *const dbus.Message) !void {
    if (std.mem.eql(u8, method, "CanReach")) {
        const host = args[0].string;
        const number = args[1].uint32;
        if (number > 65535 or host.len == 0 or host.len > 255) return error.InvalidAddress;
        _ = try cstring(message, args[0]);
        const request = try Request.create(server, client_info, "NetworkMonitor", method, portal_options.empty, .direct);
        request.invocation = server.connection.hold(message) catch |err| {
            request.destroy();
            return err;
        };
        request.reach = netmon.Reach.start(server.allocator, server.io, server.loop, server.network, host, @intCast(number), &Request.networkFinished, request) catch |err| {
            request.destroy();
            return err;
        };
        return;
    }
    const available = if (server.network) |monitor| monitor.available() else true;
    // Like GIO's netlink monitor, the routing table says nothing about metering.
    const metered = false;
    const connectivity: u32 = if (server.network) |monitor| @backingInt(monitor.connectivity()) else @backingInt(netmon.Connectivity.full);
    const connection = server.connection;
    if (std.mem.eql(u8, method, "GetAvailable")) return connection.reply(message, .{available});
    if (std.mem.eql(u8, method, "GetMetered")) return connection.reply(message, .{metered});
    if (std.mem.eql(u8, method, "GetConnectivity")) return connection.reply(message, .{connectivity});
    if (std.mem.eql(u8, method, "GetStatus")) {
        const entries = [_]Dict.Entry{ .{ .key = "available", .value = .{ .boolean = available } }, .{ .key = "metered", .value = .{ .boolean = metered } }, .{ .key = "connectivity", .value = .{ .uint32 = connectivity } } };
        return connection.reply(message, .{Dict{ .entries = &entries }});
    }
    return error.NotSupported;
}
fn replyHandle(server: *Server, message: *const dbus.Message, handle: []const u8) void {
    server.connection.reply(message, .{dbus.ObjectPath{ .value = handle }}) catch {};
}
fn methodCall(data: ?*anyopaque, message: *const dbus.Message) void {
    const server: *Server = @ptrCast(@alignCast(data));
    // Exported methods only receive arguments matching their introspected signature.
    const args = message.values() catch return server.connection.replyError(message, "org.freedesktop.portal.Error.InvalidArgument", "InvalidArguments") catch {};
    dispatch(server.environ, server, message.sender orelse "", message.interface orelse "", message.member orelse "", args, message) catch |err| {
        server.connection.replyError(message, if (err == error.SandboxedClientUnsupported) "org.freedesktop.portal.Error.NotAllowed" else if (err == error.NotSupported) "org.freedesktop.portal.Error.NotSupported" else "org.freedesktop.portal.Error.InvalidArgument", @errorName(err)) catch {};
    };
}
fn dispatch(environ: *Environment, server: *Server, sender: []const u8, interface: []const u8, method: []const u8, args: []const dbus.Value, message: *const dbus.Message) !void {
    if (server.quitting) return error.PortalStopping;
    const client_info = try server.getClient(sender);
    if (std.mem.eql(u8, interface, "org.freedesktop.host.portal.Registry")) {
        if (client_info.registered) return error.AlreadyRegistered;
        const id = args[0].string;
        if (id.len == 0 or id.len > 255 or std.mem.indexOfScalar(u8, id, '.') == null) return error.InvalidAppId;
        for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return error.InvalidAppId;
        client_info.app = try client_info.arena.allocator().dupeSentinel(u8, id, 0);
        client_info.registered = true;
        return server.connection.reply(message, .{});
    }
    if (!std.mem.startsWith(u8, interface, public)) return error.NotSupported;
    const short = interface[public.len..];
    if (std.mem.eql(u8, short, "Account")) return userInformation(server, client_info, args, message);
    if (std.mem.eql(u8, short, "FileChooser")) return chooseFile(server, client_info, method, args, message);
    if (std.mem.eql(u8, short, "Settings")) return server.settings.?.call(method, message);
    if (std.mem.eql(u8, short, "Notification")) {
        const id = try cstring(message, args[0]);
        if (std.mem.eql(u8, method, "AddNotification")) {
            try server.notifications.?.add(client_info.sender, client_info.app, id, try dictionary(message.arena, args[1]));
        } else server.notifications.?.remove(client_info.sender, id);
        return server.connection.reply(message, .{});
    }
    if (std.mem.eql(u8, short, "Email")) return composeEmail(server, client_info, args, message);
    if (std.mem.eql(u8, short, "Inhibit")) return inhibit(server, client_info, args, message);
    if (std.mem.eql(u8, short, "OpenURI")) return openUri(server, client_info, method, args, message);
    if (std.mem.eql(u8, short, "NetworkMonitor")) return network(server, client_info, method, args, message);
    if (std.mem.eql(u8, short, "ScreenCast") and std.mem.eql(u8, method, "OpenPipeWireRemote")) return openRemote(environ, server, client_info, args, message);
    if (std.mem.eql(u8, short, "Screenshot")) return screenshot(server, client_info, method, args, message);
    if (std.mem.eql(u8, short, "ScreenCast")) return screencast(server, client_info, method, args, message);
    return error.NotSupported;
}
fn getProperty(_: ?*anyopaque, _: []const u8, interface: []const u8, property: []const u8, _: std.mem.Allocator) ?dbus.Value {
    if (!std.mem.startsWith(u8, interface, public)) return null;
    const short = interface[public.len..];
    if (std.mem.eql(u8, property, "version")) {
        const version: u32 = if (std.mem.eql(u8, short, "Settings") or std.mem.eql(u8, short, "Screenshot")) 2 else if (std.mem.eql(u8, short, "ScreenCast") or std.mem.eql(u8, short, "FileChooser") or std.mem.eql(u8, short, "NetworkMonitor")) 3 else if (std.mem.eql(u8, short, "OpenURI")) 5 else if (std.mem.eql(u8, short, "Email")) 4 else 1;
        return .{ .uint32 = version };
    }
    if (std.mem.eql(u8, short, "Notification")) return .{ .array = .{ .element = "{sv}", .items = &.{} } };
    if (std.mem.eql(u8, short, "ScreenCast")) return .{ .uint32 = if (std.mem.eql(u8, property, "AvailableSourceTypes")) 1 else 3 };
    return null;
}
fn closeRequest(data: ?*anyopaque, message: *const dbus.Message) void {
    const request: *Request = @ptrCast(@alignCast(data));
    const connection = request.server.connection;
    if (!std.mem.eql(u8, request.owner, message.sender orelse "")) return errorReply(connection, message, "Request belongs to another client");
    request.close();
    connection.reply(message, .{}) catch {};
}
fn closeSessionCall(data: ?*anyopaque, message: *const dbus.Message) void {
    const session_info: *Session = @ptrCast(@alignCast(data));
    const server = session_info.server;
    if (!std.mem.eql(u8, session_info.owner, message.sender orelse "")) return errorReply(server.connection, message, "Session belongs to another client");
    server.closeSession(session_info);
    server.connection.reply(message, .{}) catch {};
}
fn quit(self: *Server) bool {
    self.quitting = true;
    return true;
}

/// The portal on a shared session connection: the shell hosts one while it
/// serves, and `desktop-zig portal` runs one on its own for tests.
pub const Service = struct {
    server: Server,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources, connection: *dbus.Connection, inactivity: ?*idle.Service) !*Service {
        const self = try allocator.create(Service);
        errdefer allocator.destroy(self);
        self.* = .{ .server = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = resources, .connection = connection, .inactivity = inactivity, .introspection = try dbus.Introspection.parse(allocator, @embedFile("desktop-portal.xml")) } };
        errdefer self.server.introspection.deinit();
        errdefer self.server.deinit();
        try self.server.start();
        if ((connection.requestName("org.freedesktop.portal.Desktop", 4) catch return error.PortalNameUnavailable) != 1) return error.PortalNameUnavailable;
        return self;
    }

    pub fn destroy(self: *Service) void {
        const allocator = self.server.allocator;
        self.server.deinit();
        self.server.introspection.deinit();
        allocator.destroy(self);
    }
};

pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources) !void {
    const source = dbus_loop.acquire(allocator, io, environ, loop, .session) catch return error.SessionBusUnavailable;
    defer dbus_loop.release(source);
    const service = try Service.create(allocator, io, environ, loop, resources, source.connection, null);
    defer service.destroy();
    const term = loop.signal(mainloop.SIGTERM, &service.server, quit);
    const interrupt = loop.signal(mainloop.SIGINT, &service.server, quit);
    defer {
        _ = loop.remove(term);
        _ = loop.remove(interrupt);
    }
    while (!service.server.quitting and !source.connection.closed) _ = loop.iteration(true);
}
