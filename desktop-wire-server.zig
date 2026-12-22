const std = @import("std");
const oom = @import("desktop-loop").oom;
const mainloop = @import("desktop-loop");
const linux = std.os.linux;
const wire = @import("wayland-wire");

pub const Fd = wire.Fd;
pub const Interface = wire.Interface;
pub const Message = wire.Message;
pub const NewId = wire.NewId;
pub const new_id = wire.new_id;
const max_message = wire.max_message;
const max_fds = wire.max_fds;
const server_base = wire.server_base;
const max_pending = 4 << 20;

pub const DisplayError = struct {
    const invalid_object: u32 = 0;
    const invalid_method: u32 = 1;
    pub const no_memory: u32 = 2;
};

const Handler = *const fn (data: ?*anyopaque, request: *Request) void;
const Destructor = *const fn (data: ?*anyopaque, resource: Resource) void;

const Object = struct {
    interface: *const Interface,
    version: u32,
    data: ?*anyopaque = null,
    handler: ?Handler = null,
    destructor: ?Destructor = null,
    generation: u32 = 0,
};

pub const Resource = struct {
    client: *Client,
    id: u32,

    fn object(self: Resource) ?*Object {
        return self.client.object(self.id);
    }

    pub fn alive(self: Resource) bool {
        return self.object() != null;
    }

    pub fn version(self: Resource) u32 {
        return if (self.object()) |value| value.version else 0;
    }

    pub fn setHandler(self: Resource, data: ?*anyopaque, handler: ?Handler, destructor: ?Destructor) void {
        const value = self.object() orelse return;
        value.data = data;
        value.handler = handler;
        value.destructor = destructor;
    }

    pub fn userData(self: Resource) ?*anyopaque {
        return if (self.object()) |value| value.data else null;
    }

    pub fn destroy(self: Resource) void {
        self.client.destroyObject(self.id, true);
    }

    pub fn postError(self: Resource, code: u32, comptime format: []const u8, args: anytype) void {
        var text: [512]u8 = undefined;
        const message = std.fmt.bufPrint(&text, format, args) catch format;
        self.client.postError(self.id, code, message);
    }

    pub fn send(self: Resource, comptime opcode: u16, comptime message: Message, new_interface: ?*const Interface, args: anytype) Resource {
        return self.client.marshal(self, opcode, message, new_interface, args) catch |err| {
            self.client.fail(err);
            return .{ .client = self.client, .id = 0 };
        };
    }
};

pub const Request = struct {
    client: *Client,
    id: u32,
    opcode: u16,
    body: []const u8,
    fds: []const Fd,
    taken: usize = 0,

    fn resource(self: *Request, comptime T: type, id: u32) !T {
        if (T == Resource) return .{ .client = self.client, .id = id };
        switch (@typeInfo(T)) {
            .optional => |o| return if (id == 0) null else try self.resource(o.child, id),
            else => {
                const found = self.client.object(id) orelse return error.Protocol;
                if (found.interface != &T.interface and !std.mem.eql(u8, found.interface.name, T.interface.name)) return error.Protocol;
                return .{ .resource = .{ .client = self.client, .id = id } };
            },
        }
    }

    pub fn resolve(self: *Request, comptime T: type, id: u32, comptime _: bool) !T {
        return self.resource(T, id);
    }

    pub fn decode(self: *Request, comptime S: type, comptime signature: []const u8) !S {
        const start_taken = self.taken;
        errdefer self.taken = start_taken;
        return wire.decodePayload(S, signature, self.body, self.fds, &self.taken, self);
    }
};

pub fn Dispatcher(comptime T: type, comptime Data: type, comptime handler: fn (*Data, T, T.Request) void) type {
    return struct {
        pub fn dispatch(data: ?*anyopaque, request: *Request) void {
            const info = @typeInfo(T.Request).@"union";
            inline for (info.field_names, info.field_types, 0..) |name, Payload, opcode| {
                if (request.opcode == opcode) {
                    const payload = request.decode(Payload, T.interface.requests[opcode].signature) catch return request.client.postError(request.id, DisplayError.invalid_method, "invalid arguments");
                    const self: T = .{ .resource = .{ .client = request.client, .id = request.id } };
                    handler(@ptrCast(@alignCast(data)), self, @unionInit(T.Request, name, payload));
                    return;
                }
            }
        }
    };
}

