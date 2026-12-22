const std = @import("std");
const oom = @import("desktop-loop").oom;
const mainloop = @import("desktop-loop");
const linux = std.os.linux;
const cmsg = std.Io.net.cmsg;
const cmsg_align = std.Io.net.cmsg_align;

pub const Fd = i32;

pub const Message = struct {
    name: []const u8,
    signature: []const u8,
    since: u32 = 1,
    destructor: bool = false,
    new_id: ?*const fn () *const Interface = null,
};

pub const Interface = struct {
    name: []const u8,
    version: u32,
    requests: []const Message,
    events: []const Message,
};

pub const NewId = struct {};
pub const new_id: NewId = .{};

const Handler = *const fn (data: ?*anyopaque, incoming: *Incoming) void;

const Object = struct {
    interface: *const Interface,
    version: u32,
    data: ?*anyopaque = null,
    handler: ?Handler = null,
    live: bool = true,
};

pub const server_base: u32 = 0xff000000;
pub const max_message = 4096;
pub const max_fds = 28;

pub const Proxy = struct {
    connection: *Connection,
    id: u32,

    pub fn version(self: Proxy) u32 {
        const object = self.connection.object(self.id) orelse return 0;
        return object.version;
    }

    pub fn listen(self: Proxy, comptime T: type, comptime Data: type, data: *Data, comptime handler: fn (*Data, T, T.Event) void) void {
        const object = self.connection.object(self.id) orelse return;
        object.data = data;
        object.handler = &Dispatcher(T, Data, handler).dispatch;
    }

    pub fn forget(self: Proxy) void {
        self.connection.retire(self.id);
    }

    pub fn send(self: Proxy, comptime opcode: u16, comptime message: Message, new_interface: ?*const Interface, bind_version: ?u32, args: anytype) Proxy {
        return self.connection.marshal(self, opcode, message, new_interface, bind_version, args) catch |err| {
            self.connection.fail(err);
            return .{ .connection = self.connection, .id = 0 };
        };
    }
};

const Incoming = struct {
    connection: *Connection,
    id: u32,
    opcode: u16,
    body: []const u8,
    fds: []const Fd,
    taken: usize = 0,

    fn object(self: *Incoming, comptime T: type, id: u32) T {
        if (T == Proxy) return .{ .connection = self.connection, .id = id };
        switch (@typeInfo(T)) {
            .optional => |o| return if (id == 0) null else self.object(o.child, id),
            else => return .{ .proxy = .{ .connection = self.connection, .id = id } },
        }
    }

    fn resolve(self: *Incoming, comptime T: type, id: u32, comptime nullable: bool) !T {
        if (id == 0 and !nullable) return error.Protocol;
        return self.object(T, id);
    }

    fn decode(self: *Incoming, comptime S: type, comptime signature: []const u8) !S {
        return decodePayload(S, signature, self.body, self.fds, &self.taken, self);
    }
};

fn Dispatcher(comptime T: type, comptime Data: type, comptime handler: fn (*Data, T, T.Event) void) type {
    return struct {
        fn dispatch(data: ?*anyopaque, incoming: *Incoming) void {
            const info = @typeInfo(T.Event).@"union";
            inline for (info.field_names, info.field_types, 0..) |name, Payload, opcode| {
                if (incoming.opcode == opcode) {
                    const payload = incoming.decode(Payload, T.interface.events[opcode].signature) catch |err| return incoming.connection.fail(err);
                    const self: T = .{ .proxy = .{ .connection = incoming.connection, .id = incoming.id } };
                    handler(@ptrCast(@alignCast(data)), self, @unionInit(T.Event, name, payload));
                    return;
                }
            }
        }
    };
}

