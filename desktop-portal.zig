//! Native portal broker, dialogs and capture for host desktop applications.
const std = @import("std");
const linux = std.os.linux;
const mainloop = @import("desktop-loop");
const appinfo = @import("desktop-appinfo.zig");
const dbus = @import("dbus");
const path = "/org/freedesktop/portal/desktop";
const public = "org.freedesktop.portal.";
const FileChooser = @import("desktop-portal-file-chooser.zig").Dialog;
const Resources = @import("desktop-resources.zig").Resources;
const Capture = @import("desktop-portal-capture.zig");
const idle = @import("desktop-idle.zig");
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
    sender: []const u8,
    component: []const u8,
    app: []const u8,
    registered: bool = false,
    fn destroy(self: *Client) void {
        self.allocator.free(self.app);
        self.allocator.free(self.component);
        self.allocator.free(self.sender);
        self.allocator.destroy(self);
    }
};
const State = enum { creating, created, selecting, selected, starting, started };
const Session = struct {
    server: *Server,
    owner: []const u8,
    handle: []const u8,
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
        self.server.allocator.free(self.handle);
        self.server.allocator.free(self.owner);
        self.server.allocator.destroy(self);
    }
};
pub const Service = Server;
const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    resources: *Resources,
    connection: *dbus.Connection,
    introspection: dbus.Introspection,
    registrations: std.ArrayList(u32) = .empty,
    subscriptions: std.ArrayList(u32) = .empty,
    clients: std.ArrayList(*Client) = .empty,
    requests: std.ArrayList(*Request) = .empty,
    sessions: std.ArrayList(*Session) = .empty,
    inactivity: ?*idle.Service = null,
    idle_inhibited: bool = false,
    serial: u64 = 0,
    quitting: bool = false,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, connection: *dbus.Connection, inactivity: ?*idle.Service) !*Server {
        const self = try allocator.create(Server);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = resources, .connection = connection, .inactivity = inactivity, .introspection = try dbus.Introspection.parse(allocator, @embedFile("desktop-portal.xml")) };
        errdefer self.introspection.deinit();
        errdefer self.deinit();
        try self.start();
        if ((connection.requestName("org.freedesktop.portal.Desktop", 4) catch return error.PortalNameUnavailable) != 1) return error.PortalNameUnavailable;
        return self;
    }

    pub fn destroy(self: *Server) void {
        const allocator = self.allocator;
        self.deinit();
        self.introspection.deinit();
        allocator.destroy(self);
    }

    fn info(self: *Server, name: []const u8) *const dbus.InterfaceInfo {
        return self.introspection.find(name).?;
    }
    fn start(self: *Server) !void {
        for (self.introspection.interfaces) |*item| {
            if (std.mem.eql(u8, item.name, public ++ "Request") or std.mem.eql(u8, item.name, public ++ "Session")) continue;
            try self.registrations.append(self.allocator, try self.connection.exportObject(path, item, mainloop.erase(methodCall), &getProperty, self));
        }
        try self.subscriptions.append(self.allocator, try self.connection.subscribe(bus, bus, "NameOwnerChanged", bus_path, mainloop.erase(ownerChanged), self));
    }
    fn deinit(self: *Server) void {
        self.quitting = true;
        for (self.subscriptions.items) |id| self.connection.unsubscribe(id);
        self.cancelRequests(null);
        while (self.requests.items.len > 0) _ = self.loop.iteration(true);
        while (self.sessions.items.len > 0) self.closeSession(self.sessions.items[0]);
        if (self.inactivity) |inactivity| inactivity.setPortalInhibited(false);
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
        const flatpak = try std.fmt.bufPrint(&buffer, "/proc/{d}/root/.flatpak-info", .{pid});
        const io = self.io;
        if (std.Io.Dir.cwd().openFile(io, flatpak, .{})) |file| {
            file.close(io);
            return error.SandboxedClientUnsupported;
        } else |err| if (err != error.FileNotFound) return error.CannotIdentifyClient;
        const environ = try std.fmt.bufPrint(&buffer, "/proc/{d}/environ", .{pid});
        const contents = @import("desktop-paths.zig").readFile(self.allocator, io, environ, 1 << 20) catch return error.CannotIdentifyClient;
        defer self.allocator.free(contents);
        var entries = std.mem.splitScalar(u8, contents, 0);
        while (entries.next()) |entry| if (std.mem.startsWith(u8, entry, "SNAP=")) return error.SandboxedClientUnsupported;
        const item = try self.allocator.create(Client);
        errdefer self.allocator.destroy(item);
        const owned_sender = try self.allocator.dupe(u8, sender);
        errdefer self.allocator.free(owned_sender);
        const component = try self.allocator.dupe(u8, std.mem.trimStart(u8, owned_sender, ":"));
        errdefer self.allocator.free(component);
        for (component) |*ch| if (ch.* == '.') {
            ch.* = '_';
        };
        const app = try std.fmt.allocPrint(self.allocator, "org.dotfiles.portal.client{s}", .{component});
        errdefer self.allocator.free(app);
        item.* = .{ .allocator = self.allocator, .sender = owned_sender, .component = component, .app = app };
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
            if (request.session_handle) |handle| self.allocator.free(handle);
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
        std.log.info("portal: idle {s}", .{if (next) "inhibited" else "released"});
        if (self.inactivity) |inactivity| inactivity.setPortalInhibited(next);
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
        const owner = try self.allocator.dupe(u8, client_info.sender);
        errdefer self.allocator.free(owner);
        const handle = try std.fmt.allocPrint(self.allocator, "/org/freedesktop/portal/desktop/session/{s}/{s}", .{ client_info.component, suffix });
        errdefer self.allocator.free(handle);
        item.* = .{ .server = self, .owner = owner, .handle = handle };
        if (self.session(item.handle, item.owner) != null) return error.DuplicateSession;
        item.registration = self.connection.exportObject(item.handle, self.info(public ++ "Session"), mainloop.erase(closeSessionCall), null, item) catch 0;
        if (item.registration == 0) return error.SessionRegistrationFailed;
        errdefer self.connection.unregister(item.registration);
        try self.sessions.append(self.allocator, item);
        return item;
    }
    fn ownerChanged(self: *Server, message: *const dbus.Message) void {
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
};
const Kind = enum { uri, inhibit, dialog };
pub const Request = struct {
    server: *Server,
    owner: []const u8,
    app: []const u8,
    handle: []const u8,
    interface: []const u8,
    method: []const u8,
    session_handle: ?[]const u8 = null,
    activation: ?*appinfo.Activation = null,
    inhibit_bus: ?*dbus.Source = null,
    inhibit_serial: u32 = 0,
    registration: u32 = 0,
    kind: Kind,
    closed: bool = false,
    inhibit_idle: bool = false,
    inhibitor_fd: i32 = -1,
    dialog: ?*FileChooser = null,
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
        const token = option(options, "handle_token");
        if (token) |value| if (value != .string) return error.InvalidHandleToken;
        server.serial +%= 1;
        var suffix_buf: [64]u8 = undefined;
        const suffix = if (token) |value| value.string else try std.fmt.bufPrint(&suffix_buf, "request{d}", .{server.serial});
        if (!validToken(suffix)) return error.InvalidHandleToken;
        const alloc = server.allocator;
        const item = try alloc.create(Request);
        errdefer alloc.destroy(item);
        const owner = try alloc.dupe(u8, client_info.sender);
        errdefer alloc.free(owner);
        const app = try alloc.dupe(u8, client_info.app);
        errdefer alloc.free(app);
        const owned_interface = try alloc.dupe(u8, interface);
        errdefer alloc.free(owned_interface);
        const owned_method = try alloc.dupe(u8, method);
        errdefer alloc.free(owned_method);
        const handle = try std.fmt.allocPrint(alloc, "/org/freedesktop/portal/desktop/request/{s}/{s}", .{ client_info.component, suffix });
        errdefer alloc.free(handle);
        item.* = .{ .server = server, .owner = owner, .app = app, .handle = handle, .interface = owned_interface, .method = owned_method, .kind = kind };
        for (server.requests.items) |existing| if (std.mem.eql(u8, existing.handle, item.handle)) return error.DuplicateHandle;
        item.registration = server.connection.exportObject(item.handle, server.info(public ++ "Request"), mainloop.erase(closeRequest), null, item) catch 0;
        if (item.registration == 0) return error.RequestRegistrationFailed;
        errdefer server.connection.unregister(item.registration);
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
        if (self.activation) |pending| {
            self.activation = null;
            pending.cancel();
            return self.destroy();
        }
        if (self.inhibit_bus) |source| {
            if (self.inhibit_serial != 0) source.connection.cancel(self.inhibit_serial);
            self.inhibit_serial = 0;
            self.inhibit_bus = null;
            dbus.release(source);
            return self.destroy();
        }
        if (self.session_handle) |handle| if (self.server.session(handle, self.owner)) |session_info| {
            session_info.pending = null;
            self.server.closeSession(session_info);
        };
        if (self.kind == .dialog) return self.destroy();
        if (self.kind == .inhibit) {
            self.inhibit_idle = false;
            self.server.updateIdleInhibition();
            if (self.inhibitor_fd >= 0) {
                std.Io.File.close(.{ .handle = self.inhibitor_fd, .flags = .{ .nonblocking = false } }, self.server.io);
                self.destroy();
            }
            return;
        }
    }
    fn destroy(self: *Request) void {
        const server = self.server;
        const had_idle = self.inhibit_idle;
        self.inhibit_idle = false;
        self.server.loop.cancel(&self.idle);
        if (self.activation) |pending| pending.cancel();
        if (self.inhibit_bus) |source| {
            if (self.inhibit_serial != 0) source.connection.cancel(self.inhibit_serial);
            dbus.release(source);
        }
        if (self.picker) |picker| picker.destroy();
        if (self.session_handle) |handle| if (self.server.session(handle, self.owner)) |session_info| {
            if (session_info.pending == self) session_info.pending = null;
        };
        if (self.dialog) |dialog| dialog.destroy();
        if (self.screenshot) |operation| operation.destroy();
        if (self.registration != 0) self.server.connection.unregister(self.registration);
        for (self.server.requests.items, 0..) |item, index| if (item == self) {
            _ = self.server.requests.swapRemove(index);
            break;
        };
        if (self.session_handle) |handle| server.allocator.free(handle);
        server.allocator.free(self.handle);
        server.allocator.free(self.method);
        server.allocator.free(self.interface);
        server.allocator.free(self.app);
        server.allocator.free(self.owner);
        server.allocator.destroy(self);
        if (had_idle) server.updateIdleInhibition();
    }
    fn respond(self: *Request, code: u32, results: Dict) void {
        if (!self.closed and !self.server.quitting) self.server.connection.emitTo(self.owner, self.handle, public ++ "Request", "Response", .{ code, results }) catch {};
    }
    fn nativeFinished(self: *Request) void {
        defer self.destroy();
        const session_info = self.server.session(self.session_handle.?, self.owner) orelse return;
        const handle = [_]Dict.Entry{.{ .key = "session_handle", .value = .{ .string = session_info.handle } }};
        if (std.mem.eql(u8, self.method, "CreateSession")) {
            session_info.state = .created;
            self.respond(0, .{ .entries = &handle });
        } else {
            session_info.state = .selected;
            self.respond(0, portal_options.empty);
        }
    }
    fn picked(self: *Request, chosen: ?Capture.Picked, _: bool) void {
        const session_info = self.server.session(self.session_handle.?, self.owner) orelse return;
        if (chosen) |output| {
            session_info.width = output.width;
            session_info.height = output.height;
            session_info.stream = Video.Stream.create(self.server.allocator, self.server.io, self.server.environ, self.server.loop, output.name, session_info.cursor, session_info) catch return streamReady(session_info, null);
        } else {
            self.respond(1, portal_options.empty);
            self.destroy();
            session_info.server.closeSession(session_info);
        }
    }
    fn streamReady(session_info: *Session, node: ?u32) void {
        const server = session_info.server;
        if (node) |id| {
            const request = session_info.pending orelse return;
            session_info.state = .started;
            server.updateIdleInhibition();
            const size = [_]dbus.Value{ .{ .int32 = session_info.width }, .{ .int32 = session_info.height } };
            const properties = [_]Dict.Entry{ .{ .key = "source_type", .value = .{ .uint32 = 1 } }, .{ .key = "size", .value = .{ .structure = &size } } };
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
    pub fn dialogFinished(self: *Request, code: u32, results: Dict) void {
        self.respond(code, results);
        self.destroy();
    }
    fn inhibitorFinished(self: *Request, reply: dbus.Reply) void {
        self.inhibit_serial = 0;
        if (self.inhibit_bus) |source| {
            self.inhibit_bus = null;
            dbus.release(source);
        }
        if (!self.closed and !self.server.quitting) switch (reply) {
            .ok => |message| if (message.read(struct { dbus.Fd })) |args| {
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
    fn uriFinished(self: *Request, ok: bool) void {
        self.activation = null;
        defer self.destroy();
        self.respond(if (ok) 0 else 2, portal_options.empty);
    }
};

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
    request.session_handle = try server.allocator.dupe(u8, session_info.handle);
    session_info.pending = request;
    if (std.mem.eql(u8, method, "Start")) {
        request.picker = try Capture.Picker.create(server.allocator, server.io, server.environ, server.loop, server.resources, client_info.app, try message.arena.dupe(u8, args[1].string), "Share your screen", false, mainloop.erase(Request.picked), request);
        session_info.state = .starting;
    } else {
        session_info.state = if (std.mem.eql(u8, method, "CreateSession")) .creating else .selecting;
        request.server.loop.later(&request.idle, request, Request.nativeFinished);
    }
    replyHandle(server, message, request.handle);
}
fn screenshot(server: *Server, client_info: *Client, method: []const u8, args: []const dbus.Value, message: *const dbus.Message) !void {
    const options = try dictionary(message.arena, args[1]);
    const request = try Request.create(server, client_info, "Screenshot", method, options, .dialog);
    errdefer request.destroy();
    request.screenshot = try Capture.Operation.create(server.allocator, server.io, server.environ, server.loop, server.resources, client_info.app, try message.arena.dupe(u8, args[0].string), method, options, request);
    replyHandle(server, message, request.handle);
}
fn chooseFile(server: *Server, client_info: *Client, method: []const u8, args: []const dbus.Value, message: *const dbus.Message) !void {
    const options = try dictionary(message.arena, args[2]);
    const request = try Request.create(server, client_info, "FileChooser", method, options, .dialog);
    errdefer request.destroy();
    request.dialog = try FileChooser.create(server.allocator, server.io, server.environ, server.loop, server.resources, method, try message.arena.dupe(u8, args[0].string), try message.arena.dupe(u8, args[1].string), options, request);
    replyHandle(server, message, request.handle);
}
fn openRemote(environ: *const std.process.Environ.Map, server: *Server, client_info: *Client, args: []const dbus.Value, message: *const dbus.Message) !void {
    const session_info = server.session(args[0].object_path, client_info.sender) orelse return error.InvalidSession;
    if (session_info.state != .started) return error.InvalidSessionState;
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
    var owned_uri: ?[]u8 = null;
    defer if (owned_uri) |u| server.allocator.free(u);
    var uri: []const u8 = undefined;
    if (std.mem.eql(u8, method, "OpenURI")) {
        uri = args[1].string;
        if (std.mem.indexOfScalar(u8, uri, ':') == null) return error.InvalidUri;
    } else {
        const passed = args[1].fd;
        if (std.mem.indexOfScalar(i32, message.fds, passed) == null) return error.InvalidFileDescriptor;
        const fd_rc = linux.fcntl(passed, linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(fd_rc) != .SUCCESS) return error.InvalidFileDescriptor;
        const fd: linux.fd_t = @intCast(fd_rc);
        defer std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, server.io);
        var proc_buf: [64]u8 = undefined;
        const proc_path = try std.fmt.bufPrint(&proc_buf, "/proc/self/fd/{d}", .{fd});
        const files = @import("desktop-paths.zig");
        var target_buf: [std.fs.max_path_bytes]u8 = undefined;
        const target_len = std.Io.Dir.cwd().readLink(server.io, proc_path, &target_buf) catch return error.InvalidFileDescriptor;
        const target = target_buf[0..target_len];
        if (!std.mem.startsWith(u8, target, "/")) return error.InvalidFileDescriptor;
        var filename: []const u8 = target;
        if (std.mem.eql(u8, method, "OpenDirectory") and !files.isDirectory(server.io, filename)) filename = std.fs.path.dirname(filename) orelse "/";
        const built = try files.fileUri(server.allocator, filename);
        owned_uri = @constCast(built);
        uri = built;
    }
    replyHandle(server, message, request.handle);
    appinfo.launchDefaultForUri(server.environ, server.allocator, server.resources, server.loop, uri, .{ .activation = &request.activation }, mainloop.erase(Request.uriFinished), request) catch Request.uriFinished(request, false);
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
    const source = dbus.acquire(server.allocator, server.io, server.environ, server.loop, .system) catch {
        request.respond(2, portal_options.empty);
        request.destroy();
        return;
    };
    request.inhibit_bus = source;
    request.inhibit_serial = source.connection.call(.{ .destination = "org.freedesktop.login1", .path = "/org/freedesktop/login1", .interface = "org.freedesktop.login1.Manager", .member = "Inhibit" }, .{ buffer[0..used], @as([]const u8, request.app), why, "block" }, 10000, mainloop.erase(Request.inhibitorFinished), request) catch {
        request.inhibit_bus = null;
        dbus.release(source);
        request.respond(2, portal_options.empty);
        request.destroy();
        return;
    };
}
fn replyHandle(server: *Server, message: *const dbus.Message, handle: []const u8) void {
    server.connection.reply(message, .{dbus.ObjectPath{ .value = handle }}) catch {};
}
fn methodCall(server: *Server, message: *const dbus.Message) void {
    const args = message.values() catch return server.connection.replyError(message, "org.freedesktop.portal.Error.InvalidArgument", "InvalidArguments") catch {};
    dispatch(server.environ, server, message.sender orelse "", message.interface orelse "", message.member orelse "", args, message) catch |err| {
        server.connection.replyError(message, if (err == error.SandboxedClientUnsupported) "org.freedesktop.portal.Error.NotAllowed" else if (err == error.NotSupported) "org.freedesktop.portal.Error.NotSupported" else "org.freedesktop.portal.Error.InvalidArgument", @errorName(err)) catch {};
    };
}
fn dispatch(environ: *const std.process.Environ.Map, server: *Server, sender: []const u8, interface: []const u8, method: []const u8, args: []const dbus.Value, message: *const dbus.Message) !void {
    if (server.quitting) return error.PortalStopping;
    const client_info = try server.getClient(sender);
    if (std.mem.eql(u8, interface, "org.freedesktop.host.portal.Registry")) {
        if (client_info.registered) return error.AlreadyRegistered;
        const id = args[0].string;
        if (id.len == 0 or id.len > 255 or std.mem.indexOfScalar(u8, id, '.') == null) return error.InvalidAppId;
        for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return error.InvalidAppId;
        const app = try client_info.allocator.dupe(u8, id);
        client_info.allocator.free(client_info.app);
        client_info.app = app;
        client_info.registered = true;
        return server.connection.reply(message, .{});
    }
    if (!std.mem.startsWith(u8, interface, public)) return error.NotSupported;
    const short = interface[public.len..];
    if (std.mem.eql(u8, short, "FileChooser")) return chooseFile(server, client_info, method, args, message);
    if (std.mem.eql(u8, short, "Settings")) return portal_settings.call(server.allocator, server.connection, method, message);
    if (std.mem.eql(u8, short, "Inhibit")) return inhibit(server, client_info, args, message);
    if (std.mem.eql(u8, short, "OpenURI")) return openUri(server, client_info, method, args, message);
    if (std.mem.eql(u8, short, "ScreenCast") and std.mem.eql(u8, method, "OpenPipeWireRemote")) return openRemote(environ, server, client_info, args, message);
    if (std.mem.eql(u8, short, "Screenshot")) return screenshot(server, client_info, method, args, message);
    if (std.mem.eql(u8, short, "ScreenCast")) return screencast(server, client_info, method, args, message);
    return error.NotSupported;
}
fn getProperty(_: ?*anyopaque, _: []const u8, interface: []const u8, property: []const u8, _: std.mem.Allocator) ?dbus.Value {
    if (!std.mem.startsWith(u8, interface, public)) return null;
    const short = interface[public.len..];
    if (std.mem.eql(u8, property, "version")) {
        const version: u32 = if (std.mem.eql(u8, short, "Settings") or std.mem.eql(u8, short, "Screenshot")) 2 else if (std.mem.eql(u8, short, "ScreenCast") or std.mem.eql(u8, short, "FileChooser")) 3 else if (std.mem.eql(u8, short, "OpenURI")) 5 else 1;
        return .{ .uint32 = version };
    }
    if (std.mem.eql(u8, short, "ScreenCast")) return .{ .uint32 = if (std.mem.eql(u8, property, "AvailableSourceTypes")) 1 else 3 };
    return null;
}
fn closeRequest(request: *Request, message: *const dbus.Message) void {
    const connection = request.server.connection;
    if (!std.mem.eql(u8, request.owner, message.sender orelse "")) return errorReply(connection, message, "Request belongs to another client");
    request.close();
    connection.reply(message, .{}) catch {};
}
fn closeSessionCall(session_info: *Session, message: *const dbus.Message) void {
    const server = session_info.server;
    if (!std.mem.eql(u8, session_info.owner, message.sender orelse "")) return errorReply(server.connection, message, "Session belongs to another client");
    server.closeSession(session_info);
    server.connection.reply(message, .{}) catch {};
}

const portal_settings = struct {
    const Setting = struct { key: []const u8, value: dbus.Value };
    const Namespace = struct { name: []const u8, settings: []const Setting };
    const namespaces = [_]Namespace{
        .{ .name = "org.freedesktop.appearance", .settings = &.{
            .{ .key = "color-scheme", .value = .{ .uint32 = 0 } },
            .{ .key = "contrast", .value = .{ .uint32 = 0 } },
        } },
        .{ .name = "org.gnome.desktop.interface", .settings = &.{
            .{ .key = "color-scheme", .value = .{ .string = "default" } },
            .{ .key = "icon-theme", .value = .{ .string = "Adwaita" } },
            .{ .key = "cursor-theme", .value = .{ .string = "Adwaita" } },
            .{ .key = "cursor-size", .value = .{ .int32 = 24 } },
            .{ .key = "font-name", .value = .{ .string = "Adwaita Sans 11" } },
            .{ .key = "document-font-name", .value = .{ .string = "Adwaita Sans 11" } },
            .{ .key = "monospace-font-name", .value = .{ .string = "Adwaita Mono 11" } },
            .{ .key = "gtk-enable-primary-paste", .value = .{ .boolean = true } },
            .{ .key = "enable-animations", .value = .{ .boolean = true } },
        } },
        .{ .name = "org.gnome.desktop.wm.preferences", .settings = &.{
            .{ .key = "button-layout", .value = .{ .string = "appmenu:close" } },
        } },
        .{ .name = "org.gnome.fontconfig", .settings = &.{
            .{ .key = "serial", .value = .{ .int32 = 0 } },
        } },
    };

    fn read(namespace: []const u8, key: []const u8) ?dbus.Value {
        for (namespaces) |entry| if (std.mem.eql(u8, entry.name, namespace)) {
            for (entry.settings) |setting| if (std.mem.eql(u8, setting.key, key)) return setting.value;
        };
        return null;
    }

    fn matches(namespace: []const u8, patterns: []const []const u8) bool {
        if (patterns.len == 0) return true;
        for (patterns) |pattern| {
            if (pattern.len == 0 or std.mem.eql(u8, pattern, namespace)) return true;
            if (std.mem.endsWith(u8, pattern, "*") and std.mem.startsWith(u8, namespace, pattern[0 .. pattern.len - 1])) return true;
        }
        return false;
    }

    const Values = dbus.Dict([]const u8, dbus.Value);
    const Namespaces = dbus.Dict([]const u8, Values);

    /// Free the result with `freeAll`.
    fn readAll(allocator: std.mem.Allocator, patterns: []const []const u8) !Namespaces {
        var out: std.ArrayList(Namespaces.Entry) = .empty;
        errdefer {
            for (out.items) |entry| allocator.free(entry.value.entries);
            out.deinit(allocator);
        }
        for (namespaces) |entry| {
            if (!matches(entry.name, patterns)) continue;
            const values = try allocator.alloc(Values.Entry, entry.settings.len);
            errdefer allocator.free(values);
            for (values, entry.settings) |*value, setting| value.* = .{ .key = setting.key, .value = setting.value };
            try out.append(allocator, .{ .key = entry.name, .value = .{ .entries = values } });
        }
        return .{ .entries = try out.toOwnedSlice(allocator) };
    }

    fn freeAll(allocator: std.mem.Allocator, all: Namespaces) void {
        for (all.entries) |entry| allocator.free(entry.value.entries);
        allocator.free(all.entries);
    }

    fn call(allocator: std.mem.Allocator, connection: *dbus.Connection, method: []const u8, message: *const dbus.Message) !void {
        if (std.mem.eql(u8, method, "ReadAll")) {
            const patterns = (try message.read(struct { []const []const u8 }))[0];
            const all = try readAll(allocator, patterns);
            defer freeAll(allocator, all);
            return connection.reply(message, .{all});
        }
        const args = try message.read(struct { []const u8, []const u8 });
        const value = read(args[0], args[1]) orelse return connection.replyError(message, "org.freedesktop.portal.Error.NotFound", "Requested setting not found");
        if (std.mem.eql(u8, method, "Read")) return connection.reply(message, .{dbus.Value{ .variant = &value }});
        try connection.reply(message, .{value});
    }
};

const Video = struct {
    const spa = @import("desktop-spa.zig");
    const Pod = @import("desktop-audio-pod.zig");
    const pipewire = @import("desktop-pipewire-node.zig");
    const Capturer = Capture.Capture;
    const Image = @import("desktop-raster.zig").Image;
    pub const Stream = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        loop: *mainloop.MainLoop,
        name: []u8,
        cursor: bool,
        capture: ?*Capturer = null,
        node: ?*pipewire.Node = null,
        timer: u32 = 0,
        deadline: u32 = 0,
        node_idle: u32 = 0,
        sync_queued: bool = false,
        width: u32 = 0,
        height: u32 = 0,
        failed: bool = false,
        announced: bool = false,
        session: *Session,
        mutex: std.Io.Mutex = .init,
        image: ?Image = null,
        broken: std.atomic.Value(bool) = .init(false),

        pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, name: []const u8, cursor: bool, session: *Session) !*Stream {
            const self = try allocator.create(Stream);
            errdefer allocator.destroy(self);
            self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .name = try allocator.dupe(u8, name), .cursor = cursor, .session = session };
            loop.after(&self.timer, 150, self, startCapture);
            loop.after(&self.deadline, 10_000, self, startupTimeout);
            return self;
        }
        pub fn destroy(self: *Stream) void {
            self.loop.cancel(&self.timer);
            self.loop.cancel(&self.deadline);
            if (self.capture) |capture| capture.destroy();
            if (self.node) |node| node.destroy();
            self.loop.cancel(&self.node_idle);
            if (self.image) |image| self.allocator.free(image.pixels);
            self.allocator.free(self.name);
            self.allocator.destroy(self);
        }
        fn fail(self: *Stream) void {
            if (self.failed) return;
            self.failed = true;
            self.loop.cancel(&self.timer);
            self.loop.cancel(&self.deadline);
            Request.streamReady(self.session, null);
        }
        fn startCapture(self: *Stream) void {
            self.capture = Capturer.create(self.allocator, self.io, self.environ, self.loop, self.name, self.cursor, mainloop.erase(captured), self) catch return self.fail();
        }
        fn startupTimeout(self: *Stream) void {
            if (!self.announced) self.fail();
        }
        fn captured(self: *Stream, image: ?Image) void {
            const value = image orelse return self.fail();
            if (self.node != null and (self.width != value.width or self.height != value.height)) {
                self.allocator.free(value.pixels);
                return self.fail();
            }
            self.mutex.lockUncancelable(self.io);
            const old = self.image;
            self.image = value;
            self.mutex.unlock(self.io);
            if (old) |previous| self.allocator.free(previous.pixels);
            if (self.node == null) {
                self.width = value.width;
                self.height = value.height;
                self.start() catch return self.fail();
            } else if (self.announced) {
                self.scheduleCapture();
            }
        }
        fn start(self: *Stream) !void {
            var bytes: [512]u8 align(8) = undefined;
            var format = try Pod.Builder.init(&bytes, spa.SPA_TYPE_OBJECT_Format, spa.SPA_PARAM_EnumFormat);
            try format.identifier(spa.SPA_FORMAT_mediaType, spa.SPA_MEDIA_TYPE_video);
            try format.identifier(spa.SPA_FORMAT_mediaSubtype, spa.SPA_MEDIA_SUBTYPE_raw);
            try format.identifier(spa.SPA_FORMAT_VIDEO_format, if (@import("builtin").cpu.arch.endian() == .little) spa.SPA_VIDEO_FORMAT_BGRx else spa.SPA_VIDEO_FORMAT_xRGB);
            try format.pair(spa.SPA_FORMAT_VIDEO_size, spa.SPA_TYPE_Rectangle, self.width, self.height);
            try format.pair(spa.SPA_FORMAT_VIDEO_framerate, spa.SPA_TYPE_Fraction, 30, 1);
            const ports = [_]pipewire.PortSpec{.{ .enum_format = format.view().bytes, .properties = &.{.{ "port.name", "output" }} }};
            self.node = try pipewire.Node.create(self.allocator, self.io, self.environ, .{ .properties = &.{
                .{ "media.type", "Video" },
                .{ "media.category", "Capture" },
                .{ "media.role", "Screen" },
                .{ "media.class", "Video/Source" },
                .{ "node.name", "desktop-screen" },
                .{ "node.description", self.name },
                .{ "node.driver", "true" },
            }, .ports = &ports }, .{ .context = self, .format = mainloop.erase(buffers), .process = mainloop.erase(process), .changed = mainloop.erase(nodeChanged) });
        }
        fn nodeChanged(self: *Stream) void {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (!self.sync_queued) {
                self.sync_queued = true;
                self.node_idle = self.loop.idle(self, syncNode);
            }
        }
        fn syncNode(self: *Stream) bool {
            self.mutex.lockUncancelable(self.io);
            self.sync_queued = false;
            self.node_idle = 0;
            self.mutex.unlock(self.io);
            if (self.failed) return false;
            const node = self.node orelse return false;
            const state = node.state.load(.acquire);
            if (state == .failed or state == .finished or self.broken.load(.acquire)) {
                self.fail();
                return false;
            }
            if (!self.announced) {
                const id = node.global_id.load(.acquire);
                if (id != spa.PW_ID_ANY) {
                    self.announced = true;
                    self.loop.cancel(&self.deadline);
                    Request.streamReady(self.session, id);
                    self.scheduleCapture();
                }
            } else {
                self.scheduleCapture();
            }
            return false;
        }
        fn scheduleCapture(self: *Stream) void {
            if (self.failed or !self.announced) return;
            const state = if (self.node) |node| node.state.load(.acquire) else .connecting;
            self.loop.after(&self.timer, if (state == .streaming) 33 else 1000, self, captureNext);
        }
        fn captureNext(self: *Stream) void {
            if (self.failed or !self.announced) return;
            const node = self.node orelse return;
            const state = node.state.load(.acquire);
            if (state == .failed or state == .finished or self.broken.load(.acquire)) return self.fail();
            if (self.capture) |capture| {
                if (!capture.busy()) capture.next(self.name, self.cursor) catch return self.fail();
            }
            if (state == .streaming) node.trigger();
            self.scheduleCapture();
        }
        fn buffers(self: *Stream, _: u32, _: []const u8, out: []align(8) u8) ?[]const u8 {
            var builder = Pod.Builder.init(out, spa.SPA_TYPE_OBJECT_ParamBuffers, spa.SPA_PARAM_Buffers) catch return null;
            builder.integer(spa.SPA_PARAM_BUFFERS_buffers, 4) catch return null;
            builder.integer(spa.SPA_PARAM_BUFFERS_blocks, 1) catch return null;
            builder.integer(spa.SPA_PARAM_BUFFERS_size, @intCast(self.width * self.height * 4)) catch return null;
            builder.integer(spa.SPA_PARAM_BUFFERS_stride, @intCast(self.width * 4)) catch return null;
            builder.flags(spa.SPA_PARAM_BUFFERS_dataType, 1 << spa.SPA_DATA_MemFd) catch return null;
            return builder.view().bytes;
        }
        fn process(self: *Stream, cycle: *pipewire.Cycle) void {
            const buffer = cycle.buffers[0] orelse return;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const image = self.image orelse return;
            const row = self.width * 4;
            const size = row * self.height;
            if (buffer.data.len < size or image.width != self.width or image.height != self.height) {
                self.broken.store(true, .release);
                if (!self.sync_queued) {
                    self.sync_queued = true;
                    self.node_idle = self.loop.idle(self, syncNode);
                }
                return;
            }
            for (0..self.height) |y| @memcpy(buffer.data[y * row ..][0..row], image.pixels[y * image.stride ..][0..row]);
            buffer.chunk.* = .{ .offset = 0, .size = size, .stride = @intCast(row), .flags = 0 };
        }
    };
};
