//! Direct PipeWire audio control and event-driven discovery on the main context.
const std = @import("std");
const mainloop = @import("desktop-loop");
const Registry = @import("desktop-audio-registry.zig").Registry;
// Test builds account for service state and asynchronous callback allocations.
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
pub fn target(text: []const u8) !Target {
    if (std.mem.eql(u8, text, "@DEFAULT_AUDIO_SINK@")) return .output;
    if (std.mem.eql(u8, text, "@DEFAULT_AUDIO_SOURCE@")) return .input;
    const id = std.fmt.parseInt(u32, text, 10) catch return error.InvalidAudioTarget;
    if (id == 0 or id == std.math.maxInt(u32)) return error.InvalidAudioTarget;
    return .{ .id = id };
}
pub const Change = union(enum) { volume: f64, mute: bool, toggle, step: i16, default };
pub const Result = union(enum) { value: State, failure: anyerror };
pub const Completion = *const fn (?*anyopaque, Result) void;
fn copy(buffer: []u8, text: [*c]const u8) void {
    if (text == null) return;
    const source = std.mem.span(text);
    @memcpy(buffer[0..@min(buffer.len - 1, source.len)], source[0..@min(buffer.len - 1, source.len)]);
}
fn classOf(text: []const u8) ?Class {
    for ([_][]const u8{ "Audio/Sink", "Audio/Source", "Stream/Output/Audio", "Stream/Input/Audio" }, [_]Class{ .output, .input, .playback, .recording }) |name, class| {
        if (std.mem.eql(u8, text, name)) return class;
    }
    return null;
}
fn isTrue(value: [*c]const u8) bool {
    return value != null and std.mem.eql(u8, std.mem.span(value), "true");
}
fn isActiveRecording(item: Node) bool {
    return item.class == .recording and item.running and !item.capture_sink;
}
pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    callback: *const fn (?*anyopaque, *Service) void,
    data: ?*anyopaque,
    registry: ?*Registry = null,
    calls: std.ArrayList(*Call) = .empty,
    nodes: std.ArrayList(Node) = .empty,
    timer: u32 = 0,
    idle: u32 = 0,
    epoch: u64 = 0,
    refs: usize = 1,
    ready: bool = false,
    stopped: bool = false,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, callback: *const fn (?*anyopaque, *Service) void, data: ?*anyopaque) !*Service {
        const self = try allocator.create(Service);
        self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .callback = callback, .data = data };
        self.connect();
        self.timer = loop.timeoutSeconds(5, self, maintain);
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
        if (self.idle != 0) _ = self.loop.remove(self.idle);
        self.idle = 0;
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
        self.registry = Registry.create(self.allocator, self.io, self.environ, self.loop, &changed, self) catch null;
    }
    fn changed(data: ?*anyopaque) void {
        @as(*Service, @ptrCast(@alignCast(data))).schedule();
    }
    fn schedule(self: *Service) void {
        if (!self.stopped and self.idle == 0) self.idle = self.loop.timeout(0, self, updated);
    }
    fn updated(self: *Service) bool {
        self.idle = 0;
        if (self.registry) |registry| {
            if (registry.failed) {
                self.reset();
                self.notify();
                return false;
            }
            self.ready = registry.ready;
        }
        self.rebuild();
        self.notify();
        return false;
    }
    fn notify(self: *Service) void {
        if (!self.stopped) self.callback(self.data, self);
    }
    fn defaultId(self: *Service, class: [*:0]const u8) u32 {
        const registry = self.registry orelse return std.math.maxInt(u32);
        const name = registry.defaultName(std.mem.eql(u8, std.mem.span(class), "Audio/Sink")) orelse return std.math.maxInt(u32);
        for (registry.objects.items) |object| {
            if (object.kind != .node) continue;
            const node_name = object.property("node.name");
            const media = object.property("media.class");
            if (node_name != null and media != null and std.mem.eql(u8, std.mem.span(node_name), name) and std.mem.eql(u8, std.mem.span(media), std.mem.span(class))) return object.id;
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
            const media = object.property("media.class");
            if (media == null) continue;
            const class = classOf(std.mem.span(media)) orelse continue;
            var entry = Node{ .id = object.id, .class = class, .state = self.volume(object.id), .is_default = object.id == output or object.id == input, .running = object.running, .capture_sink = isTrue(object.property("stream.capture.sink")) };
            copy(&entry.name, object.property("node.name"));
            const title_keys: [4][*:0]const u8 = if (class == .playback or class == .recording) .{ "application.name", "node.description", "node.nick", "node.name" } else .{ "node.description", "application.name", "node.nick", "node.name" };
            for (title_keys) |key| {
                const title = object.property(key);
                if (title != null) {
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
        const item = self.node(wanted) orelse {
            callback(data, .{ .failure = error.AudioUnavailable });
            return;
        };
        var ok: i32 = 0;
        var expected: ?State = null;
        if (change == .default) {
            switch (item.class) {
                .output, .input => {},
                else => {
                    callback(data, .{ .failure = error.InvalidDefaultDevice });
                    return;
                },
            }
            ok = @intFromBool(self.registry.?.setDefault(item.class == .output, std.mem.sliceTo(&item.name, 0)));
        } else {
            const current = self.state(wanted) orelse {
                callback(data, .{ .failure = error.AudioUnavailable });
                return;
            };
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
            if (change == .volume and !std.math.isFinite(change.volume)) {
                callback(data, .{ .failure = error.InvalidVolume });
                return;
            }
            var control = Mixer.read(self.registry.?, item.id) orelse {
                callback(data, .{ .failure = error.AudioUnavailable });
                return;
            };
            ok = @intFromBool(control.write(if (change == .volume or change == .step) expected.?.percent else null, if (change == .volume) null else expected.?.muted));
        }
        if (ok == 0) {
            callback(data, .{ .failure = error.AudioWriteRejected });
            return;
        }
        const ticket = self.registry.?.sync() orelse {
            callback(data, .{ .failure = error.AudioWriteRejected });
            return;
        };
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
        if (self.source != 0) _ = self.service.loop.remove(self.source);
        self.source = self.service.loop.idle(self, poll);
    }
    fn again(self: *Call) void {
        self.source = self.service.loop.timeout(5, self, poll);
    }
    fn poll(self: *Call) bool {
        self.source = 0;
        if (self.cancelled) {
            self.finish(.{ .failure = error.Cancelled });
            return false;
        }
        if (self.service.stopped or self.epoch != self.service.epoch or self.service.registry == null or self.service.registry.?.failed) {
            self.finish(.{ .failure = error.AudioDisconnected });
            return false;
        }
        if (std.Io.Clock.awake.now(self.service.io).toMicroseconds() >= self.deadline) {
            self.finish(.{ .failure = error.AudioTimedOut });
            return false;
        }
        const registry = self.service.registry.?;
        if (registry.find(self.target.id) == null) {
            self.finish(.{ .failure = error.AudioUnavailable });
            return false;
        }
        if (registry.completed < self.ticket) {
            self.again();
            return false;
        }
        const actual = self.service.state(self.target) orelse {
            self.again();
            return false;
        };
        const confirmed = if (self.expected) |expected|
            @abs(actual.percent - expected.percent) < 0.01 and actual.muted == expected.muted
        else
            self.service.defaultId(if (self.default_class.? == .output) "Audio/Sink" else "Audio/Source") == self.target.id;
        if (confirmed) self.finish(.{ .value = actual }) else self.again();
        return false;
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
    // Include parser tests even when only control APIs are used.
    _ = @import("desktop-audio-defaults.zig");
    _ = Mixer;
    _ = @import("desktop-audio-registry.zig");
}

test "audio target names and media classes are explicit" {
    try std.testing.expectEqual(Target.output, try target("@DEFAULT_AUDIO_SINK@"));
    try std.testing.expectEqual(Target{ .id = 42 }, try target("42"));
    try std.testing.expectError(error.InvalidAudioTarget, target("0"));
    try std.testing.expectError(error.InvalidAudioTarget, target("4294967295"));
    try std.testing.expectEqual(Class.recording, classOf("Stream/Input/Audio").?);
    try std.testing.expectEqual(@as(?Class, null), classOf("Video/Source"));
    try std.testing.expect(isActiveRecording(.{ .id = 1, .class = .recording, .running = true }));
    try std.testing.expect(!isActiveRecording(.{ .id = 2, .class = .recording, .running = false }));
    try std.testing.expect(!isActiveRecording(.{ .id = 3, .class = .recording, .running = true, .capture_sink = true }));
    try std.testing.expect(!isActiveRecording(.{ .id = 4, .class = .playback, .running = true }));
}

// Audio control through cached PipeWire Props and device Route parameters.
const Mixer = struct {
    const p = @import("desktop-spa.zig");
    const Object = @import("desktop-audio-registry.zig").Object;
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
            // Keep the desktop's existing first-channel, cubic volume scale.
            const linear: f64 = if (self.count > 0) self.channels[0] else self.scalar;
            return @min(std.math.cbrt(linear) * 100, 100);
        }
        fn scaled(self: *const Control, percent_value: f64) [64]f32 {
            const value = std.math.clamp(percent_value, 0, 100) / 100;
            const linear = value * value * value;
            var result = self.channels;
            for (result[0..self.count]) |*channel| {
                // Preserve relative channel levels. At silence there is no balance
                // to recover, so start all channels at the requested level.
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

    pub fn read(registry: *Registry, id: u32) ?Control {
        const node = registry.find(id) orelse return null;
        if (node.kind != .node) return null;
        const device_id = node.property("device.id");
        const profile = node.property("card.profile.device");
        if (device_id != null and profile != null) route: {
            const device_number = std.fmt.parseInt(u32, std.mem.span(device_id), 10) catch break :route;
            const profile_number = std.fmt.parseInt(i32, std.mem.span(profile), 10) catch break :route;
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
        }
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
        try std.testing.expectEqual(@as(u32, p.SPA_PARAM_Route), object.id());
        try std.testing.expectEqual(@as(i32, 7), try object.property(p.SPA_PARAM_ROUTE_index).?.integer());
        try std.testing.expectEqual(@as(i32, 3), try object.property(p.SPA_PARAM_ROUTE_device).?.integer());
        try std.testing.expect(try object.property(p.SPA_PARAM_ROUTE_save).?.boolean());
        try std.testing.expect(decoded.fill(object.property(p.SPA_PARAM_ROUTE_props).?));
        try std.testing.expect(!decoded.muted);
        try std.testing.expectApproxEqAbs(@as(f64, 75), decoded.percent(), 0.0001);
    }

    test "native reader accepts scalar-only Props from C layouts" {
        // spa_pod, spa_pod_object_body and spa_pod_prop as laid out in the SPA headers.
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

// Bounded PCM WAV decoding and event playback through a native PipeWire node.
// The node offers one 32-bit float DSP port per output channel, like a JACK
// client, so the sink links it without a converter in this process; the
// sound is resampled to the graph rate as it plays.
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

/// The largest graph quantum a DSP port buffer must hold, as pw_filter assumes.
const quantum_limit = 8192;

pub const Feedback = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    node: ?*pipewire.Node = null,
    bytes: ?[]u8 = null,
    wave: Wave = undefined,
    /// Playback position in source frames; advanced on the node thread.
    position: f64 = 0,
    deadline: i64 = 0,

    pub fn playing(self: *Feedback) bool {
        const node = self.node orelse return false;
        return switch (node.state.load(.acquire)) {
            .connecting, .paused, .streaming => std.Io.Clock.awake.now(self.io).toMicroseconds() < self.deadline,
            .failed, .finished => false,
        };
    }

    pub fn play(self: *Feedback, path: []const u8) void {
        if (self.playing()) return;
        self.deinit();
        const bytes = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(4 * 1024 * 1024)) catch return;
        self.wave = Wave.parse(bytes) catch {
            self.allocator.free(bytes);
            return;
        };
        self.bytes = bytes;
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
        // The session manager links audio streams by the stream format their
        // node reports: planar float stereo, one channel per DSP port.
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
        }, .{ .context = self, .format = &format_buffers, .process = &process }) catch null;
        if (self.node == null) self.deinit();
    }

    pub fn deinit(self: *Feedback) void {
        if (self.node) |node| node.destroy();
        if (self.bytes) |bytes| self.allocator.free(bytes);
        self.* = .{ .allocator = self.allocator, .io = self.io, .environ = self.environ, .loop = self.loop };
    }

    fn format_buffers(_: *anyopaque, _: u32, _: []const u8, out: []align(8) u8) ?[]const u8 {
        var builder = Pod.Builder.init(out, spa.SPA_TYPE_OBJECT_ParamBuffers, spa.SPA_PARAM_Buffers) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_buffers, 2) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_blocks, 1) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_size, quantum_limit * @sizeOf(f32)) catch return null;
        builder.integer(spa.SPA_PARAM_BUFFERS_stride, @sizeOf(f32)) catch return null;
        return builder.view().bytes;
    }

    /// Writes one quantum per channel, interpolating source frames linearly.
    fn process(context: *anyopaque, cycle: *pipewire.Cycle) void {
        const self: *Feedback = @ptrCast(@alignCast(context));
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
        // One silent quantum after the sound lets the sink drain its last samples.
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
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    var samples: [8]u8 = undefined;
    for (0..4) |index| std.mem.writeInt(i16, samples[index * 2 ..][0..2], @intCast(index * 8192), .little);
    var player = Feedback{ .allocator = std.testing.allocator, .io = std.testing.io, .environ = environ, .loop = loop, .wave = .{ .samples = &samples, .rate = 24000, .channels = 1 } };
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