pub fn Finalizer(comptime T: type, comptime Data: type, comptime destructor: fn (*Data, T) void) type {
    return struct {
        pub fn destroy(data: ?*anyopaque, resource: Resource) void {
            destructor(@ptrCast(@alignCast(data)), .{ .resource = resource });
        }
    };
}

const display_interface: Interface = .{ .name = "wl_display", .version = 1, .requests = &.{
    .{ .name = "sync", .signature = "n", .new_id = struct {
        fn get() *const Interface {
            return &callback_interface;
        }
    }.get },
    .{ .name = "get_registry", .signature = "n", .new_id = struct {
        fn get() *const Interface {
            return &registry_interface;
        }
    }.get },
}, .events = &.{
    .{ .name = "error", .signature = "ous" },
    .{ .name = "delete_id", .signature = "u" },
} };
const registry_interface: Interface = .{ .name = "wl_registry", .version = 1, .requests = &.{
    .{ .name = "bind", .signature = "usun" },
}, .events = &.{
    .{ .name = "global", .signature = "usu" },
    .{ .name = "global_remove", .signature = "u" },
} };
pub const callback_interface = wire.callback_interface;

pub const Global = struct {
    server: *Server,
    name: u32,
    interface: *const Interface,
    version: u32,
    data: ?*anyopaque,
    bind: *const fn (data: ?*anyopaque, resource: Resource) void,
    removed: bool = false,

    pub fn remove(self: *Global) void {
        if (self.removed) return;
        self.removed = true;
        for (self.server.clients.items) |client| {
            for (client.registries.items) |registry| {
                _ = registry.send(1, registry_interface.events[1], null, .{self.name});
            }
        }
    }

    pub fn destroy(self: *Global) void {
        self.remove();
        const server = self.server;
        for (server.globals.items, 0..) |global, index| if (global == self) {
            _ = server.globals.orderedRemove(index);
            break;
        };
        server.allocator.destroy(self);
    }
};