const display_interface: Interface = .{ .name = "wl_display", .version = 1, .requests = &.{
    .{ .name = "sync", .signature = "n", .new_id = struct {
        fn get() *const Interface {
            return &callback_interface;
        }
    }.get },
    .{ .name = "get_registry", .signature = "n" },
}, .events = &.{
    .{ .name = "error", .signature = "ous" },
    .{ .name = "delete_id", .signature = "u" },
} };
pub const callback_interface: Interface = .{ .name = "wl_callback", .version = 1, .requests = &.{}, .events = &.{
    .{ .name = "done", .signature = "u", .destructor = true },
} };

pub const Connection = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    fd: Fd,
    client: std.ArrayList(?Object) = .empty,
    server: std.ArrayList(?Object) = .empty,
    free: std.ArrayList(u32) = .empty,
    out: [4 * max_message]u8 = undefined,
    out_len: usize = 0,
    out_fds: [max_fds]Fd = undefined,
    out_fd_count: usize = 0,
    in: [4 * max_message]u8 = undefined,
    in_len: usize = 0,
    in_fds: std.ArrayList(Fd) = .empty,
    failure: ?anyerror = null,
    debug: bool = false,

    pub fn connect(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !*Connection {
        if (environ.get("WAYLAND_SOCKET")) |value| {
            const fd = try std.fmt.parseInt(Fd, value, 10);
            if (linux.errno(linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC)) != .SUCCESS) return error.ConnectionFailed;
            return fromFd(allocator, io, environ, fd);
        }
        const socket_name: []const u8 = environ.get("WAYLAND_DISPLAY") orelse "wayland-0";
        var path_buf: [std.Io.net.UnixAddress.max_len]u8 = undefined;
        const socket_path = if (socket_name.len > 0 and socket_name[0] == '/')
            socket_name
        else blk: {
            const runtime = environ.get("XDG_RUNTIME_DIR") orelse return error.ConnectionFailed;
            break :blk try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ runtime, socket_name });
        };
        const address = try std.Io.net.UnixAddress.init(socket_path);
        const stream = try address.connect(io);
        const fd = stream.socket.handle;
        errdefer std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, io);
        return fromFd(allocator, io, environ, fd);
    }

    pub fn fromFd(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, fd: Fd) !*Connection {
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS) return error.ConnectionFailed;
        if (linux.errno(linux.fcntl(fd, linux.F.SETFL, flags & ~@as(usize, @as(u32, @bitCast(linux.O{ .NONBLOCK = true }))))) != .SUCCESS) return error.ConnectionFailed;
        const self = try allocator.create(Connection);
        errdefer allocator.destroy(self);
        const debug = if (environ.get("WAYLAND_DEBUG")) |text| blk: {
            break :blk std.mem.eql(u8, text, "1") or std.mem.indexOf(u8, text, "client") != null;
        } else false;
        self.* = .{ .allocator = allocator, .io = io, .fd = fd, .debug = debug };
        try self.client.appendSlice(allocator, &.{ null, .{ .interface = &display_interface, .version = 1, .data = self, .handler = mainloop.erase(displayEvent) } });
        return self;
    }

    pub fn deinit(self: *Connection) void {
        for (self.in_fds.items) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.io);
        for (self.out_fds[0..self.out_fd_count]) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.io);
        self.in_fds.deinit(self.allocator);
        self.client.deinit(self.allocator);
        self.server.deinit(self.allocator);
        self.free.deinit(self.allocator);
        std.Io.File.close(.{ .handle = self.fd, .flags = .{ .nonblocking = false } }, self.io);
        self.allocator.destroy(self);
    }

    pub fn display(self: *Connection) Proxy {
        return .{ .connection = self, .id = 1 };
    }

    pub fn getFd(self: *const Connection) Fd {
        return self.fd;
    }

    fn fail(self: *Connection, err: anyerror) void {
        if (self.failure == null) self.failure = err;
    }

    fn object(self: *Connection, id: u32) ?*Object {
        if (id >= server_base) {
            const index = id - server_base;
            if (index >= self.server.items.len) return null;
            return if (self.server.items[index]) |*value| value else null;
        }
        if (id >= self.client.items.len) return null;
        return if (self.client.items[id]) |*value| value else null;
    }

    pub fn insertNew(self: *Connection, value: Object) !u32 {
        if (self.free.pop()) |id| {
            self.client.items[id] = value;
            return id;
        }
        try self.client.append(self.allocator, value);
        return @intCast(self.client.items.len - 1);
    }

    fn retire(self: *Connection, id: u32) void {
        const value = self.object(id) orelse return;
        value.live = false;
        value.handler = null;
        value.data = null;
    }

    fn marshal(self: *Connection, proxy: Proxy, comptime opcode: u16, comptime message: Message, new_interface: ?*const Interface, bind_version: ?u32, args: anytype) !Proxy {
        if (self.failure) |err| return err;
        const target = self.object(proxy.id) orelse return error.Protocol;
        if (!target.live) return error.Protocol;
        if (message.since > target.version) return error.Protocol;
        const target_interface = target.interface;
        const target_version = target.version;
        var buffer: [max_message]u8 = undefined;
        var fds: [max_fds]Fd = undefined;
        var fd_count: usize = 0;
        errdefer for (fds[0..fd_count]) |fd| {
            std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.io);
        };
        var encode: Encoder(Connection) = .{ .owner = self, .new_interface = new_interface, .version = bind_version orelse target_version };
        const len = try encodeBody(message, &buffer, &fds, &fd_count, args, &encode);
        std.mem.writeInt(u32, buffer[0..4], proxy.id, .little);
        std.mem.writeInt(u32, buffer[4..8], @as(u32, @intCast(len)) << 16 | opcode, .little);
        if (self.debug) self.trace(" -> ", target_interface.name, proxy.id, message, buffer[8..len]);
        if (self.out_len + len > self.out.len or self.out_fd_count + fd_count > max_fds) try self.flush();
        @memcpy(self.out[self.out_len..][0..len], buffer[0..len]);
        self.out_len += len;
        @memcpy(self.out_fds[self.out_fd_count..][0..fd_count], fds[0..fd_count]);
        self.out_fd_count += fd_count;
        if (message.destructor) self.retire(proxy.id);
        return .{ .connection = self, .id = encode.created };
    }

    pub fn flush(self: *Connection) !void {
        if (self.failure) |err| return err;
        while (self.out_len > 0) {
            var control: [cmsg.space(max_fds * @sizeOf(Fd))]u8 align(cmsg_align) = @splat(0);
            const control_len = if (self.out_fd_count == 0) 0 else writeFds(&control, self.out_fds[0..self.out_fd_count]);
            var data = [_][]const u8{self.out[0..self.out_len]};
            const sent = (try self.io.operate(.{ .net_write = .{ .socket_handle = self.fd, .data = &data, .control = control[0..control_len] } })).net_write catch |err| return self.broken(err);
            for (self.out_fds[0..self.out_fd_count]) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.io);
            self.out_fd_count = 0;
            const count: usize = @intCast(sent);
            std.mem.copyForwards(u8, self.out[0 .. self.out_len - count], self.out[count..self.out_len]);
            self.out_len -= count;
        }
    }

    fn broken(self: *Connection, err: anyerror) anyerror {
        self.fail(err);
        return err;
    }

    pub fn read(self: *Connection, timeout: std.Io.Timeout) !bool {
        if (self.failure) |err| return err;
        if (self.in_len == self.in.len) return self.broken(error.Protocol);
        self.in_fds.ensureUnusedCapacity(self.allocator, max_fds) catch |err| return self.broken(err);
        var data = [_][]u8{self.in[self.in_len..]};
        var control: [cmsg.space(max_fds * @sizeOf(Fd))]u8 align(cmsg_align) = undefined;
        const operation = self.io.operateTimeout(.{ .net_read = .{ .socket_handle = self.fd, .data = &data, .control = &control } }, timeout) catch |err| return switch (err) {
            error.Timeout => false,
            error.Canceled => error.Canceled,
            error.ConcurrencyUnavailable => self.broken(err),
        };
        const received = operation.net_read catch |err| return self.broken(err);
        takeFds(&self.in_fds, control[0..received.control_len]);
        if (received.control_truncated) return self.broken(error.Protocol);
        if (received.data_len == 0) return self.broken(error.ConnectionClosed);
        self.in_len += received.data_len;
        return true;
    }

    pub fn dispatchPending(self: *Connection) !void {
        while (self.failure == null and self.in_len >= 8) {
            const id = std.mem.readInt(u32, self.in[0..4], .little);
            const word = std.mem.readInt(u32, self.in[4..8], .little);
            const size: usize = word >> 16;
            if (size < 8 or size > max_message or size % 4 != 0) return self.broken(error.Protocol);
            if (self.in_len < size) break;
            var message: [max_message]u8 = undefined;
            @memcpy(message[0..size], self.in[0..size]);
            std.mem.copyForwards(u8, self.in[0 .. self.in_len - size], self.in[size..self.in_len]);
            self.in_len -= size;
            try self.deliver(id, @intCast(word & 0xffff), message[8..size]);
        }
        if (self.failure) |err| return err;
    }

    fn deliver(self: *Connection, id: u32, opcode: u16, body: []const u8) !void {
        const target = self.object(id) orelse return self.broken(error.Protocol);
        if (opcode >= target.interface.events.len) return self.broken(error.Protocol);
        const event = target.interface.events[opcode];
        var fd_count: usize = 0;
        var at: usize = 0;
        var nullable = false;
        for (event.signature) |code| {
            switch (code) {
                '?' => {
                    nullable = true;
                    continue;
                },
                'i', 'u', 'f', 'o' => at += 4,
                's', 'a' => {
                    if (at + 4 > body.len) return self.broken(error.Protocol);
                    at += 4 + std.mem.alignForward(usize, std.mem.readInt(u32, body[at..][0..4], .little), 4);
                },
                'n' => {
                    if (at + 4 > body.len) return self.broken(error.Protocol);
                    const created = std.mem.readInt(u32, body[at..][0..4], .little);
                    at += 4;
                    if (created == 0 and nullable) continue;
                    if (created < server_base) return self.broken(error.Protocol);
                    const interface = (event.new_id orelse return self.broken(error.Protocol))();
                    const index = created - server_base;
                    while (self.server.items.len <= index) try self.server.append(self.allocator, null);
                    self.server.items[index] = .{ .interface = interface, .version = target.version };
                },
                'h' => fd_count += 1,
                else => return self.broken(error.Protocol),
            }
            nullable = false;
        }
        if (at > body.len or fd_count > self.in_fds.items.len) return self.broken(error.Protocol);
        var fds: [max_fds]Fd = undefined;
        if (fd_count > max_fds) return self.broken(error.Protocol);
        @memcpy(fds[0..fd_count], self.in_fds.items[0..fd_count]);
        std.mem.copyForwards(Fd, self.in_fds.items[0 .. self.in_fds.items.len - fd_count], self.in_fds.items[fd_count..]);
        self.in_fds.items.len -= fd_count;
        if (self.debug) self.trace(if (target.live) "" else "discarded ", target.interface.name, id, event, body);
        var incoming: Incoming = .{ .connection = self, .id = id, .opcode = opcode, .body = body, .fds = fds[0..fd_count] };
        if (target.live) if (target.handler) |handler| handler(target.data, &incoming);
        for (fds[incoming.taken..fd_count]) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.io);
        if (event.destructor) self.retire(id);
    }

    fn trace(self: *Connection, prefix: []const u8, interface: []const u8, id: u32, message: Message, body: []const u8) void {
        var line: [2048]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&line);
        const now: u64 = @intCast(std.Io.Clock.real.now(self.io).toMilliseconds());
        writer.print("[{d:>7}.{d:0>3}] {s}{s}#{d}.{s}(", .{ (now / 1000) % 10_000_000, now % 1000, prefix, interface, id, message.name }) catch {};
        var at: usize = 0;
        var first = true;
        for (message.signature) |code| {
            if (code == '?') continue;
            if (!first) writer.writeAll(", ") catch {};
            first = false;
            const word = if (code != 'h' and at + 4 <= body.len) std.mem.readInt(u32, body[at..][0..4], .little) else 0;
            switch (code) {
                'i' => writer.print("{d}", .{@as(i32, @bitCast(word))}) catch {},
                'u' => writer.print("{d}", .{word}) catch {},
                'f' => writer.print("{d:.6}", .{@as(f64, @floatFromInt(@as(i32, @bitCast(word)))) / 256}) catch {},
                's' => if (word == 0) writer.writeAll("nil") catch {} else writer.print("\"{s}\"", .{body[at + 4 ..][0 .. word - 1]}) catch {},
                'a' => writer.print("array[{d}]", .{word}) catch {},
                'o', 'n' => if (word == 0) writer.writeAll("nil") catch {} else {
                    if (code == 'n') writer.writeAll("new id ") catch {};
                    const name = if (self.object(word)) |value| value.interface.name else "[unknown]";
                    writer.print("{s}#{d}", .{ name, word }) catch {};
                },
                'h' => writer.writeAll("fd") catch {},
                else => {},
            }
            at += switch (code) {
                's', 'a' => 4 + std.mem.alignForward(usize, word, 4),
                'h' => 0,
                else => 4,
            };
        }
        writer.writeAll(")\n") catch {};
        std.Io.File.stderr().writeStreamingAll(self.io, writer.buffered()) catch {};
    }

    fn displayEvent(self: *Connection, incoming: *Incoming) void {
        switch (incoming.opcode) {
            0 => {
                const payload = incoming.decode(struct { object: Proxy, code: u32, message: []const u8 }, "ous") catch return self.fail(error.Protocol);
                const name = if (self.object(payload.object.id)) |value| value.interface.name else "unknown";
                std.log.warn("wayland: {s}@{d}: error {d}: {s}", .{ name, payload.object.id, payload.code, payload.message });
                self.fail(error.Protocol);
            },
            1 => {
                const payload = incoming.decode(struct { id: u32 }, "u") catch return self.fail(error.Protocol);
                if (payload.id < server_base and payload.id > 1 and payload.id < self.client.items.len and self.client.items[payload.id] != null) {
                    self.client.items[payload.id] = null;
                    self.free.append(self.allocator, payload.id) catch |err| oom(err);
                }
            },
            else => {},
        }
    }

    pub fn readAndDispatch(self: *Connection) !void {
        while (try self.read(immediately)) {}
        try self.dispatchPending();
        try self.flush();
    }

    pub fn dispatch(self: *Connection) !void {
        try self.flush();
        try self.dispatchPending();
        _ = try self.read(.none);
        try self.dispatchPending();
    }

    pub fn roundtrip(self: *Connection) !void {
        var done = false;
        const callback = try self.marshal(self.display(), 0, display_interface.requests[0], &callback_interface, null, .{new_id});
        const object_ = self.object(callback.id).?;
        object_.data = &done;
        object_.handler = mainloop.erase(struct {
            fn handle(flag: *bool, _: *Incoming) void {
                flag.* = true;
            }
        }.handle);
        while (!done) try self.dispatch();
    }
};

