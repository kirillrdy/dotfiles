//! Direct PipeWire audio control and event-driven discovery on the main context.
const std = @import("std");
const testing = @import("desktop-testing.zig");
const mainloop = @import("desktop-loop");
const devices = @import("desktop-devices.zig");
const pw_registry = struct {
    //! PipeWire registry, parameter cache and round trips on the main thread,
    //! over the native protocol client in desktop-pipewire.zig.
    const wire = @import("desktop-pipewire.zig");
    const defaults = struct {
        const Device = struct { name: []const u8 };
        fn decode(allocator: std.mem.Allocator, bytes: []const u8) !std.json.Parsed(Device) {
            if (bytes.len > 64 * 1024) return error.InvalidDefaultDevice;
            return std.json.parseFromSlice(Device, allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
        }
        pub fn encode(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
            return std.json.Stringify.valueAlloc(allocator, Device{ .name = name }, .{});
        }

        pub const Defaults = struct {
            output: ?[]u8 = null,
            input: ?[]u8 = null,
            pub fn deinit(self: *Defaults, allocator: std.mem.Allocator) void {
                if (self.output) |value| allocator.free(value);
                if (self.input) |value| allocator.free(value);
                self.* = .{};
            }
            pub fn name(self: *const Defaults, output: bool) ?[]const u8 {
                return if (output) self.output else self.input;
            }
            pub fn update(self: *Defaults, allocator: std.mem.Allocator, subject: u32, key: ?[]const u8, kind: ?[]const u8, json: ?[]const u8) bool {
                if (subject != 0) return false;
                if (key == null) {
                    const changed = self.output != null or self.input != null;
                    self.deinit(allocator);
                    return changed;
                }
                const target = if (std.mem.eql(u8, key.?, "default.audio.sink")) &self.output else if (std.mem.eql(u8, key.?, "default.audio.source")) &self.input else return false;
                var replacement: ?[]u8 = null;
                if (json != null and kind != null and std.mem.eql(u8, kind.?, "Spa:String:JSON")) {
                    if (decode(allocator, json.?)) |device| {
                        defer device.deinit();
                        replacement = allocator.dupe(u8, device.value.name) catch return false;
                    } else |_| {}
                }
                if (target.* != null and replacement != null and std.mem.eql(u8, target.*.?, replacement.?)) {
                    allocator.free(replacement.?);
                    return false;
                }
                const changed = target.* != null or replacement != null;
                if (target.*) |old| allocator.free(old);
                target.* = replacement;
                return changed;
            }
        };

        test "default device metadata handles escaping, unknown fields and invalid names" {
            const allocator = std.testing.allocator;
            const name = "speakers \"USB\" \\ output\n日本語";
            const json = try encode(allocator, name);
            defer allocator.free(json);
            const device = try decode(allocator, json);
            defer device.deinit();
            try std.testing.expectEqualStrings(name, device.value.name);
            const extra = try decode(allocator, "{\"other\":42,\"name\":\"sink\"}");
            defer extra.deinit();
            try std.testing.expectEqualStrings("sink", extra.value.name);
            try std.testing.expectError(error.MissingField, decode(allocator, "{}"));
            try std.testing.expectError(error.UnexpectedToken, decode(allocator, "{\"name\":42}"));
            try std.testing.expectError(error.InvalidDefaultDevice, decode(allocator, &@as([65537]u8, @splat(' '))));
        }

        test "metadata updates replace and clear only the selected default" {
            const allocator = std.testing.allocator;
            var values: Defaults = .{};
            defer values.deinit(allocator);
            try std.testing.expect(values.update(allocator, 0, "default.audio.sink", "Spa:String:JSON", "{\"name\":\"speakers\"}"));
            try std.testing.expect(values.update(allocator, 0, "default.audio.source", "Spa:String:JSON", "{\"name\":\"mic\"}"));
            try std.testing.expect(!values.update(allocator, 1, null, null, null));
            try std.testing.expect(!values.update(allocator, 0, "default.audio.sink", "Spa:String:JSON", "{\"name\":\"speakers\"}"));
            try std.testing.expect(values.update(allocator, 0, "default.audio.sink", "wrong", "{}"));
            try std.testing.expect(values.name(true) == null);
            try std.testing.expectEqualStrings("mic", values.name(false).?);
            try std.testing.expect(values.update(allocator, 0, null, null, null));
            try std.testing.expect(values.name(false) == null);
        }
    };

    const Kind = enum { node, device, metadata };
    const Param = struct { index: u32, bytes: []u8 };
    const ParamInfo = struct { id: u32, flags: u32 };

    const Properties = struct {
        entries: std.ArrayList(struct { key: []u8, value: []u8 }) = .empty,

        fn get(self: *const Properties, key: []const u8) ?[]const u8 {
            for (self.entries.items) |entry| if (std.mem.eql(u8, entry.key, key)) return entry.value;
            return null;
        }
        fn update(self: *Properties, allocator: std.mem.Allocator, dict: *wire.Dict) !void {
            while (try dict.next()) |item| {
                const existing = for (self.entries.items, 0..) |entry, i| {
                    if (std.mem.eql(u8, entry.key, item.key)) break i;
                } else null;
                if (item.value) |value| {
                    const duped = try allocator.dupe(u8, value);
                    if (existing) |i| {
                        allocator.free(self.entries.items[i].value);
                        self.entries.items[i].value = duped;
                    } else {
                        errdefer allocator.free(duped);
                        if (self.entries.items.len >= 1024) return error.Protocol;
                        const key = try allocator.dupe(u8, item.key);
                        errdefer allocator.free(key);
                        try self.entries.append(allocator, .{ .key = key, .value = duped });
                    }
                } else if (existing) |i| {
                    const entry = self.entries.orderedRemove(i);
                    allocator.free(entry.key);
                    allocator.free(entry.value);
                }
            }
        }
        fn deinit(self: *Properties, allocator: std.mem.Allocator) void {
            for (self.entries.items) |entry| {
                allocator.free(entry.key);
                allocator.free(entry.value);
            }
            self.entries.deinit(allocator);
        }
    };

    const Object = struct {
        allocator: std.mem.Allocator,
        registry: *Registry,
        id: u32,
        kind: Kind,
        proxy: u32,
        properties: Properties = .{},
        params: std.ArrayList(Param) = .empty,
        param_flags: ?u32 = null,
        names: defaults.Defaults = .{},
        running: bool = false,

        pub fn property(self: *const Object, key: []const u8) ?[]const u8 {
            return self.properties.get(key);
        }
        fn paramId(self: *const Object) u32 {
            return if (self.kind == .device) spa.SPA_PARAM_Route else spa.SPA_PARAM_Props;
        }
        fn clearParams(self: *Object) void {
            for (self.params.items) |param| self.allocator.free(param.bytes);
            self.params.clearRetainingCapacity();
        }
        fn destroy(self: *Object) void {
            self.properties.deinit(self.allocator);
            self.clearParams();
            self.params.deinit(self.allocator);
            self.names.deinit(self.allocator);
            self.allocator.destroy(self);
        }
        pub fn set(self: *Object, value: Pod.View) bool {
            const connection = self.registry.connection orelse return false;
            const message = connection.begin();
            message.id(self.paramId());
            message.int(0);
            message.pod(value.bytes);
            _ = connection.end(self.proxy, if (self.kind == .device) spa.PW_DEVICE_METHOD_SET_PARAM else spa.PW_NODE_METHOD_SET_PARAM) catch {
                self.registry.failed = true;
                return false;
            };
            return true;
        }
        fn enumParams(self: *Object) void {
            const connection = self.registry.connection orelse return;
            const message = connection.begin();
            message.int(0);
            message.id(self.paramId());
            message.int(0);
            message.int(std.math.maxInt(i32));
            message.none();
            _ = connection.end(self.proxy, spa.PW_NODE_METHOD_ENUM_PARAMS) catch {
                self.registry.failed = true;
            };
        }
        fn info(self: *Object, body: *wire.Reader) wire.Error!void {
            var mask: u64 = undefined;
            var props_bit: u64 = undefined;
            var params_bit: u64 = undefined;
            if (self.kind == .node) {
                _ = try body.uint();
                _ = try body.int();
                _ = try body.int();
                mask = @bitCast(try body.long());
                _ = try body.int();
                _ = try body.int();
                const state: i32 = @bitCast(try body.id());
                _ = try body.string();
                if (mask & spa.PW_NODE_CHANGE_MASK_STATE != 0) self.running = state == spa.PW_NODE_STATE_RUNNING;
                props_bit = spa.PW_NODE_CHANGE_MASK_PROPS;
                params_bit = spa.PW_NODE_CHANGE_MASK_PARAMS;
            } else {
                _ = try body.uint();
                mask = @bitCast(try body.long());
                props_bit = spa.PW_DEVICE_CHANGE_MASK_PROPS;
                params_bit = spa.PW_DEVICE_CHANGE_MASK_PARAMS;
            }
            var dict = try body.dict();
            if (mask & props_bit != 0) self.properties.update(self.allocator, &dict) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Protocol;
            var params = try body.structure();
            const count = try params.int();
            if (count < 0 or count > 256) return error.Protocol;
            var infos: [256]ParamInfo = undefined;
            for (infos[0..@intCast(count)]) |*entry| entry.* = .{ .id = try params.id(), .flags = try params.uint() };
            if (mask & params_bit != 0 and self.changedParams(infos[0..@intCast(count)])) self.enumParams();
            self.registry.service.schedule();
        }
        fn changedParams(self: *Object, params: []const ParamInfo) bool {
            var flags: ?u32 = null;
            for (params) |param| if (param.id == self.paramId()) {
                flags = param.flags;
                break;
            };
            const changed = self.param_flags != flags;
            if (changed) self.clearParams();
            self.param_flags = flags;
            return changed and flags != null and (flags.? & spa.SPA_PARAM_INFO_READ) != 0;
        }
        fn parameter(self: *Object, body: *wire.Reader) wire.Error!void {
            _ = try body.int();
            const id = try body.id();
            const index = try body.uint();
            _ = try body.uint();
            const pod = try body.raw();
            if (id != self.paramId()) return;
            const duped = try self.allocator.dupe(u8, pod);
            for (self.params.items) |*param| if (param.index == index) {
                self.allocator.free(param.bytes);
                param.bytes = duped;
                self.registry.service.schedule();
                return;
            };
            if (self.params.items.len >= 256) return self.allocator.free(duped);
            self.params.append(self.allocator, .{ .index = index, .bytes = duped }) catch {
                self.allocator.free(duped);
                return error.OutOfMemory;
            };
            self.registry.service.schedule();
        }
        fn metadata(self: *Object, body: *wire.Reader) wire.Error!void {
            const subject = try body.uint();
            const key = try body.string();
            const kind = try body.string();
            const value = try body.string();
            if (self.names.update(self.allocator, subject, key, kind, value)) self.registry.service.schedule();
        }
        fn event(self: *Object, opcode: u8, body: *wire.Reader) wire.Error!void {
            switch (self.kind) {
                .node, .device => switch (opcode) {
                    spa.PW_NODE_EVENT_INFO => try self.info(body),
                    spa.PW_NODE_EVENT_PARAM => try self.parameter(body),
                    else => {},
                },
                .metadata => if (opcode == spa.PW_METADATA_EVENT_PROPERTY) try self.metadata(body),
            }
        }
    };

    const Registry = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        loop: *mainloop.MainLoop,
        service: *Service,
        connection: ?*wire.Connection = null,
        proxy: u32 = 0,
        objects: std.ArrayList(*Object) = .empty,
        barriers: std.ArrayList(struct { sequence: i32, ticket: u64 }) = .empty,
        next_ticket: u64 = 0,
        completed: u64 = 0,
        initial: u64 = 0,
        source: u32 = 0,
        ready: bool = false,
        failed: bool = false,

        pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, service: *Service) !*Registry {
            const self = try allocator.create(Registry);
            self.* = .{ .allocator = allocator, .io = io, .loop = loop, .service = service };
            errdefer self.destroy();
            const connection = wire.Connection.connect(allocator, io, environ, &.{ .{ "application.name", "desktop-zig" }, .{ "media.category", "Manager" } }) catch return error.AudioDisconnected;
            self.connection = connection;
            self.proxy = connection.newId();
            const message = connection.begin();
            message.int(spa.PW_VERSION_REGISTRY);
            message.uint(self.proxy);
            _ = connection.end(spa.PW_ID_CORE, spa.PW_CORE_METHOD_GET_REGISTRY) catch return error.AudioRegistryUnavailable;
            self.initial = self.sync() orelse return error.AudioSyncFailed;
            self.source = loop.watch(connection.fd, self, dispatch);
            return self;
        }
        pub fn destroy(self: *Registry) void {
            self.loop.cancel(&self.source);
            for (self.objects.items) |object| object.destroy();
            self.objects.deinit(self.allocator);
            self.barriers.deinit(self.allocator);
            if (self.connection) |connection| connection.destroy();
            self.allocator.destroy(self);
        }
        pub fn find(self: *Registry, id: u32) ?*Object {
            for (self.objects.items) |object| if (object.id == id) return object;
            return null;
        }
        fn byProxy(self: *Registry, proxy: u32) ?*Object {
            for (self.objects.items) |object| if (object.proxy == proxy) return object;
            return null;
        }
        pub fn defaultName(self: *Registry, output: bool) ?[]const u8 {
            for (self.objects.items) |object| if (object.kind == .metadata) {
                if (object.names.name(output)) |name| return name;
            };
            return null;
        }
        pub fn setDefault(self: *Registry, output: bool, name: []const u8) bool {
            const connection = self.connection orelse return false;
            for (self.objects.items) |object| if (object.kind == .metadata) {
                const json = defaults.encode(self.allocator, name) catch return false;
                defer self.allocator.free(json);
                const message = connection.begin();
                message.int(0);
                message.string(if (output) "default.configured.audio.sink" else "default.configured.audio.source");
                message.string("Spa:String:JSON");
                message.string(json);
                _ = connection.end(object.proxy, spa.PW_METADATA_METHOD_SET_PROPERTY) catch {
                    self.failed = true;
                    return false;
                };
                return true;
            };
            return false;
        }
        pub fn sync(self: *Registry) ?u64 {
            const connection = self.connection orelse return null;
            const sequence: i32 = @bitCast(0x40000000 | (connection.sequence & 0x3fffffff));
            const message = connection.begin();
            message.int(spa.PW_ID_CORE);
            message.int(sequence);
            _ = connection.end(spa.PW_ID_CORE, spa.PW_CORE_METHOD_SYNC) catch {
                self.failed = true;
                return null;
            };
            self.next_ticket += 1;
            self.barriers.append(self.allocator, .{ .sequence = sequence, .ticket = self.next_ticket }) catch return null;
            return self.next_ticket;
        }
        fn dispatch(self: *Registry, _: i32, condition: u32) bool {
            self.receive(condition) catch {
                self.failed = true;
            };
            if (self.failed) {
                self.source = 0;
                self.service.schedule();
                return false;
            }
            return true;
        }
        fn receive(self: *Registry, condition: u32) wire.Error!void {
            const connection = self.connection.?;
            try connection.read();
            while (try connection.next()) |message| {
                var body = message.body;
                if (message.id == spa.PW_ID_CORE) {
                    try self.core(message.opcode, &body);
                } else if (message.id == self.proxy) {
                    try self.registryEvent(message.opcode, &body);
                } else if (self.byProxy(message.id)) |object| {
                    try object.event(message.opcode, &body);
                }
                if (self.failed) return;
            }
            if (condition & (std.posix.POLL.ERR | std.posix.POLL.HUP) != 0) return error.ConnectionClosed;
        }
        fn core(self: *Registry, opcode: u8, body: *wire.Reader) wire.Error!void {
            switch (opcode) {
                spa.PW_CORE_EVENT_DONE => {
                    const id = try body.uint();
                    self.done(id, try body.int());
                },
                spa.PW_CORE_EVENT_PING => try self.connection.?.pong(body),
                spa.PW_CORE_EVENT_ERROR => {
                    const id = try body.uint();
                    _ = try body.int();
                    const res = try body.int();
                    if (id == spa.PW_ID_CORE or res == -32 or res == -104) self.failed = true;
                },
                spa.PW_CORE_EVENT_REMOVE_ID => {
                    const id = try body.uint();
                    for (self.objects.items, 0..) |object, index| if (object.proxy == id) {
                        _ = self.objects.orderedRemove(index);
                        object.destroy();
                        self.service.schedule();
                        break;
                    };
                    self.connection.?.releaseId(id);
                },
                else => {},
            }
        }
        fn done(self: *Registry, id: u32, sequence: i32) void {
            if (id != spa.PW_ID_CORE) return;
            for (self.barriers.items) |barrier| if (barrier.sequence == sequence) {
                self.completed = @max(self.completed, barrier.ticket);
                break;
            };
            var i: usize = 0;
            while (i < self.barriers.items.len) {
                if (self.barriers.items[i].ticket <= self.completed) _ = self.barriers.orderedRemove(i) else i += 1;
            }
            if (!self.ready and self.completed >= self.initial) self.ready = true;
            self.service.schedule();
        }
        fn registryEvent(self: *Registry, opcode: u8, body: *wire.Reader) wire.Error!void {
            switch (opcode) {
                spa.PW_REGISTRY_EVENT_GLOBAL => {
                    const id = try body.uint();
                    _ = try body.uint();
                    const kind_name = try body.string() orelse return error.Protocol;
                    const version = try body.uint();
                    var dict = try body.dict();
                    try self.global(id, kind_name, version, &dict);
                },
                spa.PW_REGISTRY_EVENT_GLOBAL_REMOVE => {
                    const id = try body.uint();
                    for (self.objects.items, 0..) |object, index| if (object.id == id) {
                        _ = self.objects.orderedRemove(index);
                        object.destroy();
                        self.service.schedule();
                        return;
                    };
                },
                else => {},
            }
        }
        fn global(self: *Registry, id: u32, kind_name: []const u8, version: u32, dict: *wire.Dict) wire.Error!void {
            const kind: Kind = if (std.mem.eql(u8, kind_name, spa.PW_TYPE_INTERFACE_Node)) .node else if (std.mem.eql(u8, kind_name, spa.PW_TYPE_INTERFACE_Device)) .device else if (std.mem.eql(u8, kind_name, spa.PW_TYPE_INTERFACE_Metadata)) .metadata else return;
            if (self.objects.items.len >= 4096) return;
            const connection = self.connection.?;
            const object = try self.allocator.create(Object);
            object.* = .{ .allocator = self.allocator, .registry = self, .id = id, .kind = kind, .proxy = 0 };
            object.properties.update(self.allocator, dict) catch |err| {
                object.destroy();
                return if (err == error.OutOfMemory) error.OutOfMemory else error.Protocol;
            };
            if (kind == .metadata and !std.mem.eql(u8, object.properties.get("metadata.name") orelse "", "default")) return object.destroy();
            self.objects.append(self.allocator, object) catch {
                object.destroy();
                return error.OutOfMemory;
            };
            object.proxy = connection.newId();
            var message = connection.begin();
            message.uint(id);
            message.string(kind_name);
            message.uint(@min(version, 3));
            message.uint(object.proxy);
            _ = try connection.end(self.proxy, spa.PW_REGISTRY_METHOD_BIND);
            if (kind != .metadata) {
                message = connection.begin();
                message.ids(&.{object.paramId()});
                _ = try connection.end(object.proxy, spa.PW_NODE_METHOD_SUBSCRIBE_PARAMS);
            }
            if (self.sync()) |ticket| {
                if (!self.ready) self.initial = ticket;
            }
            self.service.schedule();
        }
    };

    test "unrelated parameter changes preserve Props while serial changes invalidate it" {
        const allocator = std.testing.allocator;
        var object = Object{ .allocator = allocator, .registry = undefined, .id = 42, .kind = .node, .proxy = 2, .param_flags = spa.SPA_PARAM_INFO_READ };
        defer object.params.deinit(allocator);
        defer object.clearParams();
        try object.params.append(allocator, .{ .index = 0, .bytes = try allocator.dupe(u8, "cached") });
        var params = [_]ParamInfo{
            .{ .id = spa.SPA_PARAM_Props, .flags = spa.SPA_PARAM_INFO_READ },
            .{ .id = 4, .flags = spa.SPA_PARAM_INFO_READ | spa.SPA_PARAM_INFO_SERIAL },
        };
        try std.testing.expect(!object.changedParams(&params));
        try std.testing.expectEqual(@as(usize, 1), object.params.items.len);
        params[0].flags |= spa.SPA_PARAM_INFO_SERIAL;
        try std.testing.expect(object.changedParams(&params));
        try std.testing.expectEqual(@as(usize, 0), object.params.items.len);
    }
    test "core barriers complete only matching round trips and release earlier tickets" {
        var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
        defer test_loop.deinit();
        const loop = &test_loop;
        const allocator = std.testing.allocator;
        var service_value = Service{ .allocator = allocator, .io = std.testing.io, .environ = undefined, .loop = loop, .owner = undefined };
        defer loop.cancel(&service_value.idle);
        var registry_value = Registry{ .allocator = allocator, .io = std.testing.io, .loop = loop, .service = &service_value, .ready = true };
        defer registry_value.barriers.deinit(allocator);
        try registry_value.barriers.append(allocator, .{ .sequence = 100, .ticket = 1 });
        try registry_value.barriers.append(allocator, .{ .sequence = 101, .ticket = 2 });
        try registry_value.barriers.append(allocator, .{ .sequence = 103, .ticket = 3 });
        registry_value.done(spa.PW_ID_CORE, 99);
        try std.testing.expectEqual(@as(u64, 0), registry_value.completed);
        registry_value.done(spa.PW_ID_CORE, 101);
        try std.testing.expectEqual(@as(u64, 2), registry_value.completed);
        try std.testing.expect(service_value.idle != 0);
        try std.testing.expectEqual(@as(usize, 1), registry_value.barriers.items.len);
        registry_value.done(spa.PW_ID_CORE, 100);
        try std.testing.expectEqual(@as(u64, 2), registry_value.completed);
    }
};
pub const Class = enum { output, input, playback, recording };
pub const State = struct { percent: f64, muted: bool = false };
pub const Node = struct {
    id: u32,
    class: Class,
    title: [256]u8 = @splat(0),
    name: [256]u8 = @splat(0),
    state: ?State = null,
    is_default: bool = false,
    running: bool = false,
    capture_sink: bool = false,
};
pub const Target = union(enum) { output, input, id: u32 };
pub const Change = union(enum) { volume: f64, mute: bool, toggle, step: i16, default };
pub const Result = union(enum) { value: State, failure: anyerror };
pub const Completion = *const fn (?*anyopaque, Result) void;
fn copy(buffer: []u8, text: ?[]const u8) void {
    const source = text orelse return;
    @memcpy(buffer[0..@min(buffer.len - 1, source.len)], source[0..@min(buffer.len - 1, source.len)]);
}
fn classOf(text: []const u8) ?Class {
    for ([_][]const u8{ "Audio/Sink", "Audio/Source", "Stream/Output/Audio", "Stream/Input/Audio" }, [_]Class{ .output, .input, .playback, .recording }) |name, class| {
        if (std.mem.eql(u8, text, name)) return class;
    }
    return null;
}
fn isTrue(value: ?[]const u8) bool {
    return if (value) |slice| std.mem.eql(u8, slice, "true") else false;
}
fn isActiveRecording(item: Node) bool {
    return item.class == .recording and item.running and !item.capture_sink;
}
pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    owner: *devices.Service,
    registry: ?*pw_registry.Registry = null,
    calls: std.ArrayList(*Call) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    timer: u32 = 0,
    idle: u32 = 0,
    epoch: u64 = 0,
    refs: usize = 1,
    ready: bool = false,
    stopped: bool = false,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, owner: *devices.Service) !*Service {
        const self = try allocator.create(Service);
        self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .owner = owner };
        self.connect();
        self.timer = loop.timeout(5 * 1000, self, maintain);
        return self;
    }
    pub fn destroy(self: *Service) void {
        self.stopped = true;
        _ = self.loop.remove(self.timer);
        self.reset();
        self.unref();
    }
    fn unref(self: *Service) void {
        self.refs -= 1;
        if (self.refs == 0) {
            self.nodes.deinit(self.allocator);
            self.calls.deinit(self.allocator);
            self.allocator.destroy(self);
        }
    }
    fn reset(self: *Service) void {
        self.epoch +%= 1;
        self.ready = false;
        self.loop.cancel(&self.idle);
        if (self.registry) |registry| registry.destroy();
        self.registry = null;
        self.nodes.clearRetainingCapacity();
        for (self.calls.items) |call| call.wake();
    }
    fn maintain(self: *Service) bool {
        if (self.registry == null) self.connect();
        return true;
    }
    fn connect(self: *Service) void {
        self.registry = pw_registry.Registry.create(self.allocator, self.io, self.environ, self.loop, self) catch null;
    }
    pub fn schedule(self: *Service) void {
        if (!self.stopped and self.idle == 0) self.loop.after(&self.idle, 0, self, updated);
    }
    fn updated(self: *Service) void {
        if (self.registry) |registry| {
            if (registry.failed) {
                self.reset();
                self.notify();
                return;
            }
            self.ready = registry.ready;
        }
        self.rebuild();
        for (self.calls.items) |call| call.wake();
        self.notify();
    }
    fn notify(self: *Service) void {
        if (!self.stopped) self.owner.audioChanged();
    }
    fn defaultId(self: *Service, class: []const u8) u32 {
        const registry = self.registry orelse return std.math.maxInt(u32);
        const name = registry.defaultName(std.mem.eql(u8, class, "Audio/Sink")) orelse return std.math.maxInt(u32);
        for (registry.objects.items) |object| {
            if (object.kind != .node) continue;
            const node_name = object.property("node.name") orelse continue;
            const media = object.property("media.class") orelse continue;
            if (std.mem.eql(u8, node_name, name) and std.mem.eql(u8, media, class)) return object.id;
        }
        return std.math.maxInt(u32);
    }
    fn rebuild(self: *Service) void {
        self.nodes.clearRetainingCapacity();
        if (!self.ready) return;
        const registry = self.registry orelse return;
        const output = self.defaultId("Audio/Sink");
        const input = self.defaultId("Audio/Source");
        for (registry.objects.items) |object| {
            if (object.kind != .node) continue;
            const media = object.property("media.class") orelse continue;
            const class = classOf(media) orelse continue;
            var entry = Node{ .id = object.id, .class = class, .state = self.volume(object.id), .is_default = object.id == output or object.id == input, .running = object.running, .capture_sink = isTrue(object.property("stream.capture.sink")) };
            copy(&entry.name, object.property("node.name"));
            const title_keys: [4][]const u8 = if (class == .playback or class == .recording) .{ "application.name", "node.description", "node.nick", "node.name" } else .{ "node.description", "application.name", "node.nick", "node.name" };
            for (title_keys) |key| {
                if (object.property(key)) |title| {
                    copy(&entry.title, title);
                    break;
                }
            }
            self.nodes.append(self.allocator, entry) catch @panic("out of memory");
        }
    }
    pub fn activeRecording(self: *const Service) bool {
        if (!self.ready) return false;
        for (self.nodes.items) |item| if (isActiveRecording(item)) return true;
        return false;
    }
    pub fn node(self: *Service, wanted: Target) ?Node {
        if (!self.ready) return null;
        const id = switch (wanted) {
            .output => self.defaultId("Audio/Sink"),
            .input => self.defaultId("Audio/Source"),
            .id => |id| id,
        };
        for (self.nodes.items) |item| if (item.id == id) return item;
        return null;
    }
    fn volume(self: *Service, id: u32) ?State {
        var control = Mixer.read(self.registry orelse return null, id) orelse return null;
        return .{ .percent = control.percent(), .muted = control.muted };
    }
    pub fn state(self: *Service, wanted: Target) ?State {
        const item = self.node(wanted) orelse return null;
        return self.volume(item.id);
    }
    pub fn cancel(self: *Service, data: ?*anyopaque) void {
        for (self.calls.items) |call| if (call.data == data) {
            call.cancelled = true;
            call.wake();
        };
    }
    pub fn apply(self: *Service, wanted: Target, change: Change, callback: Completion, data: ?*anyopaque) void {
        const item = self.node(wanted) orelse return callback(data, .{ .failure = error.AudioUnavailable });
        var ok: i32 = 0;
        var expected: ?State = null;
        if (change == .default) {
            switch (item.class) {
                .output, .input => {},
                else => return callback(data, .{ .failure = error.InvalidDefaultDevice }),
            }
            ok = @intFromBool(self.registry.?.setDefault(item.class == .output, std.mem.sliceTo(&item.name, 0)));
        } else {
            const current = self.state(wanted) orelse return callback(data, .{ .failure = error.AudioUnavailable });
            expected = current;
            switch (change) {
                .volume => |percent| expected.?.percent = std.math.clamp(percent, 0, 100),
                .step => |delta| {
                    expected.?.percent = std.math.clamp(current.percent + @as(f64, @floatFromInt(delta)), 0, 100);
                    expected.?.muted = false;
                },
                .mute => |muted| expected.?.muted = muted,
                .toggle => expected.?.muted = !current.muted,
                .default => unreachable,
            }
            if (change == .volume and !std.math.isFinite(change.volume)) return callback(data, .{ .failure = error.InvalidVolume });
            var control = Mixer.read(self.registry.?, item.id) orelse return callback(data, .{ .failure = error.AudioUnavailable });
            ok = @intFromBool(control.write(if (change == .volume or change == .step) expected.?.percent else null, if (change == .volume) null else expected.?.muted));
        }
        if (ok == 0) return callback(data, .{ .failure = error.AudioWriteRejected });
        const ticket = self.registry.?.sync() orelse return callback(data, .{ .failure = error.AudioWriteRejected });
        const call = self.allocator.create(Call) catch @panic("out of memory");
        call.* = .{ .service = self, .epoch = self.epoch, .target = .{ .id = item.id }, .ticket = ticket, .expected = expected, .default_class = if (change == .default) item.class else null, .callback = callback, .data = data, .deadline = std.Io.Clock.awake.now(self.io).toMicroseconds() + 4_000_000 };
        self.refs += 1;
        self.calls.append(self.allocator, call) catch @panic("out of memory");
        call.wake();
    }
};
const Call = struct {
    service: *Service,
    epoch: u64,
    target: Target,
    ticket: u64,
    expected: ?State,
    default_class: ?Class,
    callback: Completion,
    data: ?*anyopaque,
    cancelled: bool = false,
    source: u32 = 0,
    deadline: i64,
    fn wake(self: *Call) void {
        self.service.loop.cancel(&self.source);
        self.service.loop.later(&self.source, self, poll);
    }
    fn poll(self: *Call) void {
        if (self.cancelled) return self.finish(.{ .failure = error.Cancelled });
        if (self.service.stopped or self.epoch != self.service.epoch or self.service.registry == null or self.service.registry.?.failed) {
            self.finish(.{ .failure = error.AudioDisconnected });
            return;
        }
        const now = std.Io.Clock.awake.now(self.service.io).toMicroseconds();
        if (now >= self.deadline) return self.finish(.{ .failure = error.AudioTimedOut });
        const registry = self.service.registry.?;
        if (registry.find(self.target.id) == null) return self.finish(.{ .failure = error.AudioUnavailable });
        const remaining: u32 = @intCast(@max(@as(i64, 1), @divTrunc(self.deadline - now + 999, 1000)));
        if (registry.completed < self.ticket) return self.service.loop.after(&self.source, remaining, self, poll);
        const actual = self.service.state(self.target) orelse return self.service.loop.after(&self.source, remaining, self, poll);
        const confirmed = if (self.expected) |expected|
            @abs(actual.percent - expected.percent) < 0.01 and actual.muted == expected.muted
        else
            self.service.defaultId(if (self.default_class.? == .output) "Audio/Sink" else "Audio/Source") == self.target.id;
        if (confirmed) self.finish(.{ .value = actual }) else self.service.loop.after(&self.source, remaining, self, poll);
    }
    fn finish(self: *Call, answer: Result) void {
        const service = self.service;
        for (service.calls.items, 0..) |call, i| if (call == self) {
            _ = service.calls.swapRemove(i);
            break;
        };
        self.callback(self.data, answer);
        service.allocator.destroy(self);
        service.unref();
    }
};