pub const Client = struct {
    server: *Server,
    fd: Fd,
    objects: std.ArrayList(?Object) = .empty,
    server_objects: std.ArrayList(?Object) = .empty,
    free_server_ids: std.ArrayList(u32) = .empty,
    registries: std.ArrayList(Resource) = .empty,
    in: [4 * max_message]u8 = undefined,
    in_len: usize = 0,
    in_fds: std.ArrayList(Fd) = .empty,
    out: std.ArrayList(u8) = .empty,
    out_fds: std.ArrayList(Fd) = .empty,
    closing: bool = false,
    failure: ?anyerror = null,
    generation: u32 = 0,
    writable_wait: bool = false,
    sending_fds: usize = 0,
    sending: [4096]u8 = undefined,
    sending_control: [std.Io.net.cmsg.space(max_fds * @sizeOf(Fd))]u8 align(std.Io.net.cmsg_align) = undefined,
    writer: ?std.Io.Future(void) = null,
    written: usize = 0,
    written_source: u32 = 0,
    source: u32 = 0,
    pid: i32 = 0,
    debug: bool = false,

    fn object(self: *Client, id: u32) ?*Object {
        if (id >= server_base) {
            const index = id - server_base;
            if (index >= self.server_objects.items.len) return null;
            return if (self.server_objects.items[index]) |*value| value else null;
        }
        if (id >= self.objects.items.len) return null;
        return if (self.objects.items[id]) |*value| value else null;
    }

    fn fail(self: *Client, err: anyerror) void {
        if (self.failure == null) self.failure = err;
        self.closing = true;
    }

    fn insertClient(self: *Client, id: u32, value: Object) !void {
        if (id == 0 or id >= server_base or id > self.objects.items.len) return error.Protocol;
        self.generation +%= 1;
        var stored = value;
        stored.generation = self.generation;
        if (id == self.objects.items.len) {
            try self.objects.append(self.server.allocator, stored);
        } else {
            if (self.objects.items[id] != null) return error.Protocol;
            self.objects.items[id] = stored;
        }
    }

    pub fn insertNew(self: *Client, value: Object) !u32 {
        self.generation +%= 1;
        var stored = value;
        stored.generation = self.generation;
        if (self.free_server_ids.pop()) |index| {
            self.server_objects.items[index] = stored;
            return server_base + index;
        }
        if (self.server_objects.items.len >= 0x00ffffff) return error.OutOfMemory;
        try self.server_objects.append(self.server.allocator, stored);
        return server_base + @as(u32, @intCast(self.server_objects.items.len - 1));
    }

    fn destroyObject(self: *Client, id: u32, notify: bool) void {
        const value = self.object(id) orelse return;
        const generation = value.generation;
        const destructor = value.destructor;
        const data = value.data;
        value.destructor = null;
        value.handler = null;
        if (destructor) |cb| cb(data, .{ .client = self, .id = id });
        const current = self.object(id) orelse return;
        if (current.generation != generation) return;
        for (self.registries.items, 0..) |registry, index| if (registry.id == id) {
            _ = self.registries.swapRemove(index);
            break;
        };
        if (id >= server_base) {
            self.server_objects.items[id - server_base] = null;
            self.free_server_ids.append(self.server.allocator, id - server_base) catch |err| oom(err);
        } else {
            self.objects.items[id] = null;
            if (notify and id != 1) _ = (Resource{ .client = self, .id = 1 }).send(1, display_interface.events[1], null, .{id});
        }
    }

    fn postError(self: *Client, id: u32, code: u32, message: []const u8) void {
        if (self.closing) return;
        if (self.debug) std.log.warn("wayland server: error {d} on #{d}: {s}", .{ code, id, message });
        const display: Resource = .{ .client = self, .id = 1 };
        var buffer: [max_message]u8 = undefined;
        var len: usize = 8;
        wire.put(&buffer, &len, id) catch {};
        wire.put(&buffer, &len, code) catch {};
        wire.putString(&buffer, &len, message[0..@min(message.len, 1000)]) catch {};
        self.queue(display.id, 0, buffer[0..len], &.{}) catch {};
        self.closing = true;
    }

    fn queue(self: *Client, id: u32, opcode: u16, frame: []u8, fds: []const Fd) !void {
        std.mem.writeInt(u32, frame[0..4], id, .little);
        std.mem.writeInt(u32, frame[4..8], @as(u32, @intCast(frame.len)) << 16 | opcode, .little);
        if (self.out.items.len + frame.len > max_pending) return error.OutOfMemory;
        try self.out.appendSlice(self.server.allocator, frame);
        try self.out_fds.appendSlice(self.server.allocator, fds);
        self.server.dirty = true;
    }

    fn marshal(self: *Client, resource: Resource, comptime opcode: u16, comptime message: Message, new_interface: ?*const Interface, args: anytype) !Resource {
        if (self.closing) return error.Disconnected;
        const target = self.object(resource.id) orelse return error.Protocol;
        if (message.since > target.version) return error.Protocol;
        const target_version = target.version;
        var buffer: [max_message]u8 = undefined;
        var fds: [max_fds]Fd = undefined;
        var fd_count: usize = 0;
        errdefer for (fds[0..fd_count]) |fd| {
            std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.server.loop.io);
        };
        var encode: wire.Encoder(Client) = .{ .owner = self, .new_interface = new_interface, .version = target_version };
        const len = try wire.encodeBody(message, &buffer, &fds, &fd_count, args, &encode);
        if (self.debug) trace(self.server.loop.io, "server -> ", target.interface.name, resource.id, message, buffer[8..len]);
        try self.queue(resource.id, opcode, buffer[0..len], fds[0..fd_count]);
        fd_count = 0;
        if (message.destructor) self.destroyObject(resource.id, true);
        return .{ .client = self, .id = encode.created };
    }

    fn flush(self: *Client) bool {
        if (self.writable_wait) return false;
        while (self.out.items.len > 0) {
            const fd_count = @min(self.out_fds.items.len, max_fds);
            const byte_len = if (self.out_fds.items.len > max_fds and self.out.items.len > 1) 1 else self.out.items.len;
            @memset(&self.sending_control, 0);
            const control_len = if (fd_count == 0) 0 else wire.writeFds(&self.sending_control, self.out_fds.items[0..fd_count]);
            const iov = [_]std.posix.iovec_const{.{ .base = self.out.items.ptr, .len = byte_len }};
            const header: linux.msghdr_const = .{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = if (control_len == 0) null else &self.sending_control, .controllen = @intCast(control_len), .flags = 0 };
            // std.Io has no nonblocking stream write: a zero timeout only bounds its poll.
            const sent_now = linux.sendmsg(self.fd, &header, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
            switch (linux.errno(sent_now)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => {
                    if (self.source == 0) return false;
                    const len = @min(byte_len, self.sending.len);
                    @memcpy(self.sending[0..len], self.out.items[0..len]);
                    self.writer = self.server.loop.io.concurrent(writeBlocked, .{ self, len, control_len }) catch |err| {
                        self.fail(err);
                        self.out.clearRetainingCapacity();
                        return true;
                    };
                    self.writable_wait = true;
                    self.sending_fds = fd_count;
                    return false;
                },
                else => {
                    self.fail(error.IoFailed);
                    self.out.clearRetainingCapacity();
                    return true;
                },
            }
            self.consume(sent_now, fd_count);
        }
        return true;
    }

    fn writeBlocked(self: *Client, len: usize, control_len: usize) void {
        const loop = &self.server.loop;
        var data = [_][]const u8{self.sending[0..len]};
        const result = loop.io.operate(.{ .net_write = .{ .socket_handle = self.fd, .data = &data, .control = self.sending_control[0..control_len] } }) catch return;
        self.written = result.net_write catch 0;
        self.written_source = loop.timeout(0, self, sent);
    }

    fn sent(self: *Client) bool {
        self.writer.?.await(self.server.loop.io);
        self.writer = null;
        self.written_source = 0;
        self.server.dirty = true;
        if (self.written == 0) {
            self.fail(error.Disconnected);
            return false;
        }
        self.writable_wait = false;
        self.consume(self.written, self.sending_fds);
        self.sending_fds = 0;
        return false;
    }

    fn stop(self: *Client) void {
        const loop = &self.server.loop;
        loop.cancel(&self.source);
        if (self.writer) |*writer| writer.cancel(loop.io);
        self.writer = null;
        loop.cancel(&self.written_source);
    }

    fn consume(self: *Client, count: usize, fd_count: usize) void {
        for (self.out_fds.items[0..fd_count]) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.server.loop.io);
        self.out_fds.replaceRange(self.server.allocator, 0, fd_count, &.{}) catch |err| oom(err);
        self.out.replaceRange(self.server.allocator, 0, count, &.{}) catch |err| oom(err);
    }

    fn read(self: *Client) !bool {
        if (self.in_len == self.in.len) return error.Protocol;
        try self.in_fds.ensureUnusedCapacity(self.server.allocator, max_fds);
        var data = [_][]u8{self.in[self.in_len..]};
        var control: [std.Io.net.cmsg.space(max_fds * @sizeOf(Fd))]u8 align(std.Io.net.cmsg_align) = undefined;
        const operation = self.server.loop.io.operateTimeout(.{ .net_read = .{ .socket_handle = self.fd, .data = &data, .control = &control } }, wire.immediately) catch |err| return if (err == error.Timeout) false else err;
        const received = try operation.net_read;
        wire.takeFds(&self.in_fds, control[0..received.control_len]);
        if (received.control_truncated or self.in_fds.items.len > 1024) return error.Protocol;
        if (received.data_len == 0) return error.Disconnected;
        self.in_len += received.data_len;
        return true;
    }

    fn dispatchPending(self: *Client) void {
        var offset: usize = 0;
        defer if (offset > 0) {
            const remaining = self.in_len - offset;
            if (remaining > 0) std.mem.copyForwards(u8, self.in[0..remaining], self.in[offset..self.in_len]);
            self.in_len = remaining;
        };
        while (!self.closing and self.in_len - offset >= 8) {
            const id = std.mem.readInt(u32, self.in[offset..][0..4], .little);
            const word = std.mem.readInt(u32, self.in[offset + 4 ..][0..4], .little);
            const size: usize = word >> 16;
            if (size < 8 or size > max_message or size % 4 != 0) return self.fail(error.Protocol);
            if (self.in_len - offset < size) break;
            var message: [max_message]u8 = undefined;
            @memcpy(message[0..size], self.in[offset..][0..size]);
            offset += size;
            self.deliver(id, @intCast(word & 0xffff), message[8..size]);
        }
    }

    fn deliver(self: *Client, id: u32, opcode: u16, body: []const u8) void {
        const target = self.object(id) orelse return self.postError(id, DisplayError.invalid_object, "invalid object");
        if (opcode >= target.interface.requests.len) return self.postError(id, DisplayError.invalid_method, "invalid method");
        const message = target.interface.requests[opcode];
        if (message.since > target.version) return self.postError(id, DisplayError.invalid_method, "request newer than the bound version");
        const generation = target.generation;
        const interface = target.interface;
        const version = target.version;
        var fd_count: usize = 0;
        var at: usize = 0;
        var nullable = false;
        for (message.signature) |code| {
            switch (code) {
                '?' => {
                    nullable = true;
                    continue;
                },
                'i', 'u', 'f' => {
                    if (at + 4 > body.len) return self.postError(id, DisplayError.invalid_method, "short message");
                    at += 4;
                },
                's', 'a' => {
                    if (at + 4 > body.len) return self.postError(id, DisplayError.invalid_method, "short message");
                    const len = std.mem.readInt(u32, body[at..][0..4], .little);
                    const padded = std.mem.alignForward(usize, len, 4);
                    if (len > body.len or at + 4 + padded > body.len) return self.postError(id, DisplayError.invalid_method, "short message");
                    if (code == 's') {
                        if (len == 0 and !nullable) return self.postError(id, DisplayError.invalid_method, "null string");
                        if (len > 0 and body[at + 4 + len - 1] != 0) return self.postError(id, DisplayError.invalid_method, "unterminated string");
                    }
                    at += 4 + padded;
                },
                'o' => {
                    if (at + 4 > body.len) return self.postError(id, DisplayError.invalid_method, "short message");
                    const object_id = std.mem.readInt(u32, body[at..][0..4], .little);
                    at += 4;
                    if (object_id == 0 and !nullable) return self.postError(id, DisplayError.invalid_method, "null object");
                    if (object_id != 0 and self.object(object_id) == null) return self.postError(object_id, DisplayError.invalid_object, "unknown object argument");
                },
                'n' => {
                    if (at + 4 > body.len) return self.postError(id, DisplayError.invalid_method, "short message");
                    const created = std.mem.readInt(u32, body[at..][0..4], .little);
                    at += 4;
                    if (message.new_id == null) {
                        if (created == 0 or created >= server_base or created > self.objects.items.len or (created < self.objects.items.len and self.objects.items[created] != null)) return self.postError(id, DisplayError.invalid_object, "invalid new id");
                        continue;
                    }
                    self.insertClient(created, .{ .interface = message.new_id.?(), .version = version }) catch return self.postError(id, DisplayError.invalid_object, "invalid new id");
                },
                'h' => fd_count += 1,
                else => {},
            }
            nullable = false;
        }
        if (at != body.len) return self.postError(id, DisplayError.invalid_method, "trailing bytes");
        if (fd_count > self.in_fds.items.len) return self.postError(id, DisplayError.invalid_method, "missing file descriptor");
        var fds: [max_fds]Fd = undefined;
        const fd_take = @min(fd_count, max_fds);
        @memcpy(fds[0..fd_take], self.in_fds.items[0..fd_take]);
        self.in_fds.replaceRange(self.server.allocator, 0, fd_take, &.{}) catch |err| oom(err);
        if (self.debug) trace(self.server.loop.io, "server <- ", interface.name, id, message, body);
        var request: Request = .{ .client = self, .id = id, .opcode = opcode, .body = body, .fds = fds[0..fd_take] };
        const current = self.object(id).?;
        if (current.handler) |handler| handler(current.data, &request);
        for (fds[request.taken..fd_take]) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.server.loop.io);
        if (message.destructor) {
            if (self.object(id)) |still| if (still.generation == generation) self.destroyObject(id, true);
        }
    }

    fn teardown(self: *Client) void {
        const allocator = self.server.allocator;
        var id = self.objects.items.len;
        while (id > 2) {
            id -= 1;
            self.destroyObject(@intCast(id), false);
        }
        var index = self.server_objects.items.len;
        while (index > 0) {
            index -= 1;
            self.destroyObject(server_base + @as(u32, @intCast(index)), false);
        }
        for (self.in_fds.items) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.server.loop.io);
        for (self.out_fds.items) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.server.loop.io);
        self.in_fds.deinit(allocator);
        self.out_fds.deinit(allocator);
        self.out.deinit(allocator);
        self.objects.deinit(allocator);
        self.server_objects.deinit(allocator);
        self.free_server_ids.deinit(allocator);
        self.registries.deinit(allocator);
        std.Io.File.close(.{ .handle = self.fd, .flags = .{ .nonblocking = false } }, self.server.loop.io);
    }
};

