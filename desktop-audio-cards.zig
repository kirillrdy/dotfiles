//! Sound cards for the audio session. Each ALSA card found in sysfs is opened
//! with PipeWire's ALSA Card Profile (ACP) device, hosted in this process. ACP
//! picks the profile and port and follows jacks; the device is exported to the
//! PipeWire daemon, so clients see it and set its routes, and this module
//! creates a named node in the daemon for each PCM the active profile opens.
//! Names, descriptions and priorities follow WirePlumber's ALSA monitor, so
//! saved defaults and routes carry over.
const std = @import("std");
const c = @import("desktop-spa-support.zig");
const host = @import("desktop-spa-plugin.zig");
const spa = @import("desktop-spa.zig");
const wire = @import("desktop-pipewire.zig");
const Pod = @import("desktop-audio-pod.zig");
const Session = @import("desktop-audio-session.zig").Session;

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
    /// Copies a SPA dictionary; entries without a value are skipped.
    pub fn update(self: *Props, d: ?*const c.spa_dict) !void {
        const value = d orelse return;
        const entries = value.items orelse return;
        for (entries[0..value.n_items]) |item| if (item.value) |text| try self.set(std.mem.span(item.key), std.mem.span(text));
    }
    /// Copies a dictionary received from the daemon.
    pub fn updateWire(self: *Props, d: *wire.Dict) !void {
        while (try d.next()) |entry| if (entry.value) |value| try self.set(entry.key, value);
    }
    /// A SPA dictionary over these pairs, allocated from the arena.
    pub fn spaDict(self: *Props) !c.spa_dict {
        const entries = try self.arena.allocator().alloc(c.spa_dict_item, self.items.items.len);
        for (entries, self.items.items) |*entry, item| entry.* = .{ .key = item.key, .value = item.value };
        return host.dict(entries);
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
    try props.set("api.alsa.use-acp", "true");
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
    // ACP chooses the best profile and follows jacks itself.
    try props.set("api.acp.auto-profile", "true");
    try props.set("api.acp.auto-port", "true");
    return true;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const text = value orelse return null;
    return if (text.len == 0) null else text;
}
fn isHdmi(profile: []const u8) bool {
    return std.mem.startsWith(u8, profile, "hdmi-") or std.mem.indexOf(u8, profile, "HDMI") != null;
}

/// Completes the properties ACP reports for a PCM into those of a session
/// node: name, description, nick, class and priority.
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

fn podString(view: Pod.View) ?[]const u8 {
    if (view.kind() != spa.SPA_TYPE_String or view.bytes.len < 9) return null;
    return std.mem.sliceTo(view.bytes[8..], 0);
}
fn podId(view: Pod.View) ?u32 {
    if (view.kind() != spa.SPA_TYPE_Id or view.bytes.len < 12) return null;
    return Pod.word(view.bytes[8..]);
}

/// A PCM node created in the daemon for an ACP device object.
pub const CardNode = struct {
    spa_id: u32,
    proxy: u32,
    name: []u8,
};