comptime {
    _ = pw_registry.defaults;
    _ = Mixer;
    _ = pw_registry;
}

test "audio media classes are explicit" {
    try std.testing.expectEqual(Class.recording, classOf("Stream/Input/Audio").?);
    try std.testing.expectEqual(@as(?Class, null), classOf("Video/Source"));
    try std.testing.expect(isActiveRecording(.{ .id = 1, .class = .recording, .running = true }));
    try std.testing.expect(!isActiveRecording(.{ .id = 2, .class = .recording, .running = false }));
    try std.testing.expect(!isActiveRecording(.{ .id = 3, .class = .recording, .running = true, .capture_sink = true }));
    try std.testing.expect(!isActiveRecording(.{ .id = 4, .class = .playback, .running = true }));
}

const Mixer = struct {
    const p = @import("desktop-spa.zig");
    const Object = pw_registry.Object;
    const Parameter = struct {
        props: [512]u8 align(8) = undefined,
        route: [768]u8 align(8) = undefined,
    };

    pub const Control = struct {
        object: *Object,
        route: ?struct { index: i32, device: i32 } = null,
        channels: [64]f32 = @splat(0),
        count: u32 = 0,
        scalar: f32 = 1,
        muted: bool = false,

        fn fill(self: *Control, props: Pod.View) bool {
            const object = props.object(p.SPA_TYPE_OBJECT_Props) catch return false;
            const mute = object.property(p.SPA_PROP_mute) orelse return false;
            const muted = mute.boolean() catch return false;
            var scalar: f32 = 1;
            const volume = object.property(p.SPA_PROP_volume);
            if (volume) |value| scalar = value.float() catch return false;
            if (!std.math.isFinite(scalar) or scalar < 0) return false;
            var channels: [64]f32 = @splat(0);
            var count: u32 = 0;
            if (object.property(p.SPA_PROP_channelVolumes)) |value| {
                const values = value.floats() catch return false;
                if (values.len > channels.len) return false;
                for (values) |v| if (!std.math.isFinite(v) or v < 0) return false;
                count = @intCast(values.len);
                @memcpy(channels[0..count], values);
            }
            if (count == 0 and volume == null) return false;
            self.channels = channels;
            self.count = count;
            self.scalar = scalar;
            self.muted = muted;
            return true;
        }
        pub fn percent(self: *const Control) f64 {
            const linear: f64 = if (self.count > 0) self.channels[0] else self.scalar;
            return @min(std.math.cbrt(linear) * 100, 100);
        }
        fn scaled(self: *const Control, percent_value: f64) [64]f32 {
            const value = std.math.clamp(percent_value, 0, 100) / 100;
            const linear = value * value * value;
            var result = self.channels;
            for (result[0..self.count]) |*channel| {
                channel.* = @floatCast(if (self.channels[0] > 0) @as(f64, channel.*) / self.channels[0] * linear else linear);
            }
            return result;
        }
        fn parameter(self: *const Control, buffer: *Parameter, percent_value: ?f64, mute: ?bool) ?Pod.View {
            var props = Pod.Builder.init(&buffer.props, p.SPA_TYPE_OBJECT_Props, p.SPA_PARAM_Props) catch return null;
            if (percent_value) |value| {
                if (!std.math.isFinite(value) or self.count > self.channels.len) return null;
                if (self.count > 0) {
                    const channels = self.scaled(value);
                    for (channels[0..self.count]) |channel| if (!std.math.isFinite(channel) or channel < 0) return null;
                    props.floats(p.SPA_PROP_channelVolumes, channels[0..self.count]) catch return null;
                } else {
                    const fraction = std.math.clamp(value, 0, 100) / 100;
                    props.float(p.SPA_PROP_volume, @floatCast(fraction * fraction * fraction)) catch return null;
                }
            }
            if (mute) |value| props.boolean(p.SPA_PROP_mute, value) catch return null;
            var raw = props.view();
            if (self.route) |route| {
                var builder = Pod.Builder.init(&buffer.route, p.SPA_TYPE_OBJECT_ParamRoute, p.SPA_PARAM_Route) catch return null;
                builder.integer(p.SPA_PARAM_ROUTE_index, route.index) catch return null;
                builder.integer(p.SPA_PARAM_ROUTE_device, route.device) catch return null;
                builder.object(p.SPA_PARAM_ROUTE_props, raw) catch return null;
                builder.boolean(p.SPA_PARAM_ROUTE_save, true) catch return null;
                raw = builder.view();
            }
            return raw;
        }
        pub fn write(self: *Control, percent_value: ?f64, mute: ?bool) bool {
            var buffer: Parameter = .{};
            return self.object.set(self.parameter(&buffer, percent_value, mute) orelse return false);
        }
    };

    pub fn read(registry: *pw_registry.Registry, id: u32) ?Control {
        const node = registry.find(id) orelse return null;
        if (node.kind != .node) return null;
        if (node.property("device.id")) |device_id| if (node.property("card.profile.device")) |profile| route: {
            const device_number = std.fmt.parseInt(u32, device_id, 10) catch break :route;
            const profile_number = std.fmt.parseInt(i32, profile, 10) catch break :route;
            const device = registry.find(device_number) orelse break :route;
            if (device.kind != .device) break :route;
            for (device.params.items) |param| {
                const raw = Pod.View.init(param.bytes) catch continue;
                const route_object = raw.object(p.SPA_TYPE_OBJECT_ParamRoute) catch continue;
                const index = (route_object.property(p.SPA_PARAM_ROUTE_index) orelse continue).integer() catch continue;
                const route_device = (route_object.property(p.SPA_PARAM_ROUTE_device) orelse continue).integer() catch continue;
                const props = route_object.property(p.SPA_PARAM_ROUTE_props) orelse continue;
                if (index < 0 or route_device != profile_number) continue;
                var control = Control{ .object = device, .route = .{ .index = index, .device = route_device } };
                if (control.fill(props)) return control;
            }
        };
        for (node.params.items) |param| {
            var control = Control{ .object = node };
            if (control.fill(Pod.View.init(param.bytes) catch continue)) return control;
        }
        return null;
    }
    comptime {
        _ = Pod;
    }

    test "cubic volume conversion preserves channel balance and silence" {
        var control = Control{ .object = undefined, .channels = @splat(0), .count = 2 };
        control.channels[0] = 0.125;
        control.channels[1] = 0.015625;
        try std.testing.expectApproxEqAbs(@as(f64, 50), control.percent(), 0.0001);
        const channels = control.scaled(100);
        try std.testing.expectApproxEqAbs(@as(f32, 1), channels[0], 0.0001);
        try std.testing.expectApproxEqAbs(@as(f32, 0.125), channels[1], 0.0001);
        control.channels = @splat(0);
        const silence = control.scaled(50);
        try std.testing.expectApproxEqAbs(@as(f32, 0.125), silence[0], 0.0001);
        try std.testing.expectEqual(silence[0], silence[1]);
    }

    test "Props and saved device Route parameters carry cubic channel levels and mute" {
        var control = Control{ .object = undefined, .channels = @splat(0.125), .count = 2 };
        var buffer: Parameter = .{};
        const props = control.parameter(&buffer, 25, true) orelse return error.NoProps;
        var decoded = Control{ .object = undefined };
        try std.testing.expect(decoded.fill(props));
        try std.testing.expect(decoded.muted);
        try std.testing.expectApproxEqAbs(@as(f64, 25), decoded.percent(), 0.0001);
        control.route = .{ .index = 7, .device = 3 };
        const route = control.parameter(&buffer, 75, false) orelse return error.NoRoute;
        const object = try route.object(p.SPA_TYPE_OBJECT_ParamRoute);
        try std.testing.expectEqual(@as(i32, 7), try object.property(p.SPA_PARAM_ROUTE_index).?.integer());
        try std.testing.expectEqual(@as(i32, 3), try object.property(p.SPA_PARAM_ROUTE_device).?.integer());
        try std.testing.expect(try object.property(p.SPA_PARAM_ROUTE_save).?.boolean());
        try std.testing.expect(decoded.fill(object.property(p.SPA_PARAM_ROUTE_props).?));
        try std.testing.expect(!decoded.muted);
        try std.testing.expectApproxEqAbs(@as(f64, 75), decoded.percent(), 0.0001);
    }

    test "native reader accepts scalar-only Props from C layouts" {
        const Header = extern struct { size: u32, type: u32 };
        const Body = extern struct { type: u32, id: u32 };
        const Prop = extern struct { key: u32, flags: u32, value: Header };
        const ObjectHeader = extern struct { header: Header, body: Body };
        const Scalar = extern struct { property: Prop, value: u32, padding: u32 = 0 };
        const Props = extern struct { header: Header, body: Body, volume: Scalar, mute: Scalar };
        var props: Props = .{
            .header = .{ .size = @sizeOf(Props) - 8, .type = p.SPA_TYPE_Object },
            .body = .{ .type = p.SPA_TYPE_OBJECT_Props, .id = p.SPA_PARAM_Props },
            .volume = .{ .property = .{ .key = p.SPA_PROP_volume, .flags = 0, .value = .{ .size = 4, .type = p.SPA_TYPE_Float } }, .value = @bitCast(@as(f32, 0.125)) },
            .mute = .{ .property = .{ .key = p.SPA_PROP_mute, .flags = 0, .value = .{ .size = 4, .type = p.SPA_TYPE_Bool } }, .value = 1 },
        };
        var control = Control{ .object = undefined };
        try std.testing.expect(control.fill(try Pod.View.init(std.mem.asBytes(&props))));
        try std.testing.expectEqual(@as(u32, 0), control.count);
        try std.testing.expectApproxEqAbs(@as(f64, 50), control.percent(), 0.0001);
        try std.testing.expect(control.muted);
        var buffer: Parameter = .{};
        const written = control.parameter(&buffer, 75, false).?;
        const raw: *const ObjectHeader = @ptrCast(@alignCast(written.bytes.ptr));
        try std.testing.expectEqual(@as(u32, p.SPA_TYPE_OBJECT_Props), raw.body.type);
        const field: *const Scalar = @ptrCast(@alignCast(written.bytes[@sizeOf(ObjectHeader)..].ptr));
        try std.testing.expectEqual(@as(u32, p.SPA_PROP_volume), field.property.key);
        try std.testing.expectEqual(@as(u32, p.SPA_TYPE_Float), field.property.value.type);
        try std.testing.expectApproxEqAbs(@as(f32, 0.421875), @as(f32, @bitCast(field.value)), 0.000001);
        props.volume.value = @bitCast(std.math.nan(f32));
        try std.testing.expect(!control.fill(try Pod.View.init(std.mem.asBytes(&props))));
    }

    test "native Props reader bounds arrays and leaves prior state intact on invalid input" {
        var bytes: [512]u8 align(8) = undefined;
        var builder = try Pod.Builder.init(&bytes, p.SPA_TYPE_OBJECT_Props, p.SPA_PARAM_Props);
        try builder.boolean(p.SPA_PROP_mute, true);
        try builder.floats(p.SPA_PROP_channelVolumes, &@as([64]f32, @splat(0.125)));
        var control = Control{ .object = undefined };
        try std.testing.expect(control.fill(builder.view()));
        try std.testing.expectEqual(@as(u32, 64), control.count);
        for ([_]f32{ -1, std.math.inf(f32), std.math.nan(f32) }) |invalid| {
            builder = try Pod.Builder.init(&bytes, p.SPA_TYPE_OBJECT_Props, p.SPA_PARAM_Props);
            try builder.boolean(p.SPA_PROP_mute, false);
            try builder.floats(p.SPA_PROP_channelVolumes, &.{invalid});
            try std.testing.expect(!control.fill(builder.view()));
            try std.testing.expect(control.muted and control.count == 64);
        }
        builder = try Pod.Builder.init(&bytes, p.SPA_TYPE_OBJECT_Props, p.SPA_PARAM_Props);
        try builder.boolean(p.SPA_PROP_mute, false);
        try builder.integer(p.SPA_PROP_channelVolumes, 1);
        try std.testing.expect(!control.fill(builder.view()));
        control.count = 65;
        var buffer: Parameter = .{};
        try std.testing.expect(control.parameter(&buffer, 50, null) == null);
    }
};

