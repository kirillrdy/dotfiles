//! Native portal broker, dialogs and capture for host desktop applications.
const std = @import("std");
const linux = std.os.linux;
const mainloop = @import("desktop-loop");
const appinfo = @import("desktop-appinfo.zig");
const dbus = @import("dbus");
const dbus_loop = @import("desktop-dbus-loop.zig");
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
    arena: std.heap.ArenaAllocator,
    sender: []const u8,
    component: []const u8,
    app: []const u8,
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
        self.arena.deinit();
        self.server.allocator.destroy(self);
    }
};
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
    /// The shell's idle service; the portal fixture runs without one.
    inactivity: ?*idle.Service = null,
    /// Whether a request or a started screencast should keep the session awake.
    idle_inhibited: bool = false,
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
        item.registered = false;
        item.allocator = self.allocator;
        item.arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer item.arena.deinit();
        const alloc = item.arena.allocator();
        item.sender = try alloc.dupe(u8, sender);
        item.component = try alloc.dupeSentinel(u8, std.mem.trimStart(u8, item.sender, ":"), 0);
        for (@constCast(item.component)) |*ch| if (ch.* == '.') {
            ch.* = '_';
        };
        item.app = try std.fmt.allocPrint(alloc, "org.dotfiles.portal.client{s}", .{item.component});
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
        item.* = .{ .server = self, .arena = std.heap.ArenaAllocator.init(self.allocator), .owner = undefined, .handle = undefined };
        errdefer item.arena.deinit();
        const alloc = item.arena.allocator();
        item.owner = try alloc.dupe(u8, client_info.sender);
        item.handle = try std.fmt.allocPrint(alloc, "/org/freedesktop/portal/desktop/session/{s}/{s}", .{ client_info.component, suffix });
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
};
const Kind = enum { uri, inhibit, dialog };
const Request = struct {
    server: *Server,
    arena: std.heap.ArenaAllocator,
    owner: []const u8,
    app: []const u8,
    handle: []const u8,
    interface: []const u8,
    method: []const u8,
    session_handle: ?[]const u8 = null,
    dbus_request: ?*dbus_loop.Request = null,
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
        const item = try server.allocator.create(Request);
        errdefer server.allocator.destroy(item);
        item.* = .{ .server = server, .arena = std.heap.ArenaAllocator.init(server.allocator), .owner = undefined, .app = undefined, .handle = undefined, .interface = undefined, .method = undefined, .kind = kind };
        errdefer item.arena.deinit();
        const alloc = item.arena.allocator();
        item.owner = try alloc.dupe(u8, client_info.sender);
        item.app = try alloc.dupe(u8, client_info.app);
        item.interface = try alloc.dupe(u8, interface);
        item.method = try alloc.dupe(u8, method);
        const token = option(options, "handle_token");
        if (token) |value| if (value != .string) return error.InvalidHandleToken;
        server.serial +%= 1;
        const suffix = if (token) |value| value.string else try std.fmt.allocPrint(alloc, "request{d}", .{server.serial});
        if (!validToken(suffix)) return error.InvalidHandleToken;
        item.handle = try std.fmt.allocPrint(alloc, "/org/freedesktop/portal/desktop/request/{s}/{s}", .{ client_info.component, suffix });
        for (server.requests.items) |existing| if (std.mem.eql(u8, existing.handle, item.handle)) return error.DuplicateHandle;
        item.registration = server.connection.exportObject(item.handle, server.info(public ++ "Request"), &closeRequest, null, item) catch 0;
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
        if (self.dbus_request) |pending| {
            self.dbus_request = null;
            pending.cancel();
        }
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
        if (self.screenshot) |operation| operation.destroy();
        if (self.registration != 0) self.server.connection.unregister(self.registration);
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
        self.dbus_request = null;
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
    fn uriFinished(data: ?*anyopaque, ok: bool) void {
        const self: *Request = @ptrCast(@alignCast(data));
        self.dbus_request = null;
        defer self.destroy();
        self.respond(if (ok) 0 else 2, portal_options.empty);
    }
    /// Opens `uri` with its default handler and answers the request when it has started.
    fn launchUri(self: *Request, uri: []const u8, activation_token: ?[]const u8) void {
        appinfo.launchDefaultForUri(self.server.environ, self.server.allocator, self.server.resources, self.server.loop, uri, .{ .activation_token = activation_token, .request = &self.dbus_request }, &uriFinished, self) catch uriFinished(self, false);
    }
};