fn trace(io: std.Io, prefix: []const u8, interface: []const u8, id: u32, message: Message, body: []const u8) void {
    var line: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "{s}{s}#{d}.{s} ({d} bytes)\n", .{ prefix, interface, id, message.name, body.len }) catch return;
    std.Io.File.stderr().writeStreamingAll(io, text) catch {};
}

pub const Server = struct {
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    loop: mainloop.MainLoop,
    globals: std.ArrayList(*Global) = .empty,
    clients: std.ArrayList(*Client) = .empty,
    next_global: u32 = 1,
    serial: u32 = 0,
    listen_fd: Fd = -1,
    lock_fd: Fd = -1,
    socket_path: mainloop.Text(108) = .{},
    lock_path: mainloop.Text(113) = .{},
    socket_name: mainloop.Text(32) = .{},
    listen_source: u32 = 0,
    dirty: bool = false,
    quit: bool = false,
    debug: bool = false,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !*Server {
        const self = try allocator.create(Server);
        errdefer allocator.destroy(self);
        const debug = if (environ.get("WAYLAND_DEBUG")) |text| blk: {
            break :blk std.mem.eql(u8, text, "1") or std.mem.indexOf(u8, text, "server") != null;
        } else false;
        self.* = .{ .allocator = allocator, .environ = environ, .loop = .init(allocator, io), .debug = debug };
        return self;
    }

    pub fn disconnectAll(self: *Server) void {
        while (self.clients.items.len > 0) self.disconnect(self.clients.items[self.clients.items.len - 1]);
    }

    pub fn destroy(self: *Server) void {
        self.disconnectAll();
        self.clients.deinit(self.allocator);
        for (self.globals.items) |global| self.allocator.destroy(global);
        self.globals.deinit(self.allocator);
        const io = self.loop.io;
        self.loop.cancel(&self.listen_source);
        if (self.listen_fd >= 0) {
            std.Io.File.close(.{ .handle = self.listen_fd, .flags = .{ .nonblocking = false } }, io);
            std.Io.Dir.cwd().deleteFile(io, self.socket_path.slice()) catch {};
        }
        if (self.lock_fd >= 0) {
            std.Io.Dir.cwd().deleteFile(io, self.lock_path.slice()) catch {};
            std.Io.File.close(.{ .handle = self.lock_fd, .flags = .{ .nonblocking = false } }, io);
        }
        self.loop.deinit();
        self.allocator.destroy(self);
    }

    pub fn nextSerial(self: *Server) u32 {
        self.serial +%= 1;
        return self.serial;
    }

    pub fn createGlobal(self: *Server, interface: *const Interface, version: u32, data: ?*anyopaque, bind: *const fn (?*anyopaque, Resource) void) !*Global {
        const global = try self.allocator.create(Global);
        errdefer self.allocator.destroy(global);
        global.* = .{ .server = self, .name = self.next_global, .interface = interface, .version = version, .data = data, .bind = bind };
        self.next_global += 1;
        try self.globals.append(self.allocator, global);
        for (self.clients.items) |client| {
            for (client.registries.items) |registry| announce(registry, global);
        }
        return global;
    }

    fn announce(registry: Resource, global: *Global) void {
        _ = registry.send(0, registry_interface.events[0], null, .{ global.name, global.interface.name, global.version });
    }

    pub fn addSocketAuto(self: *Server) ![]const u8 {
        const runtime = self.environ.get("XDG_RUNTIME_DIR") orelse return error.IoFailed;
        var index: u32 = 0;
        while (index < 32) : (index += 1) {
            const name = try self.socket_name.print("wayland-{d}", .{index});
            if (self.listenOn(runtime, name)) return name else |_| {}
        }
        return error.IoFailed;
    }

    fn listenOn(self: *Server, runtime: []const u8, name: []const u8) !void {
        const io = self.loop.io;
        const lock = try self.lock_path.print("{s}/{s}.lock", .{ runtime, name });
        var lock_file = try std.Io.Dir.cwd().createFile(io, lock, .{ .read = true, .truncate = false, .permissions = .fromMode(0o660) });
        errdefer lock_file.close(io);
        if (!try lock_file.tryLock(io, .exclusive)) return error.IoFailed;
        const path = try self.socket_path.print("{s}/{s}", .{ runtime, name });
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        const address = try std.Io.net.UnixAddress.init(path);
        const net_server = try address.listen(io, .{ .kernel_backlog = 128 });
        const fd = net_server.socket.handle;
        errdefer std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.loop.io);
        self.listen_source = self.loop.accept(fd, self, acceptReady);
        self.listen_fd = fd;
        self.lock_fd = lock_file.handle;
    }

    fn acceptReady(self: *Server, fd: Fd) bool {
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        const client = self.allocator.create(Client) catch {
            file.close(self.loop.io);
            return true;
        };
        client.* = .{ .server = self, .fd = fd, .debug = self.debug };
        client.objects.appendSlice(self.allocator, &.{ null, .{ .interface = &display_interface, .version = 1, .data = client, .handler = mainloop.erase(displayRequest) } }) catch {
            client.objects.deinit(self.allocator);
            self.allocator.destroy(client);
            file.close(self.loop.io);
            return true;
        };
        var credentials: extern struct { pid: i32, uid: u32, gid: u32 } = undefined;
        var length: u32 = @sizeOf(@TypeOf(credentials));
        if (linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&credentials), &length) == 0) {
            client.pid = credentials.pid;
        }
        client.source = self.loop.watch(fd, client, clientReady);
        self.clients.append(self.allocator, client) catch {
            client.stop();
            client.objects.deinit(self.allocator);
            self.allocator.destroy(client);
            file.close(self.loop.io);
        };
        return true;
    }

    fn clientReady(client: *Client, _: Fd, events: u32) bool {
        if (events & std.posix.POLL.IN != 0) {
            while (!client.closing) {
                const more = client.read() catch |err| {
                    client.fail(err);
                    break;
                };
                if (!more) break;
                client.dispatchPending();
            }
        } else if (events & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0) {
            client.fail(error.Disconnected);
        }
        client.server.dirty = true;
        return true;
    }

    fn disconnect(self: *Server, client: *Client) void {
        client.stop();
        for (self.clients.items, 0..) |candidate, index| if (candidate == client) {
            _ = self.clients.orderedRemove(index);
            break;
        };
        client.teardown();
        self.allocator.destroy(client);
    }

    pub fn dispatch(self: *Server, timeout_ms: i32) void {
        const wake = if (timeout_ms >= 0) self.loop.timeout(@intCast(timeout_ms), {}, once) else 0;
        _ = self.loop.iteration(true);
        if (wake != 0) _ = self.loop.remove(wake);
        while (true) {
            self.dirty = false;
            var index: usize = 0;
            while (index < self.clients.items.len) {
                const client = self.clients.items[index];
                const done = client.flush();
                if (client.closing and (done or client.failure != null)) {
                    self.disconnect(client);
                    continue;
                }
                index += 1;
            }
            if (!self.dirty) break;
        }
    }

    fn once(_: void) bool {
        return false;
    }

    fn displayRequest(client: *Client, request: *Request) void {
        const created = std.mem.readInt(u32, request.body[0..4], .little);
        const callback: Resource = .{ .client = client, .id = created };
        switch (request.opcode) {
            0 => _ = callback.send(0, callback_interface.events[0], null, .{client.server.serial}),
            1 => {
                const registry = callback;
                registry.setHandler(client, mainloop.erase(registryRequest), null);
                client.registries.append(client.server.allocator, registry) catch |err| oom(err);
                for (client.server.globals.items) |global| {
                    if (!global.removed) announce(registry, global);
                }
            },
            else => {},
        }
    }

    fn registryRequest(client: *Client, request: *Request) void {
        const payload = request.decode(struct { name: u32, interface: []const u8, version: u32, id: u32 }, "usuu") catch
            return client.postError(request.id, DisplayError.invalid_method, "invalid bind");
        const global = for (client.server.globals.items) |candidate| {
            if (candidate.name == payload.name) break candidate;
        } else return client.postError(request.id, 0, "invalid global");
        if (!std.mem.eql(u8, payload.interface, global.interface.name))
            return client.postError(request.id, 0, "invalid interface for global");
        if (payload.version == 0 or payload.version > global.version)
            return client.postError(request.id, 0, "invalid version for global");
        client.insertClient(payload.id, .{ .interface = global.interface, .version = payload.version }) catch
            return client.postError(request.id, DisplayError.invalid_object, "invalid new id");
        global.bind(global.data, .{ .client = client, .id = payload.id });
    }
};

