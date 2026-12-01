//! Sound cards for the audio session. Each ALSA card found in sysfs is opened
//! directly through Linux /dev/snd/controlC* ioctls (desktop-alsa.zig), without
//! loading PipeWire's libspa-alsa.so plugin. The card is exported to the
//! PipeWire daemon as a native client-device, so clients see its profiles and
//! routes and set volumes and mutes, and this module creates a named adapter
//! node in the daemon for each PCM in the active profile. Names, descriptions
//! and priorities follow WirePlumber's ALSA monitor, so saved defaults and
//! routes carry over.
const std = @import("std");
const alsa = @import("desktop-alsa.zig");
const spa = @import("desktop-spa.zig");
const wire = @import("desktop-pipewire.zig");
const Pod = @import("desktop-audio-pod.zig");
const Session = @import("desktop-audio-session.zig").Session;
const Loop = @import("desktop-audio-session.zig").Loop;

/// Owned string pairs in insertion order.
pub const Props = struct {
    arena: std.heap.ArenaAllocator,
    items: std.ArrayList(Pair) = .empty,

    pub const Pair = struct { key: [:0]const u8, value: [:0]const u8 };

    pub fn init(a: std.mem.Allocator) Props {
        return .{ .arena = .init(a) };
    }
    pub fn deinit(self: *Props) void {
        self.arena.deinit();
    }
    pub fn clear(self: *Props) void {
        _ = self.arena.reset(.retain_capacity);
        self.items = .empty;
    }
    pub fn get(self: *const Props, key: []const u8) ?[:0]const u8 {
        for (self.items.items) |item| if (std.mem.eql(u8, item.key, key)) return item.value;
        return null;
    }
    pub fn flag(self: *const Props, key: []const u8) bool {
        const value = self.get(key) orelse return false;
        return std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
    }
    pub fn set(self: *Props, key: []const u8, value: []const u8) !void {
        const a = self.arena.allocator();
        const owned = try a.dupeSentinel(u8, value, 0);
        for (self.items.items) |*item| if (std.mem.eql(u8, item.key, key)) {
            item.value = owned;
            return;
        };
        try self.items.append(a, .{ .key = try a.dupeSentinel(u8, key, 0), .value = owned });
    }
    pub fn setDefault(self: *Props, key: []const u8, value: []const u8) !void {
        if (self.get(key) == null) try self.set(key, value);
    }
    pub fn print(self: *Props, key: []const u8, comptime format: []const u8, arguments: anytype) !void {
        var buffer: [512]u8 = undefined;
        try self.set(key, std.fmt.bufPrint(&buffer, format, arguments) catch return error.ValueTooLong);
    }
    /// Copies a dictionary received from the daemon.
    pub fn updateWire(self: *Props, d: *wire.Dict) !void {
        while (try d.next()) |entry| if (entry.value) |value| try self.set(entry.key, value);
    }
    /// Writes the pairs as a PipeWire dictionary: Struct(Int n, (String, String)*).
    pub fn write(self: *const Props, writer: *wire.Writer) void {
        writer.beginStruct();
        writer.int(@intCast(self.items.items.len));
        for (self.items.items) |item| {
            writer.string(item.key);
            writer.string(item.value);
        }
        writer.endStruct();
    }
};

/// Characters WirePlumber keeps in device and node names; others become '_'.
pub fn sanitize(buffer: []u8, text: []const u8) []const u8 {
    const length = @min(buffer.len, text.len);
    for (text[0..length], buffer[0..length]) |char, *slot| {
        slot.* = if (std.ascii.isAlphanumeric(char) or char == '_' or char == '-' or char == '.') char else '_';
    }
    return buffer[0..length];
}

/// The value of `E:key=` in a udev database record.
pub fn udevProperty(record: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, record, '\n');
    while (lines.next()) |line| {
        if (line.len < key.len + 3 or !std.mem.startsWith(u8, line, "E:")) continue;
        if (std.mem.startsWith(u8, line[2..], key) and line[2 + key.len] == '=') return line[3 + key.len ..];
    }
    return null;
}

/// The card's name from /proc/asound/cards: " 1 [PCH  ]: HDA-Intel - HDA Intel PCH".
pub fn cardName(cards: []const u8, number: u32) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, cards, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trimStart(u8, line, " ");
        const space = std.mem.indexOfScalar(u8, trimmed, ' ') orelse continue;
        const index = std.fmt.parseInt(u32, trimmed[0..space], 10) catch continue;
        if (index != number) continue;
        const dash = std.mem.indexOf(u8, trimmed, " - ") orelse return null;
        return std.mem.trim(u8, trimmed[dash + 3 ..], " ");
    }
    return null;
}