const spa = @import("desktop-spa.zig");
const Pod = @import("desktop-audio-pod.zig");
const pipewire = @import("desktop-pipewire-node.zig");

const Wave = struct {
    samples: []const u8,
    rate: u32,
    channels: u16,

    fn parse(bytes: []const u8) !Wave {
        if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.InvalidWave;
        const end = @as(usize, std.mem.readInt(u32, bytes[4..8], .little)) + 8;
        if (end > bytes.len or end < 12) return error.InvalidWave;
        var format: ?[]const u8 = null;
        var samples: ?[]const u8 = null;
        var offset: usize = 12;
        while (offset + 8 <= end) {
            const size = std.mem.readInt(u32, bytes[offset + 4 ..][0..4], .little);
            const start = offset + 8;
            if (size > end - start) return error.InvalidWave;
            const chunk = bytes[start..][0..size];
            if (std.mem.eql(u8, bytes[offset..][0..4], "fmt ")) format = chunk;
            if (std.mem.eql(u8, bytes[offset..][0..4], "data")) samples = chunk;
            offset = start + size + (size & 1);
        }
        const fmt = format orelse return error.InvalidWave;
        const data = samples orelse return error.InvalidWave;
        if (fmt.len < 16 or std.mem.readInt(u16, fmt[0..2], .little) != 1 or std.mem.readInt(u16, fmt[14..16], .little) != 16) return error.UnsupportedWave;
        const channels = std.mem.readInt(u16, fmt[2..4], .little);
        const rate = std.mem.readInt(u32, fmt[4..8], .little);
        if (channels < 1 or channels > 2 or rate < 8000 or rate > 192000) return error.UnsupportedWave;
        const stride = channels * 2;
        if (std.mem.readInt(u16, fmt[12..14], .little) != stride or data.len == 0 or data.len % stride != 0) return error.InvalidWave;
        return .{ .samples = data, .rate = rate, .channels = channels };
    }
};