pub const Card = struct {
    session: *Session,
    number: u32,
    props: Props,
    device: *host.Device,
    events: c.spa_device_events,
    /// The exported device's proxy, and its global once the daemon binds it.
    proxy: u32,
    global: ?u32 = null,
    nodes: std.ArrayList(CardNode) = .empty,
    /// Objects ACP reported before the device had a global id.
    pending: std.ArrayList(Pending) = .empty,
    /// Collects results of this module's own parameter queries.
    capture: ?*std.ArrayList([]align(8) u8) = null,
    /// The active route index per ACP device index.
    active: std.AutoHashMapUnmanaged(i32, i32) = .empty,
    route_check: u32 = 0,

    const Pending = struct { id: u32, factory: [:0]const u8, props: Props };

    pub fn create(session: *Session, factory: *const c.spa_handle_factory, number: u32, props: Props) !*Card {
        const a = session.allocator;
        const self = try a.create(Card);
        errdefer a.destroy(self);
        self.* = .{
            .session = session,
            .number = number,
            .props = props,
            .device = undefined,
            .events = .{ .version = c.SPA_VERSION_DEVICE_EVENTS, .info = &onInfo, .result = &onResult, .event = &onEvent, .object_info = &onObjectInfo },
            .proxy = 0,
        };
        var info = try self.props.spaDict();
        self.device = try host.Device.create(a, factory, &info, &session.support);
        errdefer self.device.destroy();
        // Export first: the device reports its state as soon as it is listened to.
        const connection = session.connection;
        self.proxy = connection.newId();
        const message = connection.begin();
        message.string("client-device");
        message.string("Spa:Pointer:Interface:Device");
        message.int(c.SPA_VERSION_DEVICE);
        self.props.write(message);
        message.uint(self.proxy);
        _ = try connection.end(spa.PW_ID_CORE, spa.PW_CORE_METHOD_CREATE_OBJECT);
        try self.device.listen(&self.events, self);
        return self;
    }

    pub fn destroy(self: *Card) void {
        const session = self.session;
        if (self.route_check != 0) session.loop.cancel(self.route_check);
        for (self.nodes.items) |node| {
            session.destroyProxy(node.proxy);
            session.allocator.free(node.name);
        }
        self.nodes.deinit(session.allocator);
        for (self.pending.items) |*pending| pending.props.deinit();
        self.pending.deinit(session.allocator);
        session.destroyProxy(self.proxy);
        self.device.destroy();
        self.active.deinit(session.allocator);
        self.props.deinit();
        session.allocator.destroy(self);
    }

    pub fn name(self: *const Card) []const u8 {
        return self.props.get("device.name") orelse "";
    }

    /// Whether the node on ACP device index `device` has something plugged in,
    /// or cannot tell, like built-in speakers and microphones.
    pub fn available(self: *Card, device: i32) bool {
        var params = self.routes();
        defer self.freeParams(&params);
        for (params.items) |bytes| {
            const view = Pod.View.init(bytes) catch continue;
            const route = view.object(spa.SPA_TYPE_OBJECT_ParamRoute) catch continue;
            if (((route.property(spa.SPA_PARAM_ROUTE_device) orelse continue).integer() catch continue) != device) continue;
            return podId(route.property(SPA_PARAM_ROUTE_available) orelse continue) != SPA_PARAM_AVAILABILITY_no;
        }
        return true;
    }

    /// The daemon registered the exported device.
    pub fn bound(self: *Card, global: u32) void {
        self.global = global;
        var pending = self.pending;
        self.pending = .empty;
        defer pending.deinit(self.session.allocator);
        for (pending.items) |*entry| {
            self.createNode(entry.id, entry.factory, &entry.props) catch |err| std.log.warn("{s}: cannot create node: {s}", .{ self.name(), @errorName(err) });
            entry.props.deinit();
        }
        self.scheduleRouteCheck();
    }

    /// A method call from the daemon on the exported device.
    pub fn request(self: *Card, opcode: u8, body: *wire.Reader) wire.Error!void {
        switch (opcode) {
            1 => _ = self.device.sync(try body.int()),
            2 => {
                const seq = try body.int();
                const id = try body.id();
                const index = try body.uint();
                const max = try body.uint();
                const filter = try body.raw();
                const aligned = try self.session.allocator.alignedAlloc(u8, .@"8", filter.len);
                defer self.session.allocator.free(aligned);
                @memcpy(aligned, filter);
                const filter_pod: ?*const c.spa_pod = if (Pod.word(aligned[4..]) == spa.SPA_TYPE_None) null else @ptrCast(aligned.ptr);
                _ = self.device.enumParams(seq, id, index, max, filter_pod);
            },
            3 => {
                const id = try body.id();
                const flags = try body.uint();
                const param = try body.raw();
                const aligned = try self.session.allocator.alignedAlloc(u8, .@"8", param.len);
                defer self.session.allocator.free(aligned);
                @memcpy(aligned, param);
                const param_pod: ?*const c.spa_pod = if (Pod.word(aligned[4..]) == spa.SPA_TYPE_None) null else @ptrCast(aligned.ptr);
                _ = self.device.setParam(id, flags, param_pod);
                if (id == spa.SPA_PARAM_Route) self.scheduleRouteCheck();
            },
            else => {},
        }
    }

    fn fromData(data: ?*anyopaque) *Card {
        return @ptrCast(@alignCast(data.?));
    }

    fn onInfo(data: ?*anyopaque, info: *const c.spa_device_info) callconv(.c) void {
        const self = fromData(data);
        const connection = self.session.connection;
        const message = connection.begin();
        message.beginStruct();
        message.long(@bitCast(info.change_mask & (c.SPA_DEVICE_CHANGE_MASK_FLAGS | c.SPA_DEVICE_CHANGE_MASK_PROPS | c.SPA_DEVICE_CHANGE_MASK_PARAMS)));
        message.long(@bitCast(info.flags));
        const items: []const c.spa_dict_item = if (info.props) |props| (if (props.items) |entries| entries[0..props.n_items] else &.{}) else &.{};
        message.int(@intCast(items.len));
        for (items) |item| {
            message.string(std.mem.span(item.key));
            const value: []const u8 = if (item.value) |text| std.mem.span(text) else "";
            message.string(if (std.mem.startsWith(u8, value, "pointer:")) "" else value);
        }
        const params: []const c.spa_param_info = if (info.params) |entries| entries[0..info.n_params] else &.{};
        message.int(@intCast(params.len));
        for (params) |param| {
            message.id(param.id);
            message.uint(param.flags);
        }
        message.endStruct();
        _ = connection.end(self.proxy, 0) catch self.session.fail();
        if (info.change_mask & c.SPA_DEVICE_CHANGE_MASK_PARAMS != 0) self.scheduleRouteCheck();
    }

    fn onResult(data: ?*anyopaque, seq: c_int, res: c_int, kind: u32, result: ?*const anyopaque) callconv(.c) void {
        const self = fromData(data);
        if (self.capture) |list| {
            if (kind != c.SPA_RESULT_TYPE_DEVICE_PARAMS) return;
            const params: *const c.spa_result_device_params = @ptrCast(@alignCast(result.?));
            const bytes = host.podBytes(params.param orelse return);
            const copy = self.session.allocator.alignedAlloc(u8, .@"8", bytes.len) catch return;
            @memcpy(copy, bytes);
            list.append(self.session.allocator, copy) catch self.session.allocator.free(copy);
            return;
        }
        const connection = self.session.connection;
        const message = connection.begin();
        message.int(seq);
        message.int(res);
        message.id(kind);
        if (kind == c.SPA_RESULT_TYPE_DEVICE_PARAMS) {
            const params: *const c.spa_result_device_params = @ptrCast(@alignCast(result.?));
            message.id(params.id);
            message.uint(params.index);
            message.uint(params.next);
            if (params.param) |param| message.pod(host.podBytes(param)) else message.none();
        }
        _ = connection.end(self.proxy, 1) catch self.session.fail();
    }

    /// ACP sends the software part of route volumes to the node as ObjectConfig.
    fn onEvent(data: ?*anyopaque, event: *const c.spa_pod) callconv(.c) void {
        const self = fromData(data);
        const view = Pod.View.init(host.podBytes(event)) catch return;
        const object = view.object(c.SPA_TYPE_EVENT_Device) catch return;
        if (object.id() != c.SPA_DEVICE_EVENT_ObjectConfig) return;
        const target = (object.property(c.SPA_EVENT_DEVICE_Object) orelse return).integer() catch return;
        const props = object.property(c.SPA_EVENT_DEVICE_Props) orelse return;
        for (self.nodes.items) |node| if (node.spa_id == target) {
            self.session.setParam(node.proxy, spa.SPA_PARAM_Props, props);
            return;
        };
    }

    fn onObjectInfo(data: ?*anyopaque, id: u32, info: ?*const c.spa_device_object_info) callconv(.c) void {
        const self = fromData(data);
        const object = info orelse {
            self.removeNode(id);
            return;
        };
        if (!std.mem.eql(u8, std.mem.span(object.type), "Spa:Pointer:Interface:Node")) return;
        for (self.nodes.items) |node| if (node.spa_id == id) return;
        const factory = std.mem.span(object.factory_name orelse return);
        var props = Props.init(self.session.allocator);
        props.update(object.props) catch {
            props.deinit();
            return;
        };
        if (self.global == null) {
            for (self.pending.items) |*entry| if (entry.id == id) {
                entry.props.deinit();
                entry.props = props;
                return;
            };
            const copy = props.arena.allocator().dupeSentinel(u8, factory, 0) catch {
                props.deinit();
                return;
            };
            self.pending.append(self.session.allocator, .{ .id = id, .factory = copy, .props = props }) catch props.deinit();
            return;
        }
        defer props.deinit();
        self.createNode(id, factory, &props) catch |err| std.log.warn("{s}: cannot create node: {s}", .{ self.name(), @errorName(err) });
    }

    fn createNode(self: *Card, id: u32, factory: []const u8, props: *Props) !void {
        try nodeProperties(props, &self.props, factory, self.global.?);
        try self.session.uniqueNodeName(props);
        const node_name = try self.session.allocator.dupe(u8, props.get("node.name").?);
        errdefer self.session.allocator.free(node_name);
        try self.nodes.ensureUnusedCapacity(self.session.allocator, 1);
        const proxy = try self.session.createObject("adapter", spa.PW_TYPE_INTERFACE_Node, 3, props);
        self.nodes.appendAssumeCapacity(.{ .spa_id = id, .proxy = proxy, .name = node_name });
        std.log.info("{s}: node {s}", .{ self.name(), props.get("node.name").? });
    }

    fn removeNode(self: *Card, id: u32) void {
        for (self.pending.items, 0..) |*entry, index| if (entry.id == id) {
            entry.props.deinit();
            _ = self.pending.orderedRemove(index);
            return;
        };
        for (self.nodes.items, 0..) |node, index| if (node.spa_id == id) {
            self.session.destroyProxy(node.proxy);
            self.session.allocator.free(node.name);
            _ = self.nodes.orderedRemove(index);
            return;
        };
    }

    /// The device's current Route parameters; release with `freeParams`.
    fn routes(self: *Card) std.ArrayList([]align(8) u8) {
        var params: std.ArrayList([]align(8) u8) = .empty;
        self.capture = &params;
        _ = self.device.enumParams(0, spa.SPA_PARAM_Route, 0, std.math.maxInt(u32), null);
        self.capture = null;
        return params;
    }
    fn freeParams(self: *Card, params: *std.ArrayList([]align(8) u8)) void {
        for (params.items) |param| self.session.allocator.free(param);
        params.deinit(self.session.allocator);
    }

    fn scheduleRouteCheck(self: *Card) void {
        if (self.route_check == 0) self.route_check = self.session.loop.timeout(0, &checkRoutes, self);
    }

    /// Restores the levels of newly active routes and saves levels the user set.
    fn checkRoutes(data: ?*anyopaque) void {
        const self = fromData(data);
        self.route_check = 0;
        if (self.global == null) return;
        const a = self.session.allocator;
        var params = self.routes();
        defer self.freeParams(&params);
        var changed = false;
        for (params.items) |bytes| {
            const view = Pod.View.init(bytes) catch continue;
            const route = view.object(spa.SPA_TYPE_OBJECT_ParamRoute) catch continue;
            const index = (route.property(spa.SPA_PARAM_ROUTE_index) orelse continue).integer() catch continue;
            const device = (route.property(spa.SPA_PARAM_ROUTE_device) orelse continue).integer() catch continue;
            const direction = podId(route.property(SPA_PARAM_ROUTE_direction) orelse continue) orelse continue;
            const route_name = podString(route.property(SPA_PARAM_ROUTE_name) orelse continue) orelse continue;
            const props = (route.property(spa.SPA_PARAM_ROUTE_props) orelse continue).object(spa.SPA_TYPE_OBJECT_Props) catch continue;
            const volumes = (props.property(spa.SPA_PROP_channelVolumes) orelse continue).floats() catch continue;
            const mute = if (props.property(spa.SPA_PROP_mute)) |value| value.boolean() catch false else false;
            const save = if (route.property(spa.SPA_PARAM_ROUTE_save)) |value| value.boolean() catch false else false;
            var key_buffer: [512]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buffer, "{s}:{s}:{s}", .{ self.name(), if (direction == spa.SPA_DIRECTION_OUTPUT) "output" else "input", route_name }) catch continue;
            const previous = self.active.get(device);
            if (previous == null or previous.? != index) {
                self.active.put(a, device, index) catch continue;
                const saved = self.session.state.route(key);
                var levels: [64]f32 = undefined;
                const count = @min(volumes.len, levels.len);
                const level: f32 = if (direction == spa.SPA_DIRECTION_OUTPUT) default_output_volume else default_input_volume;
                for (levels[0..count], 0..) |*slot, channel| {
                    slot.* = if (saved) |entry| (if (channel < entry.volumes.len) entry.volumes[channel] else if (entry.volumes.len > 0) entry.volumes[0] else level) else level;
                }
                const restore_mute = if (saved) |entry| entry.mute else false;
                self.applyRoute(index, device, levels[0..count], restore_mute);
                if (saved == null) changed = (self.session.state.setRoute(key, restore_mute, levels[0..count]) catch false) or changed;
            } else if (save) {
                var levels: [64]f32 = undefined;
                const count = @min(volumes.len, levels.len);
                for (levels[0..count], volumes[0..count]) |*slot, volume| slot.* = volume;
                changed = (self.session.state.setRoute(key, mute, levels[0..count]) catch false) or changed;
            }
        }
        if (changed) self.session.saveState();
        // A jack may have been plugged or unplugged: pick the defaults again.
        self.session.scheduleRescan();
    }

    fn applyRoute(self: *Card, index: i32, device: i32, volumes: []const f32, mute: bool) void {
        var props_buffer: [512]u8 align(8) = undefined;
        var props = Pod.Builder.init(&props_buffer, spa.SPA_TYPE_OBJECT_Props, spa.SPA_PARAM_Props) catch return;
        props.boolean(spa.SPA_PROP_mute, mute) catch return;
        props.floats(spa.SPA_PROP_channelVolumes, volumes) catch return;
        var route_buffer: [768]u8 align(8) = undefined;
        var route = Pod.Builder.init(&route_buffer, spa.SPA_TYPE_OBJECT_ParamRoute, spa.SPA_PARAM_Route) catch return;
        route.integer(spa.SPA_PARAM_ROUTE_index, index) catch return;
        route.integer(spa.SPA_PARAM_ROUTE_device, device) catch return;
        route.object(spa.SPA_PARAM_ROUTE_props, props.view()) catch return;
        route.boolean(spa.SPA_PARAM_ROUTE_save, false) catch return;
        _ = self.device.setParam(spa.SPA_PARAM_Route, 0, @ptrCast(route.bytes.ptr));
    }
};

const SPA_PARAM_ROUTE_direction = 2;
const SPA_PARAM_ROUTE_name = 4;
const SPA_PARAM_ROUTE_available = 7;
const SPA_PARAM_AVAILABILITY_no = 1;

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

test "ACP PCMs become nodes named, described and ranked like WirePlumber's" {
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