/// Device properties for card `number`, as WirePlumber's ALSA monitor sets
/// them. Returns false when udev marks the card to be ignored.
pub fn deviceProperties(props: *Props, number: u32, udev: []const u8, name: ?[]const u8) !bool {
    if (udevProperty(udev, "ACP_IGNORE")) |value| if (std.mem.eql(u8, value, "1")) return false;
    if (udevProperty(udev, "PULSE_IGNORE")) |value| if (std.mem.eql(u8, value, "1")) return false;
    try props.print("api.alsa.path", "hw:{d}", .{number});
    try props.print("api.alsa.card", "{d}", .{number});
    try props.set("device.api", "alsa");
    try props.set("device.subsystem", "sound");
    try props.set("media.class", "Audio/Device");
    const bus_path = udevProperty(udev, "ID_PATH");
    const form_factor = udevProperty(udev, "SOUND_FORM_FACTOR");
    const bus = udevProperty(udev, "ID_BUS");
    const product = udevProperty(udev, "ID_MODEL_FROM_DATABASE") orelse udevProperty(udev, "ID_MODEL_ENC");
    const vendor = udevProperty(udev, "ID_VENDOR_FROM_DATABASE") orelse udevProperty(udev, "ID_VENDOR_ENC");
    const class = udevProperty(udev, "SOUND_CLASS");
    if (bus_path) |value| try props.set("device.bus-path", value);
    if (form_factor) |value| try props.set("device.form-factor", value);
    if (bus) |value| try props.set("device.bus", value);
    if (product) |value| try props.set("device.product.name", value);
    if (vendor) |value| try props.set("device.vendor.name", value);
    if (udevProperty(udev, "ID_MODEL_ID")) |value| try props.set("device.product.id", value);
    if (udevProperty(udev, "ID_VENDOR_ID")) |value| try props.set("device.vendor.id", value);
    if (class) |value| try props.set("device.class", value);
    if (name) |value| {
        try props.set("api.alsa.card.name", value);
        try props.set("device.nick", value);
    }
    var buffer: [256]u8 = undefined;
    var fallback: [16]u8 = undefined;
    const base = udevProperty(udev, "ID_ID") orelse bus_path orelse (std.fmt.bufPrint(&fallback, "{d}", .{number}) catch unreachable);
    try props.print("device.name", "alsa_card.{s}", .{sanitize(&buffer, base)});
    const description = if (name != null and std.mem.eql(u8, name.?, "Loopback"))
        "Loopback"
    else if (form_factor != null and std.mem.eql(u8, form_factor.?, "internal"))
        "Built-in Audio"
    else if (class != null and std.mem.eql(u8, class.?, "modem"))
        "Modem"
    else
        product orelse name orelse "Unknown device";
    try props.set("device.description", description);
    const icons = [_][2][]const u8{
        .{ "microphone", "audio-input-microphone" }, .{ "webcam", "camera-web" },      .{ "handset", "phone" },
        .{ "portable", "multimedia-player" },        .{ "tv", "video-display" },       .{ "headset", "audio-headset" },
        .{ "headphone", "audio-headphones" },        .{ "speaker", "audio-speakers" }, .{ "hands-free", "audio-handsfree" },
    };
    var icon: []const u8 = if (class != null and std.mem.eql(u8, class.?, "modem")) "modem" else "audio-card";
    if (form_factor) |value| for (icons) |entry| if (std.mem.eql(u8, entry[0], value)) {
        icon = entry[1];
    };
    if (bus) |value| try props.print("device.icon-name", "{s}-analog-{s}", .{ icon, value }) else try props.print("device.icon-name", "{s}-analog", .{icon});
    return true;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}
fn isHdmi(profile: []const u8) bool {
    return std.mem.startsWith(u8, profile, "hdmi-") or std.mem.indexOf(u8, profile, "HDMI") != null;
}