const quantum_limit = 8192;

pub const Feedback = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    node: ?*pipewire.Node = null,
    path: ?[]u8 = null,
    bytes: ?[]u8 = null,
    wave: Wave = undefined,
    position: f64 = 0,
    deadline: i64 = 0,

    pub fn playing(self: *Feedback) bool {
        const node = self.node orelse return false;
        return switch (node.state.load(.acquire)) {
            .connecting, .paused, .streaming => std.Io.Clock.awake.now(self.io).toMicroseconds() < self.deadline,
            .failed, .finished => false,
        };
    }

    fn stop(self: *Feedback) void {
        if (self.node) |node| node.destroy();
        self.node = null;
        self.position = 0;
        self.deadline = 0;
    }

    pub fn play(self: *Feedback, path: []const u8) void {
        if (self.playing()) return;
        self.stop();
        if (self.bytes == null or self.path == null or !std.mem.eql(u8, self.path.?, path)) {
            if (self.bytes) |old| self.allocator.free(old);
            if (self.path) |old| self.allocator.free(old);
            self.bytes = null;
            self.path = null;
            const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(4 * 1024 * 1024)) catch return;
            const wave = Wave.parse(bytes) catch return self.allocator.free(bytes);
            self.path = self.allocator.dupe(u8, path) catch return self.allocator.free(bytes);
            self.bytes = bytes;
            self.wave = wave;
        }
        self.position = 0;
        var format: [256]u8 align(8) = undefined;
        var builder = Pod.Builder.init(&format, spa.SPA_TYPE_OBJECT_Format, spa.SPA_PARAM_EnumFormat) catch unreachable;
        builder.identifier(spa.SPA_FORMAT_mediaType, spa.SPA_MEDIA_TYPE_audio) catch unreachable;
        builder.identifier(spa.SPA_FORMAT_mediaSubtype, spa.SPA_MEDIA_SUBTYPE_dsp) catch unreachable;
        builder.identifier(spa.SPA_FORMAT_AUDIO_format, spa.SPA_AUDIO_FORMAT_DSP_F32) catch unreachable;
        const enum_format = builder.view().bytes;
        const ports = [_]pipewire.PortSpec{
            .{ .enum_format = enum_format, .properties = &.{ .{ "port.name", "output_FL" }, .{ "audio.channel", "FL" }, .{ "format.dsp", "32 bit float mono audio" } } },
            .{ .enum_format = enum_format, .properties = &.{ .{ "port.name", "output_FR" }, .{ "audio.channel", "FR" }, .{ "format.dsp", "32 bit float mono audio" } } },
        };
        var stream: [256]u8 align(8) = undefined;
        var stream_builder = Pod.Builder.init(&stream, spa.SPA_TYPE_OBJECT_Format, spa.SPA_PARAM_EnumFormat) catch unreachable;
        stream_builder.identifier(spa.SPA_FORMAT_mediaType, spa.SPA_MEDIA_TYPE_audio) catch unreachable;
        stream_builder.identifier(spa.SPA_FORMAT_mediaSubtype, spa.SPA_MEDIA_SUBTYPE_raw) catch unreachable;
        stream_builder.identifier(spa.SPA_FORMAT_AUDIO_format, spa.SPA_AUDIO_FORMAT_F32P) catch unreachable;
        stream_builder.integer(spa.SPA_FORMAT_AUDIO_channels, 2) catch unreachable;
        stream_builder.ids(spa.SPA_FORMAT_AUDIO_position, &.{ spa.SPA_AUDIO_CHANNEL_FL, spa.SPA_AUDIO_CHANNEL_FR }) catch unreachable;
        self.deadline = std.Io.Clock.awake.now(self.io).toMicroseconds() + 5_000_000 + @as(i64, @intCast(self.wave.samples.len * 1_000_000 / (self.wave.rate * self.wave.channels * 2)));
        self.node = pipewire.Node.create(self.allocator, self.io, self.environ, .{
            .properties = &.{
                .{ "media.type", "Audio" },
                .{ "media.category", "Playback" },
                .{ "media.role", "Event" },
                .{ "media.class", "Stream/Output/Audio" },
                .{ "node.name", "desktop-feedback" },
                .{ "node.description", "Volume feedback" },
                .{ "node.autoconnect", "true" },
            },
            .ports = &ports,
            .format = stream_builder.view().bytes,
        }, .{ .context = self, .format = &format_buffers, .process = mainloop.erase(process) }) catch null;
        if (self.node == null) self.stop();
    }

    pub fn deinit(self: *Feedback) void {
        self.stop();
        if (self.bytes) |bytes| self.allocator.free(bytes);
        if (self.path) |path| self.allocator.free(path);
        self.* = .{ .allocator = self.allocator, .io = self.io, .environ = self.environ };
    }

    fn format_buffers(_: *anyopaque, _: u32, _: []const u8, out: []align(8) u8) ?[]const u8 {
        var builder = Pod.Builder.init(out, spa.SPA_TYPE_OBJECT_ParamBuffers, spa.SPA_PARAM_Buffers) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_buffers, 2) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_blocks, 1) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_size, quantum_limit * @sizeOf(f32)) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_stride, @sizeOf(f32)) catch return null;
        return builder.view().bytes;
    }

    fn process(self: *Feedback, cycle: *pipewire.Cycle) void {
        if (cycle.rate == 0) return;
        const frames_total = self.wave.samples.len / (@as(usize, self.wave.channels) * 2);
        const step = @as(f64, @floatFromInt(self.wave.rate)) / @as(f64, @floatFromInt(cycle.rate));
        var frames: usize = @intCast(@min(cycle.duration, quantum_limit));
        for (cycle.buffers) |buffer| if (buffer) |value| {
            frames = @min(frames, value.data.len / @sizeOf(f32));
        };
        for (cycle.buffers, 0..) |buffer, channel| {
            const value = buffer orelse continue;
            const out: [*]align(1) f32 = @ptrCast(value.data.ptr);
            const source = @min(channel, self.wave.channels - 1);
            for (0..frames) |index| {
                const at = self.position + @as(f64, @floatFromInt(index)) * step;
                const first: usize = @intFromFloat(@floor(at));
                const weight: f32 = @floatCast(at - @floor(at));
                out[index] = (1 - weight) * self.sample(first, source, frames_total) + weight * self.sample(first + 1, source, frames_total);
            }
            value.chunk.* = .{ .offset = 0, .size = @intCast(frames * @sizeOf(f32)), .stride = @sizeOf(f32), .flags = 0 };
        }
        self.position += @as(f64, @floatFromInt(frames)) * step;
        if (self.position >= @as(f64, @floatFromInt(frames_total)) + @as(f64, @floatFromInt(frames)) * step) cycle.finished = true;
    }

    fn sample(self: *const Feedback, frame: usize, channel: usize, frames_total: usize) f32 {
        if (frame >= frames_total) return 0;
        const at = (frame * self.wave.channels + channel) * 2;
        const value = std.mem.readInt(i16, self.wave.samples[at..][0..2], .little);
        return @as(f32, @floatFromInt(value)) / 32768.0;
    }
};