/// A string argument as a C string, allocated from the message's arena.
fn cstring(message: *const dbus.Message, value: dbus.Value) ![]const u8 {
    return message.arena.dupe(u8, value.string);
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
    request.session_handle = try request.arena.allocator().dupe(u8, session_info.handle);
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
fn openRemote(environ: *const std.process.Environ.Map, server: *Server, client_info: *Client, args: []const dbus.Value, message: *const dbus.Message) !void {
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
        uri = try request.arena.allocator().dupe(u8, args[1].string);
        if (std.mem.indexOfScalar(u8, uri, ':') == null) return error.InvalidUri;
    } else {
        // The handle carries the descriptor number; the message owns it, so work on a duplicate.
        const passed = args[1].fd;
        if (std.mem.indexOfScalar(i32, message.fds, passed) == null) return error.InvalidFileDescriptor;
        const fd_rc = linux.fcntl(passed, linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(fd_rc) != .SUCCESS) return error.InvalidFileDescriptor;
        const fd: linux.fd_t = @intCast(fd_rc);
        defer _ = linux.close(fd);
        const proc_path = try std.fmt.allocPrint(request.arena.allocator(), "/proc/self/fd/{d}", .{fd});
        const files = @import("desktop-paths.zig");
        const arena = request.arena.allocator();
        var target_buf: [std.fs.max_path_bytes]u8 = undefined;
        const target_len = std.Io.Dir.cwd().readLink(server.io, proc_path, &target_buf) catch return error.InvalidFileDescriptor;
        const target = target_buf[0..target_len];
        if (!std.mem.startsWith(u8, target, "/")) return error.InvalidFileDescriptor;
        var filename: []const u8 = target;
        if (std.mem.eql(u8, method, "OpenDirectory") and !files.isDirectory(server.io, filename)) filename = std.fs.path.dirname(filename) orelse "/";
        uri = try files.fileUri(arena, filename);
    }
    replyHandle(server, message, request.handle);
    request.launchUri(uri, null);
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
    request.dbus_request = dbus_loop.request(server.allocator, server.io, server.environ, server.loop, .system, .{ .destination = "org.freedesktop.login1", .path = "/org/freedesktop/login1", .interface = "org.freedesktop.login1.Manager", .member = "Inhibit" }, .{ buffer[0..used], @as([]const u8, request.app), why, "block" }, 10000, &Request.inhibitorFinished, request);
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
fn dispatch(environ: *const std.process.Environ.Map, server: *Server, sender: []const u8, interface: []const u8, method: []const u8, args: []const dbus.Value, message: *const dbus.Message) !void {
    if (server.quitting) return error.PortalStopping;
    const client_info = try server.getClient(sender);
    if (std.mem.eql(u8, interface, "org.freedesktop.host.portal.Registry")) {
        if (client_info.registered) return error.AlreadyRegistered;
        const id = args[0].string;
        if (id.len == 0 or id.len > 255 or std.mem.indexOfScalar(u8, id, '.') == null) return error.InvalidAppId;
        for (id) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '.' and ch != '_' and ch != '-') return error.InvalidAppId;
        client_info.app = try client_info.arena.allocator().dupe(u8, id);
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
/// The portal on a shared session connection: the shell hosts one while it
/// serves, and the portal fixture runs one on its own.
pub const Service = struct {
    server: Server,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, connection: *dbus.Connection, inactivity: ?*idle.Service) !*Service {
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

/// Fixed GNOME appearance values matching desktop.nix.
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

    fn readAll(arena: std.mem.Allocator, patterns: []const []const u8) !Namespaces {
        var out: std.ArrayList(Namespaces.Entry) = .empty;
        for (namespaces) |entry| {
            if (!matches(entry.name, patterns)) continue;
            const values = try arena.alloc(Values.Entry, entry.settings.len);
            for (values, entry.settings) |*value, setting| value.* = .{ .key = setting.key, .value = setting.value };
            try out.append(arena, .{ .key = entry.name, .value = .{ .entries = values } });
        }
        return .{ .entries = out.items };
    }

    fn call(allocator: std.mem.Allocator, connection: *dbus.Connection, method: []const u8, message: *const dbus.Message) !void {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        if (std.mem.eql(u8, method, "ReadAll")) {
            const patterns = (try message.read(struct { []const []const u8 }))[0];
            return connection.reply(message, .{try readAll(arena.allocator(), patterns)});
        }
        const args = try message.read(struct { []const u8, []const u8 });
        const value = read(args[0], args[1]) orelse return connection.replyError(message, "org.freedesktop.portal.Error.NotFound", "Requested setting not found");
        // The deprecated Read wraps the value in a second variant.
        if (std.mem.eql(u8, method, "Read")) return connection.reply(message, .{dbus.Value{ .variant = &value }});
        try connection.reply(message, .{value});
    }
};

// Screen video producer: a native PipeWire node that drives its own graph,
// starting a cycle for each captured frame. Capture and lifecycle run on the
// broker's main loop; frames are copied into PipeWire buffers on the node thread.
const Video = struct {
    const spa = @import("desktop-spa.zig");
    const Pod = @import("desktop-audio-pod.zig");
    const pipewire = @import("desktop-pipewire-node.zig");
    const Capturer = Capture.Capture;
    const Image = @import("desktop-image.zig").Image;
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
        width: u32 = 0,
        height: u32 = 0,
        failed: bool = false,
        announced: bool = false,
        ticks: u32 = 0,
        callback: *const fn (?*anyopaque, ?u32) void,
        data: ?*anyopaque,
        /// The latest frame, shared with the node thread.
        mutex: std.Io.Mutex = .init,
        image: ?Image = null,
        /// Set on the node thread when a frame does not fit its buffer.
        broken: std.atomic.Value(bool) = .init(false),

        pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, name: []const u8, cursor: bool, callback: *const fn (?*anyopaque, ?u32) void, data: ?*anyopaque) !*Stream {
            const self = try allocator.create(Stream);
            errdefer allocator.destroy(self);
            self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .name = try allocator.dupe(u8, name), .cursor = cursor, .callback = callback, .data = data };
            self.timer = loop.timeout(10, self, tick);
            return self;
        }
        pub fn destroy(self: *Stream) void {
            if (self.timer != 0) _ = self.loop.remove(self.timer);
            if (self.capture) |capture| capture.destroy();
            if (self.node) |node| node.destroy();
            if (self.image) |image| image.deinit(self.allocator);
            self.allocator.free(self.name);
            self.allocator.destroy(self);
        }
        fn captured(data: ?*anyopaque, image: ?Image) void {
            const self: *Stream = @ptrCast(@alignCast(data));
            const value = image orelse {
                self.failed = true;
                return;
            };
            if (self.node != null and (self.width != value.width or self.height != value.height)) {
                value.deinit(self.allocator);
                self.failed = true;
                return;
            }
            self.mutex.lockUncancelable(self.io);
            const old = self.image;
            self.image = value;
            self.mutex.unlock(self.io);
            if (old) |previous| previous.deinit(self.allocator);
            if (self.node == null) {
                self.width = value.width;
                self.height = value.height;
                self.start() catch {
                    self.failed = true;
                };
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
            }, .ports = &ports }, .{ .context = self, .format = &buffers, .process = &process });
        }
        fn tick(self: *Stream) bool {
            self.ticks +%= 1;
            if (self.capture == null and self.ticks >= 15) {
                self.capture = Capturer.create(self.allocator, self.io, self.environ, self.loop, self.name, self.cursor, &captured, self) catch null;
                if (self.capture == null) self.failed = true;
            }
            const state: pipewire.State = if (self.node) |node| node.state.load(.acquire) else .connecting;
            if (state == .failed or state == .finished or self.broken.load(.acquire)) self.failed = true;
            if (!self.announced and self.ticks > 1000) self.failed = true;
            if (self.failed) {
                self.timer = 0;
                self.callback(self.data, null);
                return false;
            }
            if (!self.announced and self.node != null) {
                const node = self.node.?.global_id.load(.acquire);
                if (node != spa.PW_ID_ANY) {
                    self.announced = true;
                    self.callback(self.data, node);
                    // A successful callback retains this stream in the session.
                }
            }
            if (self.announced and self.ticks % (if (state == .streaming) @as(u32, 3) else @as(u32, 100)) == 0) {
                if (!self.capture.?.busy()) self.capture.?.next(self.name, self.cursor) catch {
                    self.failed = true;
                    return true;
                };
                if (state == .streaming) self.node.?.trigger();
            }
            return true;
        }
        fn buffers(context: *anyopaque, _: u32, _: []const u8, out: []align(8) u8) ?[]const u8 {
            const self: *Stream = @ptrCast(@alignCast(context));
            var builder = Pod.Builder.init(out, spa.SPA_TYPE_OBJECT_ParamBuffers, spa.SPA_PARAM_Buffers) catch return null;
            builder.integer(spa.SPA_PARAM_BUFFERS_buffers, 4) catch return null;
            builder.integer(spa.SPA_PARAM_BUFFERS_blocks, 1) catch return null;
            builder.integer(spa.SPA_PARAM_BUFFERS_size, @intCast(self.width * self.height * 4)) catch return null;
            builder.integer(spa.SPA_PARAM_BUFFERS_stride, @intCast(self.width * 4)) catch return null;
            builder.flags(spa.SPA_PARAM_BUFFERS_dataType, 1 << spa.SPA_DATA_MemFd) catch return null;
            return builder.view().bytes;
        }
        /// Copies the latest frame into the cycle's buffer.
        fn process(context: *anyopaque, cycle: *pipewire.Cycle) void {
            const self: *Stream = @ptrCast(@alignCast(context));
            const buffer = cycle.buffers[0] orelse return;
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const image = self.image orelse return;
            const row = self.width * 4;
            const size = row * self.height;
            if (buffer.data.len < size or image.width != self.width or image.height != self.height) {
                self.broken.store(true, .release);
                return;
            }
            for (0..self.height) |y| @memcpy(buffer.data[y * row ..][0..row], image.pixels[y * image.stride ..][0..row]);
            buffer.chunk.* = .{ .offset = 0, .size = size, .stride = @intCast(row), .flags = 0 };
        }
    };
};