/// Completes the properties for a PCM into those of a session node: name,
/// description, nick, class and priority.
pub fn nodeProperties(props: *Props, device: *const Props, factory: []const u8, device_global: u32) !void {
    try props.print("device.id", "{d}", .{device_global});
    try props.set("factory.name", factory);
    try props.set("node.pause-on-idle", "false");
    // Device nodes keep their own channel layout and expose monitor ports.
    try props.set("adapter.auto-port-config", "{ mode = dsp monitor = true control = false position = preserve }");
    const stream = props.get("api.alsa.pcm.stream") orelse "unknown";
    const capture = std.mem.eql(u8, stream, "capture");
    const dev = props.get("api.alsa.pcm.device") orelse props.get("alsa.device") orelse "0";
    const subdev = props.get("api.alsa.pcm.subdevice") orelse props.get("alsa.subdevice") orelse "0";
    var profile_buffer: [128]u8 = undefined;
    const profile: []const u8 = props.get("device.profile.name") orelse (std.fmt.bufPrint(&profile_buffer, "{s}.{s}.{s}", .{ stream, dev, subdev }) catch stream);
    const profile_description = props.get("device.profile.description");
    if (props.get("priority.driver") == null) {
        const dev_number = std.fmt.parseInt(i32, dev, 10) catch 0;
        const subdev_number = std.fmt.parseInt(i32, subdev, 10) catch 0;
        var priority: i32 = if (dev_number == 0) 1000 else 744;
        if (capture) priority += 1000;
        priority -= dev_number * 16 + subdev_number;
        if (std.mem.startsWith(u8, profile, "pro-")) {
            priority += 500;
        } else if (std.mem.startsWith(u8, profile, "analog-")) {
            priority += 9;
        } else if (std.mem.startsWith(u8, profile, "iec958-")) {
            priority += 8;
        } else if (std.mem.startsWith(u8, profile, "HiFi") and std.mem.endsWith(u8, profile, ": sink")) {
            priority += 9;
        }
        if (std.mem.eql(u8, device.get("device.bus") orelse "", "usb")) priority += 100;
        try props.print("priority.driver", "{d}", .{priority});
        try props.print("priority.session", "{d}", .{priority});
    }
    try props.setDefault("media.class", if (capture) "Audio/Source" else "Audio/Sink");
    if (props.get("node.name") == null) {
        const device_name = device.get("device.name") orelse "unnamed-device";
        const card = if (std.mem.startsWith(u8, device_name, "alsa_card.")) device_name["alsa_card.".len..] else device_name;
        var raw: [384]u8 = undefined;
        const name = std.fmt.bufPrint(&raw, "{s}.{s}.{s}", .{ if (capture) "alsa_input" else "alsa_output", card, profile }) catch return error.ValueTooLong;
        var clean: [384]u8 = undefined;
        try props.set("node.name", sanitize(&clean, name));
    }
    var nick = nonEmpty(props.get("node.nick")) orelse nonEmpty(props.get("hdmi.product.name")) orelse nonEmpty(props.get("api.alsa.pcm.name")) orelse
        nonEmpty(props.get("alsa.name")) orelse nonEmpty(profile_description) orelse device.get("device.nick") orelse "";
    if (std.mem.eql(u8, nick, "USB Audio")) nick = device.get("device.nick") orelse nick;
    var nick_buffer: [256]u8 = undefined;
    try props.set("node.nick", replaceColons(&nick_buffer, nick));
    if (props.get("node.description") == null) {
        var description: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&description);
        writer.writeAll(nonEmpty(device.get("device.description")) orelse "unknown") catch {};
        const pcm = nonEmpty(props.get("api.alsa.pcm.name")) orelse nonEmpty(props.get("api.alsa.pcm.id")) orelse dev;
        if (profile_description) |text| {
            writer.print(" {s}", .{text}) catch {};
            const product = nonEmpty(props.get("hdmi.product.name")) orelse nonEmpty(props.get("alsa.name"));
            if (isHdmi(profile)) if (product) |name| {
                if (std.mem.indexOf(u8, name, "HDMI") == null and !std.mem.eql(u8, name, device.get("device.description") orelse "") and !std.mem.eql(u8, name, text))
                    writer.print(" [{s}]", .{name}) catch {};
            };
        } else if (!std.mem.eql(u8, subdev, "0")) {
            writer.print(" ({s} {s})", .{ pcm, subdev }) catch {};
        } else if (!std.mem.eql(u8, dev, "0")) {
            writer.print(" ({s})", .{pcm}) catch {};
        }
        var clean: [512]u8 = undefined;
        try props.set("node.description", replaceColons(&clean, writer.buffered()));
    }
    for (device.items.items) |item| {
        if (std.mem.startsWith(u8, item.key, "api.alsa.card.") or std.mem.startsWith(u8, item.key, "alsa.")) try props.setDefault(item.key, item.value);
    }
    if (device.get("device.form-factor")) |value| try props.set("device.form-factor", value);
}
fn replaceColons(buffer: []u8, text: []const u8) []const u8 {
    const length = @min(buffer.len, text.len);
    for (text[0..length], buffer[0..length]) |char, *slot| slot.* = if (char == ':') ' ' else char;
    return buffer[0..length];
}

/// Levels given to a route the first time it is used, as WirePlumber does:
/// 40% on the desktop's cubic scale for outputs, full for inputs.
const default_output_volume: f32 = 0.064;
const default_input_volume: f32 = 1.0;
const pollnval: u32 = 0x20;

const RouteState = struct { volumes: [2]f32, mute: bool, saved: bool };

/// A route's saved volume and mute, or the default level when it has none.
fn savedRouteState(session: *Session, key: []const u8, playback: bool) RouteState {
    const fallback: f32 = if (playback) default_output_volume else default_input_volume;
    var state: RouteState = .{ .volumes = .{ fallback, fallback }, .mute = false, .saved = false };
    if (session.state.route(key)) |entry| {
        for (&state.volumes, 0..) |*slot, ch| {
            slot.* = if (ch < entry.volumes.len) entry.volumes[ch] else if (entry.volumes.len > 0) entry.volumes[0] else fallback;
        }
        state.mute = entry.mute;
        state.saved = true;
    }
    return state;
}

/// A PCM node created in the daemon for one active device on this card.
pub const CardNode = struct {
    device_id: i32,
    proxy: u32,
    name: []u8,
};