test "a request to an unknown object disconnects the client" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const server = try Server.create(std.testing.allocator, std.testing.io, &environ);
    defer server.destroy();
    var fds: [2]Fd = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    _ = server.acceptReady(fds[0]);
    try std.testing.expectEqual(@as(usize, 1), server.clients.items.len);
    defer std.Io.File.close(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, std.testing.io);
    const peer = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    try peer.writeStreamingAll(std.testing.io, std.mem.asBytes(&[_]u32{ 9, 12 << 16, 1 }));
    server.dispatch(100);
    try std.testing.expectEqual(@as(usize, 0), server.clients.items.len);
}

test "a blocked client is written by the loop until it drains" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const allocator = std.testing.allocator;
    const server = try Server.create(allocator, std.testing.io, &environ);
    defer server.destroy();
    var fds: [2]Fd = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &fds));
    defer std.Io.File.close(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, std.testing.io);
    _ = server.acceptReady(fds[0]);
    try std.testing.expectEqual(@as(usize, 1), server.clients.items.len);
    const client = server.clients.items[0];
    const display: Resource = .{ .client = client, .id = 1 };

    var queued: usize = 0;
    while (!client.writable_wait and queued < 8192) : (queued += 1) {
        _ = display.send(1, display_interface.events[1], null, .{@as(u32, 999)});
        server.dispatch(0);
    }
    try std.testing.expect(client.writable_wait);

    const peer = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    var sink: [4096]u8 = undefined;
    var sink_buffers = [_][]u8{&sink};
    while (true) _ = peer.readStreaming(std.testing.io, &sink_buffers) catch break;
    server.dispatch(100);
    while (true) _ = peer.readStreaming(std.testing.io, &sink_buffers) catch break;
    server.dispatch(100);
    try std.testing.expect(!client.writable_wait);

    const io = std.testing.io;
    const t0 = std.Io.Clock.awake.now(io);
    server.dispatch(20);
    const elapsed_ms = t0.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
    try std.testing.expect(elapsed_ms >= 15);
}