pub const immediately: std.Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };

pub fn writeFds(control: []align(cmsg_align) u8, fds: []const Fd) usize {
    const header: *align(cmsg_align) std.posix.cmsghdr = @ptrCast(control.ptr);
    header.* = .{ .len = cmsg.len(fds.len * @sizeOf(Fd)), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
    @memcpy(std.mem.bytesAsSlice(Fd, cmsg.data(header)), fds);
    return cmsg.space(fds.len * @sizeOf(Fd));
}

/// Appends the descriptors of every SCM_RIGHTS message in `control`; `fds`
/// must have room for as many as the control buffer can hold.
pub fn takeFds(fds: *std.ArrayList(Fd), control: []align(cmsg_align) u8) void {
    var messages: cmsg.Iterator = .{ .control = control };
    while (messages.next()) |message| if (message.header.level == linux.SOL.SOCKET and message.header.type == linux.SCM.RIGHTS) {
        fds.appendSliceAssumeCapacity(std.mem.bytesAsSlice(Fd, message.data));
    };
}

pub fn Encoder(comptime Owner: type) type {
    return struct {
        owner: *Owner,
        new_interface: ?*const Interface,
        version: u32,
        created: u32 = 0,
        pub fn id(_: *@This(), value: anytype) u32 {
            return objectId(value);
        }
        pub fn newId(self: *@This(), comptime msg: Message) !u32 {
            const interface = self.new_interface orelse (msg.new_id orelse return error.Protocol)();
            self.created = try self.owner.insertNew(.{ .interface = interface, .version = self.version });
            return self.created;
        }
    };
}

fn objectId(value: anytype) u32 {
    const T = @TypeOf(value);
    if (T == @TypeOf(null)) return 0;
    if (@typeInfo(T) == .optional) return if (value) |inner| objectId(inner) else 0;
    if (@hasField(T, "id")) return value.id;
    return if (@hasField(T, "proxy")) value.proxy.id else value.resource.id;
}

fn readWord(body: []const u8, at: *usize) !u32 {
    if (at.* + 4 > body.len) return error.Protocol;
    defer at.* += 4;
    return std.mem.readInt(u32, body[at.*..][0..4], .little);
}

pub fn readBytes(body: []const u8, at: *usize) ![]const u8 {
    const len = try readWord(body, at);
    const padded = std.mem.alignForward(usize, len, 4);
    if (at.* + padded > body.len) return error.Protocol;
    defer at.* += padded;
    return body[at.*..][0..len];
}

pub fn put(buffer: *[max_message]u8, len: *usize, value: u32) !void {
    if (len.* + 4 > buffer.len) return error.Protocol;
    std.mem.writeInt(u32, buffer[len.*..][0..4], value, .little);
    len.* += 4;
}

pub fn putString(buffer: *[max_message]u8, len: *usize, value: anytype) !void {
    const T = @TypeOf(value);
    const text: ?[]const u8 = switch (@typeInfo(T)) {
        .optional => if (value) |inner| inner else null,
        .null => null,
        else => value,
    };
    const bytes = text orelse return put(buffer, len, 0);
    const padded = std.mem.alignForward(usize, bytes.len + 1, 4);
    if (len.* + 4 + padded > buffer.len) return error.Protocol;
    try put(buffer, len, @intCast(bytes.len + 1));
    @memset(buffer[len.*..][0..padded], 0);
    @memcpy(buffer[len.*..][0..bytes.len], bytes);
    len.* += padded;
}

pub fn decodePayload(comptime S: type, comptime signature: []const u8, body: []const u8, fds: []const Fd, taken: *usize, context: anytype) !S {
    var result: S = undefined;
    const info = @typeInfo(S).@"struct";
    var at: usize = 0;
    comptime var field = 0;
    comptime var nullable = false;
    inline for (signature) |code| {
        if (code == '?') {
            nullable = true;
            continue;
        }
        const name = info.field_names[field];
        const T = info.field_types[field];
        switch (code) {
            'i' => @field(result, name) = @bitCast(try readWord(body, &at)),
            'u' => @field(result, name) = try readWord(body, &at),
            'f' => @field(result, name) = @as(f64, @floatFromInt(@as(i32, @bitCast(try readWord(body, &at))))) / 256,
            's' => {
                const value = try readBytes(body, &at);
                if (value.len == 0) {
                    if (!nullable) return error.Protocol;
                    @field(result, name) = if (@typeInfo(T) == .optional) null else "";
                } else {
                    if (value[value.len - 1] != 0) return error.Protocol;
                    @field(result, name) = value[0 .. value.len - 1];
                }
            },
            'a' => @field(result, name) = try readBytes(body, &at),
            'o', 'n' => @field(result, name) = try context.resolve(T, try readWord(body, &at), nullable),
            'h' => {
                if (taken.* >= fds.len) return error.Protocol;
                @field(result, name) = fds[taken.*];
                taken.* += 1;
            },
            else => @compileError("unknown signature code"),
        }
        field += 1;
        nullable = false;
    }
    comptime std.debug.assert(field == info.field_names.len);
    return result;
}

pub fn encodeBody(comptime message: Message, buffer: *[max_message]u8, fds: *[max_fds]Fd, fd_count: *usize, args: anytype, context: anytype) !usize {
    var len: usize = 8;
    const fields = @typeInfo(@TypeOf(args)).@"struct".field_names;
    comptime var field = 0;
    inline for (message.signature) |code| {
        if (code == '?') continue;
        const value = @field(args, fields[field]);
        field += 1;
        switch (code) {
            'i' => try put(buffer, &len, @bitCast(@as(i32, value))),
            'u' => try put(buffer, &len, @as(u32, value)),
            'f' => try put(buffer, &len, @bitCast(@as(i32, @intFromFloat(@round(std.math.clamp(@as(f64, value), -8388608, 8388607) * 256))))),
            's' => try putString(buffer, &len, value),
            'a' => {
                const bytes: []const u8 = value;
                const padded = std.mem.alignForward(usize, bytes.len, 4);
                if (len + 4 + padded > buffer.len) return error.Protocol;
                try put(buffer, &len, @intCast(bytes.len));
                @memset(buffer[len..][0..padded], 0);
                @memcpy(buffer[len..][0..bytes.len], bytes);
                len += padded;
            },
            'o' => try put(buffer, &len, context.id(value)),
            'n' => {
                if (@TypeOf(value) != NewId) @compileError("new_id arguments take wire.new_id");
                try put(buffer, &len, try context.newId(message));
            },
            'h' => {
                if (fd_count.* == max_fds) return error.Protocol;
                const copy_rc = linux.fcntl(value, linux.F.DUPFD_CLOEXEC, 0);
                if (linux.errno(copy_rc) != .SUCCESS) return error.IoFailed;
                fds[fd_count.*] = @intCast(copy_rc);
                fd_count.* += 1;
            },
            else => @compileError("unknown signature code"),
        }
    }
    comptime std.debug.assert(field == fields.len);
    return len;
}

fn pair() ![2]Fd {
    var fds: [2]Fd = undefined;
    if (linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds) != 0) return error.IoFailed;
    return fds;
}

test "protocol errors from the server stop the connection" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const fds = try pair();
    defer std.Io.File.close(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, std.testing.io);
    const connection = try Connection.fromFd(std.testing.allocator, std.testing.io, &environ, fds[0]);
    defer connection.deinit();
    const message = [_]u32{ 1, 28 << 16 | 0, 1, 3, 8, std.mem.readInt(u32, "bad ", .little), std.mem.readInt(u32, "id!\x00", .little) };
    const bytes = std.mem.sliceAsBytes(&message);
    try std.Io.File.writeStreamingAll(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, std.testing.io, bytes);
    std.testing.log_level = .err;
    try std.testing.expectError(error.Protocol, connection.readAndDispatch());
    try std.testing.expectError(error.Protocol, connection.flush());
}

test "a closed socket is reported" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const fds = try pair();
    const connection = try Connection.fromFd(std.testing.allocator, std.testing.io, &environ, fds[0]);
    defer connection.deinit();
    std.Io.File.close(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, std.testing.io);
    try std.testing.expectError(error.ConnectionClosed, connection.readAndDispatch());
}