pub const Card = struct {
    session: *Session,
    number: u32,
    props: Props,
    control: alsa.Control,
    topo: alsa.Topology,
    /// The exported device's proxy, and its global once the daemon binds it.
    proxy: u32,
    global: ?u32 = null,
    active_profile: i32 = 0,
    nodes: std.ArrayList(CardNode) = .empty,
    /// The active route index per logical device id.
    active_routes: std.AutoHashMapUnmanaged(i32, i32) = .empty,

    pub fn create(session: *Session, number: u32, initial_props: Props) !*Card {
        const a = session.allocator;
        var props = initial_props;
        var control = try alsa.Control.open(number);
        errdefer control.close();
        const card_info = try control.cardInfo();
        const card_id = std.mem.sliceTo(&card_info.id, 0);
        const card_driver = std.mem.sliceTo(&card_info.driver, 0);
        const card_name = std.mem.sliceTo(&card_info.name, 0);
        const card_long = std.mem.sliceTo(&card_info.longname, 0);
        const card_mixer = std.mem.sliceTo(&card_info.mixername, 0);
        const card_comp = std.mem.sliceTo(&card_info.components, 0);
        try props.print("alsa.card", "{d}", .{number});
        if (card_id.len > 0) {
            try props.set("alsa.id", card_id);
            try props.print("object.path", "alsa:native:{s}", .{card_id});
        }
        if (card_driver.len > 0) try props.set("alsa.driver_name", card_driver);
        if (card_name.len > 0) try props.set("alsa.card_name", card_name);
        if (card_long.len > 0) try props.set("alsa.long_card_name", card_long);
        if (card_mixer.len > 0) try props.set("alsa.mixer_name", card_mixer);
        if (card_comp.len > 0) try props.set("alsa.components", card_comp);

        const pcms = try control.enumPcms(a);
        defer a.free(pcms);
        const elements = try control.enumElements(a);
        defer a.free(elements);
        var topo = try alsa.buildTopology(a, pcms, elements);
        errdefer topo.deinit(a);
        alsa.refreshHardwareState(&control, &topo);
        control.subscribeEvents(true) catch {};

        const self = try a.create(Card);
        errdefer a.destroy(self);
        self.* = .{
            .session = session,
            .number = number,
            .props = props,
            .control = control,
            .topo = topo,
            .proxy = 0,
            .active_profile = topo.bestProfile(),
        };
        for (self.topo.devices.items) |*dev| {
            if (self.topo.bestRouteForDevice(dev.id)) |route_idx| {
                self.active_routes.put(a, dev.id, route_idx) catch {};
            }
        }
        // Export the client-device to PipeWire and announce its info + params.
        const connection = session.connection;
        self.proxy = connection.newId();
        const message = connection.begin();
        message.string("client-device");
        message.string("Spa:Pointer:Interface:Device");
        message.int(spa.SPA_VERSION_DEVICE);
        self.props.write(message);
        message.uint(self.proxy);
        _ = try connection.end(spa.PW_ID_CORE, spa.PW_CORE_METHOD_CREATE_OBJECT);
        self.emitInfo(spa.SPA_DEVICE_CHANGE_MASK_FLAGS | spa.SPA_DEVICE_CHANGE_MASK_PROPS | spa.SPA_DEVICE_CHANGE_MASK_PARAMS);
        session.loop.watch(self.control.fd, Loop.IN, &onControlEvent, self) catch {};
        return self;
    }

    pub fn destroy(self: *Card) void {
        const session = self.session;
        session.loop.unwatch(self.control.fd);
        self.clearNodes();
        self.nodes.deinit(session.allocator);
        session.destroyProxy(self.proxy);
        self.control.close();
        self.topo.deinit(session.allocator);
        self.active_routes.deinit(session.allocator);
        self.props.deinit();
        session.allocator.destroy(self);
    }

    pub fn name(self: *const Card) []const u8 {
        return self.props.get("device.name") orelse "";
    }

    /// Whether the node on logical device index `device` has something plugged
    /// in, or cannot tell, like built-in speakers and microphones.
    pub fn available(self: *const Card, device: i32) bool {
        return self.topo.deviceAvailability(device) != .no;
    }

    /// The daemon registered the exported device.
    pub fn bound(self: *Card, global: u32) void {
        self.global = global;
        self.rebuildNodes();
        self.restoreActiveRoutes();
        self.emitInfo(spa.SPA_DEVICE_CHANGE_MASK_PARAMS);
        self.session.scheduleRescan();
    }

    /// A method call from the daemon on the exported device.
    pub fn request(self: *Card, opcode: u8, body: *wire.Reader) wire.Error!void {
        switch (opcode) {
            // sync(seq)
            1 => {
                const seq = try body.int();
                self.emitResult(seq, 0, 0, null);
            },
            // enum_params(seq, id, index, max, filter)
            2 => {
                const seq = try body.int();
                const id = try body.id();
                const start_index = try body.uint();
                const max = try body.uint();
                _ = try body.raw(); // filter
                self.enumParams(seq, id, start_index, max);
            },
            // set_param(id, flags, param)
            3 => {
                const id = try body.id();
                _ = try body.uint(); // flags
                const param = try body.raw();
                self.setParam(id, param);
            },
            else => {},
        }
    }

    fn onControlEvent(data: ?*anyopaque, events: u32) void {
        const self: *Card = @ptrCast(@alignCast(data.?));
        // A disconnected card's control polls ERR forever and never reads;
        // stop watching it and leave the card to the /dev/snd rescan.
        if (events & (Loop.ERR | Loop.HUP | pollnval) != 0) {
            self.session.loop.unwatch(self.control.fd);
            return;
        }
        var changed = false;
        while (self.control.readEvent()) |_| changed = true;
        if (!changed) return;
        alsa.refreshHardwareState(&self.control, &self.topo);
        // Auto-switch route on jack plug/unplug for each active device.
        var route_switched = false;
        if (self.profileByIndex(self.active_profile)) |profile| {
            for (profile.deviceIds()) |dev_id| {
                if (self.topo.bestRouteForDevice(dev_id)) |best| {
                    const prev = self.active_routes.get(dev_id);
                    if (prev == null or prev.? != best) {
                        self.active_routes.put(self.session.allocator, dev_id, best) catch {};
                        route_switched = true;
                    }
                }
            }
        }
        if (route_switched) self.restoreActiveRoutes();
        self.emitInfo(spa.SPA_DEVICE_CHANGE_MASK_PARAMS);
        self.session.scheduleRescan();
    }

    fn profileByIndex(self: *const Card, index: i32) ?*const alsa.ProfileSpec {
        for (self.topo.profiles.items) |*profile| if (profile.index == index) return profile;
        return null;
    }

    fn routeByIndex(self: *Card, index: i32) ?*alsa.RouteSpec {
        for (self.topo.routes.items) |*route| if (route.index == index) return route;
        return null;
    }

    fn clearNodes(self: *Card) void {
        for (self.nodes.items) |node| {
            self.session.destroyProxy(node.proxy);
            self.session.allocator.free(node.name);
        }
        self.nodes.clearRetainingCapacity();
    }

    fn rebuildNodes(self: *Card) void {
        self.clearNodes();
        const global = self.global orelse return;
        const profile = self.profileByIndex(self.active_profile) orelse return;
        for (profile.deviceIds()) |dev_id| {
            const dev = self.topo.deviceById(dev_id) orelse continue;
            self.createDeviceNode(dev, global) catch |err| {
                std.log.warn("{s}: cannot create node: {s}", .{ self.name(), @errorName(err) });
            };
        }
    }

    fn createDeviceNode(self: *Card, dev: *const alsa.DeviceSpec, global: u32) !void {
        var props = Props.init(self.session.allocator);
        defer props.deinit();
        try props.print("api.alsa.path", "hw:{d},{d}", .{ self.number, dev.pcm_device });
        try props.set("api.alsa.pcm.stream", if (dev.playback) "playback" else "capture");
        try props.print("api.alsa.pcm.device", "{d}", .{dev.pcm_device});
        try props.print("alsa.device", "{d}", .{dev.pcm_device});
        try props.set("alsa.subdevice", "0");
        if (dev.pcm_id.slice().len > 0) try props.set("api.alsa.pcm.id", dev.pcm_id.slice());
        if (dev.pcm_name.slice().len > 0) {
            try props.set("api.alsa.pcm.name", dev.pcm_name.slice());
            try props.set("alsa.name", dev.pcm_name.slice());
        }
        try props.set("device.profile.name", dev.profile_name.slice());
        try props.set("device.profile.description", dev.profile_desc.slice());
        try props.print("card.profile.device", "{d}", .{dev.id});
        if (dev.hdmi_product.len > 0) try props.set("hdmi.product.name", dev.hdmi_product.slice());
        try props.set("audio.channels", "2");
        try props.set("audio.position", "[ FL, FR ]");

        const factory = if (dev.playback) "api.alsa.pcm.sink" else "api.alsa.pcm.source";
        try nodeProperties(&props, &self.props, factory, global);
        try self.session.uniqueNodeName(&props);
        const node_name = try self.session.allocator.dupe(u8, props.get("node.name").?);
        errdefer self.session.allocator.free(node_name);
        try self.nodes.ensureUnusedCapacity(self.session.allocator, 1);
        const proxy = try self.session.createObject("adapter", spa.PW_TYPE_INTERFACE_Node, 3, &props);
        self.nodes.appendAssumeCapacity(.{ .device_id = dev.id, .proxy = proxy, .name = node_name });
        std.log.info("{s}: node {s}", .{ self.name(), props.get("node.name").? });
    }

    fn restoreActiveRoutes(self: *Card) void {
        const profile = self.profileByIndex(self.active_profile) orelse return;
        var state_changed = false;
        for (profile.deviceIds()) |dev_id| {
            const route_idx = self.active_routes.get(dev_id) orelse (self.topo.bestRouteForDevice(dev_id) orelse continue);
            self.active_routes.put(self.session.allocator, dev_id, route_idx) catch {};
            const route = self.routeByIndex(route_idx) orelse continue;
            var key_buf: [512]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "{s}:{s}:{s}", .{ self.name(), if (route.playback) "output" else "input", route.name.slice() }) catch continue;
            const saved = savedRouteState(self.session, key, route.playback);
            self.applyRouteState(route, &saved.volumes, saved.mute, false);
            if (!saved.saved) {
                state_changed = (self.session.state.setRoute(key, saved.mute, &saved.volumes) catch false) or state_changed;
            }
        }
        if (state_changed) self.session.saveState();
    }

    fn applyRouteState(self: *Card, route: *alsa.RouteSpec, volumes: []const f32, mute: bool, save: bool) void {
        for (0..2) |ch| {
            route.volumes[ch] = if (ch < volumes.len) volumes[ch] else if (volumes.len > 0) volumes[0] else 1.0;
        }
        route.mute = mute;
        route.save = save;
        const soft = alsa.applyMixer(&self.control, route, &route.volumes, mute);
        self.syncNodeProps(route.device_id, &soft.soft_volumes, soft.soft_mute);
    }

    fn syncNodeProps(self: *Card, device_id: i32, volumes: []const f32, mute: bool) void {
        for (self.nodes.items) |node| if (node.device_id == device_id) {
            var buf: [256]u8 align(8) = undefined;
            var props = Pod.Builder.init(&buf, spa.SPA_TYPE_OBJECT_Props, spa.SPA_PARAM_Props) catch return;
            props.boolean(spa.SPA_PROP_mute, mute) catch return;
            props.floats(spa.SPA_PROP_channelVolumes, volumes) catch return;
            self.session.setParam(node.proxy, spa.SPA_PARAM_Props, props.view());
            return;
        };
    }

    fn setParam(self: *Card, id: u32, raw: []const u8) void {
        const view = Pod.View.init(raw) catch return;
        if (id == spa.SPA_PARAM_Profile) {
            const obj = view.object(spa.SPA_TYPE_OBJECT_ParamProfile) catch return;
            const index = (obj.property(spa.SPA_PARAM_PROFILE_index) orelse return).integer() catch return;
            if (self.profileByIndex(index) == null or index == self.active_profile) return;
            self.active_profile = index;
            self.rebuildNodes();
            self.restoreActiveRoutes();
            self.emitInfo(spa.SPA_DEVICE_CHANGE_MASK_PARAMS);
            self.session.scheduleRescan();
        } else if (id == spa.SPA_PARAM_Route) {
            const obj = view.object(spa.SPA_TYPE_OBJECT_ParamRoute) catch return;
            const index = (obj.property(spa.SPA_PARAM_ROUTE_index) orelse return).integer() catch return;
            const device_id = (obj.property(spa.SPA_PARAM_ROUTE_device) orelse return).integer() catch return;
            const route = self.routeByIndex(index) orelse return;
            if (route.device_id != device_id) return;
            const switched = if (self.active_routes.get(device_id)) |active| active != index else true;
            self.active_routes.put(self.session.allocator, device_id, index) catch {};
            var key_buf: [512]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "{s}:{s}:{s}", .{ self.name(), if (route.playback) "output" else "input", route.name.slice() }) catch return;
            var levels = route.volumes;
            var mute = route.mute;
            if (switched) {
                // A route that was not active has never been applied, so its
                // levels are only placeholders: start from its saved state.
                const saved = savedRouteState(self.session, key, route.playback);
                levels = saved.volumes;
                mute = saved.mute;
            }
            if (obj.property(spa.SPA_PARAM_ROUTE_props)) |props_view| {
                if (props_view.object(spa.SPA_TYPE_OBJECT_Props)) |props_obj| {
                    if (props_obj.property(spa.SPA_PROP_mute)) |m| mute = m.boolean() catch mute;
                    if (props_obj.property(spa.SPA_PROP_channelVolumes)) |v| {
                        if (v.floats()) |vals| {
                            if (vals.len > 0) {
                                levels[0] = vals[0];
                                levels[1] = if (vals.len > 1) vals[1] else vals[0];
                            }
                        } else |_| {}
                    } else if (props_obj.property(spa.SPA_PROP_volume)) |v| {
                        if (v.float()) |val| levels = .{ val, val } else |_| {}
                    }
                } else |_| {}
            }
            const save = if (obj.property(spa.SPA_PARAM_ROUTE_save)) |s| s.boolean() catch false else false;
            self.applyRouteState(route, &levels, mute, save);
            if (save) {
                if (self.session.state.setRoute(key, mute, &levels) catch false) self.session.saveState();
            }
            self.emitInfo(spa.SPA_DEVICE_CHANGE_MASK_PARAMS);
            self.session.scheduleRescan();
        }
    }

    fn enumParams(self: *Card, seq: i32, id: u32, start_index: u32, max: u32) void {
        var emitted: u32 = 0;
        switch (id) {
            spa.SPA_PARAM_EnumProfile => {
                var idx: u32 = start_index;
                while (idx < self.topo.profiles.items.len and emitted < max) : (idx += 1) {
                    var buf: [512]u8 align(8) = undefined;
                    if (self.buildProfilePod(&buf, &self.topo.profiles.items[idx], spa.SPA_PARAM_EnumProfile)) |pod| {
                        self.emitResult(seq, 0, spa.SPA_RESULT_TYPE_DEVICE_PARAMS, .{ .id = id, .index = idx, .next = idx + 1, .bytes = pod.bytes });
                        emitted += 1;
                    }
                }
            },
            spa.SPA_PARAM_Profile => {
                if (start_index == 0 and max > 0) {
                    if (self.profileByIndex(self.active_profile)) |profile| {
                        var buf: [512]u8 align(8) = undefined;
                        if (self.buildProfilePod(&buf, profile, spa.SPA_PARAM_Profile)) |pod| {
                            self.emitResult(seq, 0, spa.SPA_RESULT_TYPE_DEVICE_PARAMS, .{ .id = id, .index = 0, .next = 1, .bytes = pod.bytes });
                        }
                    }
                }
            },
            spa.SPA_PARAM_EnumRoute => {
                var idx: u32 = start_index;
                while (idx < self.topo.routes.items.len and emitted < max) : (idx += 1) {
                    var buf: [768]u8 align(8) = undefined;
                    if (self.buildRoutePod(&buf, &self.topo.routes.items[idx], spa.SPA_PARAM_EnumRoute)) |pod| {
                        self.emitResult(seq, 0, spa.SPA_RESULT_TYPE_DEVICE_PARAMS, .{ .id = id, .index = idx, .next = idx + 1, .bytes = pod.bytes });
                        emitted += 1;
                    }
                }
            },
            spa.SPA_PARAM_Route => {
                const profile = self.profileByIndex(self.active_profile) orelse return;
                var idx: u32 = start_index;
                while (idx < profile.n_devices and emitted < max) : (idx += 1) {
                    const dev_id = profile.devices[idx];
                    const route_idx = self.active_routes.get(dev_id) orelse continue;
                    const route = self.routeByIndex(route_idx) orelse continue;
                    var buf: [768]u8 align(8) = undefined;
                    if (self.buildRoutePod(&buf, route, spa.SPA_PARAM_Route)) |pod| {
                        self.emitResult(seq, 0, spa.SPA_RESULT_TYPE_DEVICE_PARAMS, .{ .id = id, .index = idx, .next = idx + 1, .bytes = pod.bytes });
                        emitted += 1;
                    }
                }
            },
            else => {},
        }
    }

    fn buildProfilePod(self: *const Card, buf: []align(8) u8, profile: *const alsa.ProfileSpec, param_id: u32) ?Pod.View {
        var b = Pod.Builder.init(buf, spa.SPA_TYPE_OBJECT_ParamProfile, param_id) catch return null;
        b.integer(spa.SPA_PARAM_PROFILE_index, profile.index) catch return null;
        b.string(spa.SPA_PARAM_PROFILE_name, profile.name.slice()) catch return null;
        b.string(spa.SPA_PARAM_PROFILE_description, profile.desc.slice()) catch return null;
        b.integer(spa.SPA_PARAM_PROFILE_priority, profile.priority) catch return null;
        b.identifier(spa.SPA_PARAM_PROFILE_available, @intFromEnum(self.topo.profileAvailability(profile))) catch return null;
        return b.view();
    }

    fn buildRoutePod(self: *const Card, buf: []align(8) u8, route: *const alsa.RouteSpec, param_id: u32) ?Pod.View {
        var b = Pod.Builder.init(buf, spa.SPA_TYPE_OBJECT_ParamRoute, param_id) catch return null;
        b.integer(spa.SPA_PARAM_ROUTE_index, route.index) catch return null;
        b.identifier(spa.SPA_PARAM_ROUTE_direction, if (route.playback) spa.SPA_DIRECTION_OUTPUT else spa.SPA_DIRECTION_INPUT) catch return null;
        b.integer(spa.SPA_PARAM_ROUTE_device, route.device_id) catch return null;
        b.string(spa.SPA_PARAM_ROUTE_name, route.name.slice()) catch return null;
        b.string(spa.SPA_PARAM_ROUTE_description, route.desc.slice()) catch return null;
        b.integer(spa.SPA_PARAM_ROUTE_priority, route.priority) catch return null;
        b.identifier(spa.SPA_PARAM_ROUTE_available, @intFromEnum(route.available)) catch return null;
        var props_buf: [256]u8 align(8) = undefined;
        var props = Pod.Builder.init(&props_buf, spa.SPA_TYPE_OBJECT_Props, spa.SPA_PARAM_Props) catch return null;
        props.boolean(spa.SPA_PROP_mute, route.mute) catch return null;
        props.floats(spa.SPA_PROP_channelVolumes, &route.volumes) catch return null;
        b.object(spa.SPA_PARAM_ROUTE_props, props.view()) catch return null;
        b.integer(spa.SPA_PARAM_ROUTE_profile, self.active_profile) catch return null;
        b.boolean(spa.SPA_PARAM_ROUTE_save, route.save) catch return null;
        return b.view();
    }

    fn emitInfo(self: *Card, change_mask: u64) void {
        const connection = self.session.connection;
        const message = connection.begin();
        message.beginStruct();
        message.long(@bitCast(change_mask));
        message.long(0);
        message.int(@intCast(self.props.items.items.len));
        for (self.props.items.items) |item| {
            message.string(item.key);
            message.string(item.value);
        }
        const params = [_]struct { id: u32, flags: u32 }{
            .{ .id = spa.SPA_PARAM_EnumProfile, .flags = spa.SPA_PARAM_INFO_READ },
            .{ .id = spa.SPA_PARAM_Profile, .flags = spa.SPA_PARAM_INFO_READWRITE },
            .{ .id = spa.SPA_PARAM_EnumRoute, .flags = spa.SPA_PARAM_INFO_READ },
            .{ .id = spa.SPA_PARAM_Route, .flags = spa.SPA_PARAM_INFO_READWRITE },
        };
        message.int(@intCast(params.len));
        for (params) |param| {
            message.id(param.id);
            message.uint(param.flags);
        }
        message.endStruct();
        _ = connection.end(self.proxy, 0) catch self.session.fail();
    }

    const ParamResult = struct { id: u32, index: u32, next: u32, bytes: []const u8 };
    fn emitResult(self: *Card, seq: i32, res: i32, kind: u32, param: ?ParamResult) void {
        const connection = self.session.connection;
        const message = connection.begin();
        message.int(seq);
        message.int(res);
        message.id(kind);
        if (param) |p| {
            message.id(p.id);
            message.uint(p.index);
            message.uint(p.next);
            message.pod(p.bytes);
        }
        _ = connection.end(self.proxy, 1) catch self.session.fail();
    }
};