test "a client that drains once and stalls does not block the loop" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const io = std.testing.io;
    const server = try Server.create(std.testing.allocator, io, &environ);
    defer server.destroy();
    var fds: [2]Fd = undefined;
    try std.testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    _ = server.acceptReady(fds[0]);
    try std.testing.expectEqual(@as(usize, 1), server.clients.items.len);
    const client = server.clients.items[0];
    const display: Resource = .{ .client = client, .id = 1 };
    for (0..60000) |_| {
        _ = display.send(1, display_interface.events[1], null, .{@as(u32, 999)});
        server.dispatch(0);
    }
    try std.testing.expect(client.writable_wait);

    const Peer = struct {
        fn run(peer_io: std.Io, fd: Fd) void {
            var sink: [65536]u8 = undefined;
            while (linux.errno(linux.recvfrom(fd, &sink, sink.len, linux.MSG.DONTWAIT, null, null)) == .SUCCESS) {}
            peer_io.sleep(.fromMilliseconds(1000), .awake) catch {};
            std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, peer_io);
        }
    };
    var peer = try io.concurrent(Peer.run, .{ io, fds[1] });
    defer peer.await(io);
    for (0..10) |_| {
        const start = std.Io.Clock.awake.now(io);
        server.dispatch(20);
        try std.testing.expect(start.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds() < 500);
    }
}