test "PCM WAV validates chunks, format, and complete frames" {
    var bytes: [48]u8 = @splat(0);
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 40, .little);
    @memcpy(bytes[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], 48000, .little);
    std.mem.writeInt(u16, bytes[32..34], 2, .little);
    std.mem.writeInt(u16, bytes[34..36], 16, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], 4, .little);
    const wave = try Wave.parse(&bytes);
    try std.testing.expectEqual(@as(u32, 48000), wave.rate);
    try std.testing.expectEqual(@as(usize, 4), wave.samples.len);
    try std.testing.expectError(error.InvalidWave, Wave.parse(bytes[0..47]));
    std.mem.writeInt(u32, bytes[40..44], 1000, .little);
    try std.testing.expectError(error.InvalidWave, Wave.parse(&bytes));
    std.mem.writeInt(u32, bytes[40..44], 3, .little);
    try std.testing.expectError(error.InvalidWave, Wave.parse(&bytes));
    std.mem.writeInt(u32, bytes[40..44], 4, .little);
    std.mem.writeInt(u16, bytes[20..22], 3, .little);
    try std.testing.expectError(error.UnsupportedWave, Wave.parse(&bytes));
}

test "feedback resamples to the graph rate and finishes after a silent quantum" {
    var env: testing.Env = undefined;
    try env.init();
    defer env.deinit();
    var samples: [8]u8 = undefined;
    for (0..4) |index| std.mem.writeInt(i16, samples[index * 2 ..][0..2], @intCast(index * 8192), .little);
    var player = Feedback{ .allocator = std.testing.allocator, .io = std.testing.io, .environ = &env.map, .wave = .{ .samples = &samples, .rate = 24000, .channels = 1 } };
    var left: [8]f32 = undefined;
    var right: [8]f32 = undefined;
    var chunks: [2]spa.spa_chunk = undefined;
    var buffers = [_]?pipewire.Buffer{ .{ .data = std.mem.sliceAsBytes(&left), .chunk = &chunks[0] }, .{ .data = std.mem.sliceAsBytes(&right), .chunk = &chunks[1] } };
    var cycle: pipewire.Cycle = .{ .duration = 8, .rate = 48000, .buffers = &buffers };
    Feedback.process(&player, &cycle);
    try std.testing.expectEqualSlices(f32, &.{ 0, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.375 }, &left);
    try std.testing.expectEqualSlices(f32, &left, &right);
    try std.testing.expectEqual(@as(u32, 32), chunks[0].size);
    try std.testing.expect(!cycle.finished);
    Feedback.process(&player, &cycle);
    try std.testing.expect(cycle.finished);
    try std.testing.expectEqual(@as(f32, 0), left[0]);
}