test "udev records and the ALSA card list yield WirePlumber's device names" {
    const a = std.testing.allocator;
    var props = Props.init(a);
    defer props.deinit();
    const record =
        \\I:6750260
        \\E:ID_PATH=pci-0000:00:1f.3
        \\E:SOUND_INITIALIZED=1
        \\E:ID_MODEL_FROM_DATABASE=700 Series Chipset Family HD Audio
        \\E:ID_VENDOR_FROM_DATABASE=Intel Corporation
        \\E:ID_BUS=pci
        \\E:SOUND_FORM_FACTOR=internal
    ;
    const cards = " 0 [NVidia         ]: HDA-Intel - HDA NVidia\n                      HDA NVidia at 0x43080000 irq 17\n 1 [PCH            ]: HDA-Intel - HDA Intel PCH\n";
    try std.testing.expectEqualStrings("HDA Intel PCH", cardName(cards, 1).?);
    try std.testing.expectEqualStrings("HDA NVidia", cardName(cards, 0).?);
    try std.testing.expect(cardName(cards, 2) == null);
    try std.testing.expect(try deviceProperties(&props, 1, record, cardName(cards, 1)));
    try std.testing.expectEqualStrings("alsa_card.pci-0000_00_1f.3", props.get("device.name").?);
    try std.testing.expectEqualStrings("Built-in Audio", props.get("device.description").?);
    try std.testing.expectEqualStrings("HDA Intel PCH", props.get("device.nick").?);
    try std.testing.expectEqualStrings("audio-card-analog-pci", props.get("device.icon-name").?);
    try std.testing.expectEqualStrings("hw:1", props.get("api.alsa.path").?);
    var ignored = Props.init(a);
    defer ignored.deinit();
    try std.testing.expect(!try deviceProperties(&ignored, 2, "E:ACP_IGNORE=1\n", null));
}

test "ALSA PCMs become nodes named, described and ranked like WirePlumber's" {
    const a = std.testing.allocator;
    var device = Props.init(a);
    defer device.deinit();
    try device.set("device.name", "alsa_card.pci-0000_00_1f.3");
    try device.set("device.description", "Built-in Audio");
    try device.set("device.bus", "pci");
    try device.set("api.alsa.card.name", "HDA Intel PCH");
    var node = Props.init(a);
    defer node.deinit();
    try node.set("api.alsa.pcm.stream", "playback");
    try node.set("alsa.device", "0");
    try node.set("alsa.name", "ALC897 Analog");
    try node.set("device.profile.name", "analog-stereo");
    try node.set("device.profile.description", "Analog Stereo");
    try nodeProperties(&node, &device, "api.alsa.pcm.sink", 46);
    try std.testing.expectEqualStrings("alsa_output.pci-0000_00_1f.3.analog-stereo", node.get("node.name").?);
    try std.testing.expectEqualStrings("Built-in Audio Analog Stereo", node.get("node.description").?);
    try std.testing.expectEqualStrings("ALC897 Analog", node.get("node.nick").?);
    try std.testing.expectEqualStrings("1009", node.get("priority.session").?);
    try std.testing.expectEqualStrings("Audio/Sink", node.get("media.class").?);
    try std.testing.expectEqualStrings("46", node.get("device.id").?);
    try std.testing.expectEqualStrings("HDA Intel PCH", node.get("api.alsa.card.name").?);

    var hdmi_device = Props.init(a);
    defer hdmi_device.deinit();
    try hdmi_device.set("device.name", "alsa_card.pci-0000_01_00.1");
    try hdmi_device.set("device.description", "AD104 High Definition Audio Controller");
    var hdmi = Props.init(a);
    defer hdmi.deinit();
    try hdmi.set("api.alsa.pcm.stream", "playback");
    try hdmi.set("alsa.device", "3");
    try hdmi.set("device.profile.name", "hdmi-stereo");
    try hdmi.set("device.profile.description", "Digital Stereo (HDMI)");
    try hdmi.set("hdmi.product.name", "PHL 273V7");
    try nodeProperties(&hdmi, &hdmi_device, "api.alsa.pcm.sink", 45);
    try std.testing.expectEqualStrings("AD104 High Definition Audio Controller Digital Stereo (HDMI) [PHL 273V7]", hdmi.get("node.description").?);
    try std.testing.expectEqualStrings("alsa_output.pci-0000_01_00.1.hdmi-stereo", hdmi.get("node.name").?);
    try std.testing.expectEqualStrings("696", hdmi.get("priority.session").?);
}
