//! The audio session manager: what WirePlumber did for this desktop. It
//! connects to the user's PipeWire daemon and
//!  - opens every sound card (desktop-audio-cards.zig),
//!  - owns the "default" metadata and picks the default sink and source from
//!    the user's remembered choices, else by priority,
//!  - links each autoconnecting stream to its target or the default device,
//!    first converting the stream to the device's channel layout,
//!  - grants sandboxed clients access, and suspends ALSA devices left idle.
//! Run as `desktop-zig audio-session`, a systemd user service bound to
//! pipewire.service; it exits when the daemon goes away.
const std = @import("std");
const env = @import("desktop-env");
const fdio = @import("desktop-fd");
const linux = std.os.linux;
const spa = @import("desktop-spa.zig");
const wire = @import("desktop-pipewire.zig");
const Pod = @import("desktop-audio-pod.zig");
const cards = @import("desktop-audio-cards.zig");
const State = @import("desktop-audio-state.zig").State;
const Kind = @import("desktop-audio-state.zig").Kind;
const Props = cards.Props;
const Card = cards.Card;

/// Single-threaded poll(2) and timer loop for the audio session.
pub const Loop = struct {
    pub const IN = fdio.IN;
    pub const OUT = fdio.OUT;
    pub const ERR = fdio.ERR;
    pub const HUP = fdio.HUP;

    pub const Callback = *const fn (data: ?*anyopaque, events: u32) void;
    pub const TimerCallback = *const fn (data: ?*anyopaque) void;

    allocator: std.mem.Allocator,
    io: std.Io,
    watches: std.ArrayList(*Watch) = .empty,
    timers: std.ArrayList(Timer) = .empty,
    next_timer: u32 = 1,
    dispatching: bool = false,
    // Reused by each `iterate`, so a steady loop doesn't allocate.
    poll_fds: std.ArrayList(linux.pollfd) = .empty,
    poll_entries: std.ArrayList(*Watch) = .empty,

    const Watch = struct { fd: c_int, events: u32, func: Callback, data: ?*anyopaque, removed: bool = false };
    const Timer = struct { id: u32, deadline: i96, func: TimerCallback, data: ?*anyopaque };

    pub fn create(a: std.mem.Allocator, io: std.Io) !*Loop {
        const self = try a.create(Loop);
        self.* = .{ .allocator = a, .io = io };
        return self;
    }
    pub fn destroy(self: *Loop) void {
        for (self.watches.items) |entry| self.allocator.destroy(entry);
        self.watches.deinit(self.allocator);
        self.timers.deinit(self.allocator);
        self.poll_fds.deinit(self.allocator);
        self.poll_entries.deinit(self.allocator);
        self.allocator.destroy(self);
    }
    pub fn watch(self: *Loop, fd: c_int, events: u32, func: Callback, data: ?*anyopaque) !void {
        const entry = try self.allocator.create(Watch);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .fd = fd, .events = events, .func = func, .data = data };
        try self.watches.append(self.allocator, entry);
    }
    pub fn unwatch(self: *Loop, fd: c_int) void {
        for (self.watches.items) |entry| if (entry.fd == fd) {
            entry.removed = true;
        };
        self.collect();
    }
    fn now(self: *Loop) i96 {
        return std.Io.Clock.awake.now(self.io).nanoseconds;
    }
    pub fn timeout(self: *Loop, ms: u32, func: TimerCallback, data: ?*anyopaque) u32 {
        const id = self.next_timer;
        self.next_timer +%= 1;
        if (self.next_timer == 0) self.next_timer = 1;
        self.timers.append(self.allocator, .{ .id = id, .deadline = self.now() + @as(i96, ms) * std.time.ns_per_ms, .func = func, .data = data }) catch return 0;
        return id;
    }
    pub fn cancel(self: *Loop, id: u32) void {
        for (self.timers.items, 0..) |timer, index| if (timer.id == id) {
            _ = self.timers.orderedRemove(index);
            return;
        };
    }
    pub fn iterate(self: *Loop) !void {
        const fds = &self.poll_fds;
        const entries = &self.poll_entries;
        fds.clearRetainingCapacity();
        entries.clearRetainingCapacity();
        for (self.watches.items) |entry| {
            if (entry.removed) continue;
            try fds.append(self.allocator, .{ .fd = entry.fd, .events = @intCast(entry.events & (IN | OUT)), .revents = 0 });
            try entries.append(self.allocator, entry);
        }
        var wait: c_int = -1;
        if (self.timers.items.len > 0) {
            var earliest = self.timers.items[0].deadline;
            for (self.timers.items) |timer| earliest = @min(earliest, timer.deadline);
            const remaining = earliest - self.now();
            wait = if (remaining <= 0) 0 else @intCast(@min(@divFloor(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms), std.math.maxInt(c_int)));
        }
        var none: [1]linux.pollfd = undefined;
        switch (linux.errno(linux.poll(if (fds.items.len == 0) &none else fds.items.ptr, fds.items.len, wait))) {
            .SUCCESS => {},
            .INTR => return,
            else => return error.PollFailed,
        }
        self.dispatching = true;
        defer {
            self.dispatching = false;
            self.collect();
        }
        for (fds.items, entries.items) |pfd, entry| {
            if (entry.removed or pfd.revents == 0) continue;
            entry.func(entry.data, @intCast(@as(u16, @bitCast(pfd.revents))));
        }
        const current_time = self.now();
        while (true) {
            var due: ?usize = null;
            for (self.timers.items, 0..) |timer, index| {
                if (timer.deadline <= current_time and (due == null or timer.deadline < self.timers.items[due.?].deadline)) due = index;
            }
            const index = due orelse break;
            const timer = self.timers.orderedRemove(index);
            timer.func(timer.data);
        }
    }
    fn collect(self: *Loop) void {
        if (self.dispatching) return;
        var index: usize = 0;
        while (index < self.watches.items.len) {
            if (self.watches.items[index].removed) {
                self.allocator.destroy(self.watches.orderedRemove(index));
            } else index += 1;
        }
    }
};

const PW_TYPE_INTERFACE_Port = "PipeWire:Interface:Port";
const PW_TYPE_INTERFACE_Link = "PipeWire:Interface:Link";
const PW_TYPE_INTERFACE_Client = "PipeWire:Interface:Client";
const PW_CORE_METHOD_DESTROY = 7;
const PW_CLIENT_METHOD_UPDATE_PERMISSIONS = 4;
const PW_NODE_METHOD_SEND_COMMAND = 4;
const PW_PERM_R = 0o400;
const PW_PERM_X = 0o100;
const PW_NODE_STATE_IDLE = 2;
const SPA_TYPE_OBJECT_ParamPortConfig = 0x40008;
const SPA_PARAM_PORT_CONFIG_direction = 1;
const SPA_PARAM_PORT_CONFIG_mode = 2;
const SPA_PARAM_PORT_CONFIG_monitor = 3;
const SPA_PARAM_PORT_CONFIG_control = 4;
const SPA_PARAM_PORT_CONFIG_format = 5;
const SPA_PARAM_PORT_CONFIG_MODE_dsp = 3;
const SPA_DIRECTION_INPUT = 0;

/// ALSA devices are closed after this long without use.
const suspend_ms = 5000;
/// Coalesces bursts of registry changes into one policy pass.
const rescan_ms = 10;
/// Cards udev has not finished setting up are looked at again after this.
const card_retry_ms = 1000;

/// SPA's audio channel names, by enum value (spa/param/audio/raw.h).
const channel_names = [_][]const u8{
    "UNK", "NA",  "MONO", "FL",  "FR",  "FC",  "LFE", "SL",   "SR",  "FLC", "FRC", "RC",   "RL",   "RR",  "TC",  "TFL",  "TFC",  "TFR",
    "TRL", "TRC", "TRR",  "RLC", "RRC", "FLW", "FRW", "LFE2", "FLH", "FCH", "FRH", "TFLC", "TFRC", "TSL", "TSR", "LLFE", "RLFE", "BC",
    "BLC", "BRC",
};
const SPA_AUDIO_CHANNEL_START_Aux = 0x1000;

fn channelId(name: []const u8) u32 {
    for (channel_names, 0..) |known, index| if (std.mem.eql(u8, known, name)) return @intCast(index);
    if (std.mem.startsWith(u8, name, "AUX")) {
        if (std.fmt.parseInt(u32, name[3..], 10)) |number| return SPA_AUDIO_CHANNEL_START_Aux + number else |_| {}
    }
    return 0;
}

/// The channel names of an `audio.position` value such as "[ FL, FR ]".
fn positions(text: []const u8, out: [][]const u8) usize {
    var count: usize = 0;
    var tokens = std.mem.tokenizeAny(u8, text, "[], \"");
    while (tokens.next()) |token| {
        if (count == out.len) break;
        out[count] = token;
        count += 1;
    }
    return count;
}

/// How well an output port's channel fits an input port's, as WirePlumber scores it.
fn score(out: []const u8, in: []const u8, in_visited: bool) u32 {
    var value: u32 = 0;
    const pair = struct {
        fn is(a: []const u8, b: []const u8, x: []const u8, y: []const u8) bool {
            return std.mem.eql(u8, a, x) and std.mem.eql(u8, b, y);
        }
    }.is;
    const unknown_in = in.len == 0 or std.mem.eql(u8, in, "UNK");
    const unknown_out = out.len == 0 or std.mem.eql(u8, out, "UNK");
    if (out.len > 0 and std.mem.eql(u8, out, in)) {
        value += 100;
    } else if (pair(out, in, "SL", "RL") or pair(out, in, "RL", "SL") or pair(out, in, "SR", "RR") or pair(out, in, "RR", "SR")) {
        value += 60;
    } else if (pair(out, in, "FC", "MONO") or pair(out, in, "MONO", "FC")) {
        value += 50;
    } else if (unknown_in or unknown_out or std.mem.eql(u8, in, "MONO") or std.mem.eql(u8, out, "MONO")) {
        value += 10;
    } else if (std.mem.startsWith(u8, in, "AUX") != std.mem.startsWith(u8, out, "AUX")) {
        value += 7;
    }
    if (value > 0 and !in_visited) value += 5;
    return if (value <= 10) 0 else value;
}

const Global = struct {
    id: u32,
    kind: enum { node, port, link, client },
    props: Props,
    /// Our proxy for a bound node or client.
    proxy: u32 = 0,
    state: i32 = 0,
    suspend_timer: u32 = 0,
    /// The node and channel layout a stream's ports were last configured for.
    configured_for: u32 = 0,
    configured_layout: u64 = 0,

    fn node(self: *const Global) u32 {
        return std.fmt.parseInt(u32, self.props.get("node.id") orelse "", 10) catch 0;
    }
    fn number(self: *const Global, key: []const u8) u32 {
        return std.fmt.parseInt(u32, self.props.get(key) orelse "", 10) catch 0;
    }
    fn output(self: *const Global) bool {
        return std.mem.eql(u8, self.props.get("port.direction") orelse "", "out");
    }
    fn class(self: *const Global) []const u8 {
        return self.props.get("media.class") orelse "";
    }
};

const MetaEntry = struct { subject: u32, key: []u8, kind: ?[]u8, value: []u8 };
const OwnLink = struct { proxy: u32, stream: u32, out_port: u32, in_port: u32 };

const Proxy = union(enum) { card: *Card, node: u32, client: u32, metadata, link, created };

pub const Session = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *Loop,
    connection: *wire.Connection,
    state: State,
    state_path: ?[]u8 = null,
    registry: u32 = 0,
    metadata: u32 = 0,
    cards: std.ArrayList(*Card) = .empty,
    proxies: std.AutoHashMapUnmanaged(u32, Proxy) = .empty,
    globals: std.AutoArrayHashMapUnmanaged(u32, *Global) = .empty,
    own_links: std.ArrayList(OwnLink) = .empty,
    /// Per-stream targets set through the metadata (pactl move-sink-input).
    targets: std.AutoHashMapUnmanaged(u32, []u8) = .empty,
    /// The properties of the "default" metadata.
    meta: std.ArrayList(MetaEntry) = .empty,
    /// The defaults last published, per kind.
    published: [2]?[]u8 = .{ null, null },
    rescan_timer: u32 = 0,
    card_timer: u32 = 0,
    inotify: c_int = -1,
    failed: bool = false,

    pub fn fail(self: *Session) void {
        self.failed = true;
    }

    // Requests on the daemon connection.

    pub fn createObject(self: *Session, factory: []const u8, interface: []const u8, version: u32, props: *const Props) !u32 {
        const proxy = self.connection.newId();
        const message = self.connection.begin();
        message.string(factory);
        message.string(interface);
        message.uint(version);
        props.write(message);
        message.uint(proxy);
        _ = try self.connection.end(spa.PW_ID_CORE, spa.PW_CORE_METHOD_CREATE_OBJECT);
        try self.proxies.put(self.allocator, proxy, .created);
        return proxy;
    }
    /// Destroys a proxy and, for objects this client created, the object.
    pub fn destroyProxy(self: *Session, proxy: u32) void {
        if (proxy == 0) return;
        const message = self.connection.begin();
        message.uint(proxy);
        _ = self.connection.end(spa.PW_ID_CORE, PW_CORE_METHOD_DESTROY) catch self.fail();
        // Ignore its events until remove_id frees the id.
        self.proxies.put(self.allocator, proxy, .created) catch {};
    }
    pub fn setParam(self: *Session, proxy: u32, id: u32, param: Pod.View) void {
        const message = self.connection.begin();
        message.id(id);
        message.int(0);
        message.pod(param.bytes);
        _ = self.connection.end(proxy, spa.PW_NODE_METHOD_SET_PARAM) catch self.fail();
    }
    fn command(self: *Session, proxy: u32, id: u32) void {
        var bytes: [16]u8 align(8) = undefined;
        Pod.put(bytes[0..], 8);
        Pod.put(bytes[4..], spa.SPA_TYPE_Object);
        Pod.put(bytes[8..], spa.SPA_TYPE_COMMAND_Node);
        Pod.put(bytes[12..], id);
        const message = self.connection.begin();
        message.pod(&bytes);
        _ = self.connection.end(proxy, PW_NODE_METHOD_SEND_COMMAND) catch self.fail();
    }
    fn setMetadata(self: *Session, key: []const u8, json: ?[]const u8) void {
        self.metaSet(0, key, if (json != null) "Spa:String:JSON" else null, json);
    }

    // The "default" metadata is implemented here: the daemon forwards other
    // clients' calls to this client and broadcasts the property events it sends.

    fn emitProperty(self: *Session, subject: u32, key: ?[]const u8, kind: ?[]const u8, value: ?[]const u8) void {
        if (self.metadata == 0) return;
        const message = self.connection.begin();
        message.uint(subject);
        message.string(key);
        message.string(kind);
        message.string(value);
        _ = self.connection.end(self.metadata, spa.PW_METADATA_EVENT_PROPERTY) catch self.fail();
    }
    fn metaRemove(self: *Session, index: usize) void {
        const entry = self.meta.orderedRemove(index);
        self.allocator.free(entry.key);
        if (entry.kind) |kind| self.allocator.free(kind);
        self.allocator.free(entry.value);
    }
    /// Stores a property and announces it. A null key removes the subject's properties.
    fn metaSet(self: *Session, subject: u32, key: ?[]const u8, kind: ?[]const u8, value: ?[]const u8) void {
        var index: usize = 0;
        while (index < self.meta.items.len) {
            const entry = self.meta.items[index];
            if (entry.subject == subject and (key == null or std.mem.eql(u8, entry.key, key.?))) self.metaRemove(index) else index += 1;
        }
        if (key != null and value != null) store: {
            const owned_key = self.allocator.dupe(u8, key.?) catch break :store;
            const owned_kind = if (kind) |text| self.allocator.dupe(u8, text) catch null else null;
            const owned_value = self.allocator.dupe(u8, value.?) catch break :store;
            self.meta.append(self.allocator, .{ .subject = subject, .key = owned_key, .kind = owned_kind, .value = owned_value }) catch break :store;
        }
        self.emitProperty(subject, key, if (value != null) kind else null, value);
    }
    fn metadataMethod(self: *Session, opcode: u8, body: *wire.Reader) !void {
        switch (opcode) {
            // A client bound the metadata: it receives every property.
            0 => for (self.meta.items) |entry| self.emitProperty(entry.subject, entry.key, entry.kind, entry.value),
            1 => {
                const subject = try body.uint();
                const key = try body.string();
                const kind = try body.string();
                const value = try body.string();
                if (key) |name| try self.metadataProperty(subject, name, value);
                self.metaSet(subject, key, kind, value);
            },
            2 => while (self.meta.items.len > 0) {
                const entry = self.meta.items[0];
                self.emitProperty(entry.subject, entry.key, null, null);
                self.metaRemove(0);
            },
            else => {},
        }
    }

    /// Makes `node.name` unique among the nodes this session created.
    pub fn uniqueNodeName(self: *Session, props: *Props) !void {
        const base = try self.allocator.dupe(u8, props.get("node.name") orelse return);
        defer self.allocator.free(base);
        var counter: u32 = 2;
        while (self.cardNodeNamed(props.get("node.name").?)) : (counter += 1) {
            if (counter > 99) return error.DuplicateName;
            try props.print("node.name", "{s}.{d}", .{ base, counter });
        }
    }
    fn cardNodeNamed(self: *Session, name: []const u8) bool {
        for (self.cards.items) |card| for (card.nodes.items) |node| if (std.mem.eql(u8, node.name, name)) return true;
        return false;
    }

    // State.

    fn stateDirectory(a: std.mem.Allocator) ![]u8 {
        if (env.get("XDG_STATE_HOME")) |value| if (value[0] == '/') return a.dupe(u8, value);
        const home = env.get("HOME") orelse return error.NoHome;
        return std.fmt.allocPrint(a, "{s}/.local/state", .{home});
    }
    fn loadState(self: *Session) void {
        const paths = @import("desktop-paths.zig");
        const base = stateDirectory(self.allocator) catch return;
        defer self.allocator.free(base);
        self.state_path = std.fmt.allocPrint(self.allocator, "{s}/desktop-audio/state", .{base}) catch return;
        if (paths.readFile(self.allocator, self.io, self.state_path.?, 1 << 20)) |text| {
            defer self.allocator.free(text);
            self.state.parse(text) catch {};
            return;
        } else |_| {}
        const wireplumber = std.fmt.allocPrint(self.allocator, "{s}/wireplumber", .{base}) catch return;
        defer self.allocator.free(wireplumber);
        const read = struct {
            fn file(a: std.mem.Allocator, io: std.Io, directory: []const u8, name: []const u8) []u8 {
                var buffer: [4096]u8 = undefined;
                const path = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ directory, name }) catch return &.{};
                return paths.readFile(a, io, path, 1 << 20) catch &.{};
            }
        }.file;
        const nodes = read(self.allocator, self.io, wireplumber, "default-nodes");
        defer self.allocator.free(nodes);
        const routes = read(self.allocator, self.io, wireplumber, "default-routes");
        defer self.allocator.free(routes);
        if (nodes.len == 0 and routes.len == 0) return;
        self.state.importWirePlumber(nodes, routes) catch {};
        std.log.info("imported WirePlumber's saved defaults and routes", .{});
        self.saveState();
    }
    pub fn saveState(self: *Session) void {
        const path = self.state_path orelse return;
        var text: std.Io.Writer.Allocating = .init(self.allocator);
        defer text.deinit();
        self.state.serialize(&text.writer) catch return;
        const directory = std.fs.path.dirname(path) orelse return;
        @import("desktop-paths.zig").makeDirectories(self.io, directory, 0o700) catch {};
        var staging_buffer: [4096]u8 = undefined;
        const staging = std.fmt.bufPrint(&staging_buffer, "{s}.tmp", .{path}) catch return;
        const cwd = std.Io.Dir.cwd();
        var file = cwd.createFile(self.io, staging, .{ .truncate = true, .permissions = .fromMode(0o600) }) catch return;
        defer file.close(self.io);
        file.writeStreamingAll(self.io, text.written()) catch return;
        std.Io.Dir.rename(cwd, staging, cwd, path, self.io) catch {};
    }

    // Cards.

    fn scanCards(data: ?*anyopaque) void {
        const self: *Session = @ptrCast(@alignCast(data.?));
        self.card_timer = 0;
        const paths = @import("desktop-paths.zig");
        const entries = paths.list(self.allocator, self.io, "/sys/class/sound") catch &.{};
        defer {
            for (entries) |entry| self.allocator.free(entry.name);
            self.allocator.free(entries);
        }
        var present: std.ArrayList(u32) = .empty;
        defer present.deinit(self.allocator);
        var retry = false;
        const list = paths.readFile(self.allocator, self.io, "/proc/asound/cards", 1 << 16) catch &.{};
        defer self.allocator.free(list);
        for (entries) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "card")) continue;
            const number = std.fmt.parseInt(u32, entry.name[4..], 10) catch continue;
            present.append(self.allocator, number) catch {};
            var managed = false;
            for (self.cards.items) |card| managed = managed or card.number == number;
            if (managed) continue;
            var path: [128]u8 = undefined;
            const record_path = std.fmt.bufPrint(&path, "/run/udev/data/+sound:card{d}", .{number}) catch continue;
            const record = paths.readFile(self.allocator, self.io, record_path, 1 << 16) catch {
                retry = true;
                continue;
            };
            defer self.allocator.free(record);
            // udev grants the session access once the card is initialized.
            if (cards.udevProperty(record, "SOUND_INITIALIZED") == null) {
                retry = true;
                continue;
            }
            var props = Props.init(self.allocator);
            const wanted = cards.deviceProperties(&props, number, record, cards.cardName(list, number)) catch false;
            if (!wanted) {
                props.deinit();
                continue;
            }
            self.uniqueDeviceName(&props) catch {};
            const card = Card.create(self, number, props) catch |err| {
                // Access granted later shows as a change to /dev/snd, which rescans.
                std.log.warn("card {d}: {s}", .{ number, @errorName(err) });
                props.deinit();
                continue;
            };
            self.cards.append(self.allocator, card) catch {
                card.destroy();
                continue;
            };
            self.proxies.put(self.allocator, card.proxy, .{ .card = card }) catch {};
            std.log.info("card {d}: {s}", .{ number, card.name() });
        }
        var index: usize = 0;
        while (index < self.cards.items.len) {
            const card = self.cards.items[index];
            if (std.mem.indexOfScalar(u32, present.items, card.number) == null) {
                std.log.info("card {d} removed", .{card.number});
                _ = self.cards.orderedRemove(index);
                card.destroy();
            } else index += 1;
        }
        if (retry) self.card_timer = self.loop.timeout(card_retry_ms, &scanCards, self);
    }
    fn uniqueDeviceName(self: *Session, props: *Props) !void {
        const base = try self.allocator.dupe(u8, props.get("device.name") orelse return);
        defer self.allocator.free(base);
        var counter: u32 = 2;
        while (true) : (counter += 1) {
            var taken = false;
            for (self.cards.items) |card| taken = taken or std.mem.eql(u8, card.name(), props.get("device.name").?);
            if (!taken or counter > 99) return;
            try props.print("device.name", "{s}.{d}", .{ base, counter });
        }
    }
    fn watchCards(self: *Session) void {
        const fd = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
        if (linux.errno(fd) != .SUCCESS) return;
        self.inotify = @intCast(fd);
        _ = linux.inotify_add_watch(self.inotify, "/dev/snd", linux.IN.CREATE | linux.IN.DELETE | linux.IN.ATTRIB);
        _ = linux.inotify_add_watch(self.inotify, "/dev", linux.IN.CREATE | linux.IN.ONLYDIR);
        self.loop.watch(self.inotify, Loop.IN, &cardsChanged, self) catch {};
    }
    fn cardsChanged(data: ?*anyopaque, _: u32) void {
        const self: *Session = @ptrCast(@alignCast(data.?));
        var buffer: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
        while (true) {
            const count = linux.read(self.inotify, &buffer, buffer.len);
            if (linux.errno(count) != .SUCCESS or count == 0) break;
        }
        // /dev/snd may appear after start; watching it again is harmless.
        _ = linux.inotify_add_watch(self.inotify, "/dev/snd", linux.IN.CREATE | linux.IN.DELETE | linux.IN.ATTRIB);
        if (self.card_timer != 0) self.loop.cancel(self.card_timer);
        self.card_timer = self.loop.timeout(500, &scanCards, self);
    }

    // Registry.

    fn receive(data: ?*anyopaque, events: u32) void {
        const self: *Session = @ptrCast(@alignCast(data.?));
        self.dispatch() catch |err| {
            std.log.err("PipeWire connection: {s}", .{@errorName(err)});
            self.failed = true;
        };
        if (events & (Loop.ERR | Loop.HUP) != 0) self.failed = true;
    }
    fn dispatch(self: *Session) !void {
        try self.connection.read();
        while (try self.connection.next()) |message| {
            self.handle(message) catch |err| {
                std.log.err("message {d}:{d}: {s}", .{ message.id, message.opcode, @errorName(err) });
                return err;
            };
            if (self.failed) return;
        }
    }
    fn handle(self: *Session, message: wire.Message) !void {
        var body = message.body;
        if (message.id == spa.PW_ID_CORE) {
            try self.coreEvent(message.opcode, &body);
        } else if (message.id == self.registry) {
            try self.registryEvent(message.opcode, &body);
        } else if (self.proxies.get(message.id)) |proxy| switch (proxy) {
            .card => |card| try card.request(message.opcode, &body),
            .node => |global| if (message.opcode == spa.PW_NODE_EVENT_INFO) try self.nodeInfo(global, &body),
            .metadata => try self.metadataMethod(message.opcode, &body),
            .client, .link, .created => {},
        };
    }
    fn coreEvent(self: *Session, opcode: u8, body: *wire.Reader) !void {
        switch (opcode) {
            spa.PW_CORE_EVENT_PING => {
                const id = try body.int();
                const sequence = try body.int();
                const message = self.connection.begin();
                message.int(id);
                message.int(sequence);
                _ = try self.connection.end(spa.PW_ID_CORE, spa.PW_CORE_METHOD_PONG);
            },
            spa.PW_CORE_EVENT_ERROR => {
                const id = try body.uint();
                _ = try body.int();
                const res = try body.int();
                const text = try body.string() orelse "";
                // ENOENT: a request about an object that went away meanwhile.
                if (res == -2) std.log.debug("PipeWire error on {d}: {s}", .{ id, text }) else std.log.warn("PipeWire error on {d}: {s} ({d})", .{ id, text, res });
                // Errors about a request that raced with an object going away are
                // reported on the core too; only a broken connection is fatal.
                if (id == spa.PW_ID_CORE and (res == -32 or res == -104)) return error.ConnectionFailed;
                for (self.own_links.items, 0..) |link, index| if (link.proxy == id) {
                    _ = self.own_links.orderedRemove(index);
                    break;
                };
            },
            spa.PW_CORE_EVENT_REMOVE_ID => {
                const id = try body.uint();
                _ = self.proxies.remove(id);
                for (self.own_links.items, 0..) |link, index| if (link.proxy == id) {
                    _ = self.own_links.orderedRemove(index);
                    break;
                };
                self.connection.releaseId(id);
            },
            spa.PW_CORE_EVENT_BOUND_ID, spa.PW_CORE_EVENT_BOUND_PROPS => {
                const id = try body.uint();
                const global = try body.uint();
                if (self.proxies.get(id)) |proxy| if (proxy == .card and proxy.card.global == null) proxy.card.bound(global);
            },
            else => {},
        }
    }
    fn registryEvent(self: *Session, opcode: u8, body: *wire.Reader) !void {
        switch (opcode) {
            spa.PW_REGISTRY_EVENT_GLOBAL => {
                const id = try body.uint();
                _ = try body.uint();
                const interface = try body.string() orelse return error.Protocol;
                _ = try body.uint();
                var dict = try body.dict();
                const kind: @FieldType(Global, "kind") = if (std.mem.eql(u8, interface, spa.PW_TYPE_INTERFACE_Node)) .node else if (std.mem.eql(u8, interface, PW_TYPE_INTERFACE_Port)) .port else if (std.mem.eql(u8, interface, PW_TYPE_INTERFACE_Link)) .link else if (std.mem.eql(u8, interface, PW_TYPE_INTERFACE_Client)) .client else return;
                const global = try self.allocator.create(Global);
                global.* = .{ .id = id, .kind = kind, .props = .init(self.allocator) };
                errdefer {
                    global.props.deinit();
                    self.allocator.destroy(global);
                }
                try global.props.updateWire(&dict);
                try self.globals.put(self.allocator, id, global);
                switch (kind) {
                    // Streams' targets and layouts are only in the full node properties.
                    .node => global.proxy = try self.bind(id, interface, 3, .{ .node = id }),
                    .client => {
                        const access = global.props.get("pipewire.access") orelse "";
                        if (std.mem.eql(u8, access, "flatpak") or std.mem.eql(u8, access, "restricted")) {
                            global.proxy = try self.bind(id, interface, 3, .{ .client = id });
                            self.grant(global.proxy);
                        }
                    },
                    else => {},
                }
                self.scheduleRescan();
            },
            spa.PW_REGISTRY_EVENT_GLOBAL_REMOVE => {
                const id = try body.uint();
                const entry = self.globals.fetchSwapRemove(id) orelse return;
                const global = entry.value;
                if (global.suspend_timer != 0) self.loop.cancel(global.suspend_timer);
                if (global.kind == .node) {
                    if (self.targets.fetchRemove(id)) |target| self.allocator.free(target.value);
                }
                global.props.deinit();
                self.allocator.destroy(global);
                self.scheduleRescan();
            },
            else => {},
        }
    }
    fn bind(self: *Session, id: u32, interface: []const u8, version: u32, proxy: Proxy) !u32 {
        const new = self.connection.newId();
        const message = self.connection.begin();
        message.uint(id);
        message.string(interface);
        message.uint(version);
        message.uint(new);
        _ = try self.connection.end(self.registry, spa.PW_REGISTRY_METHOD_BIND);
        try self.proxies.put(self.allocator, new, proxy);
        return new;
    }
    /// Sandboxed clients may see and use every object, as WirePlumber allows.
    fn grant(self: *Session, proxy: u32) void {
        const message = self.connection.begin();
        message.int(1);
        message.uint(spa.PW_ID_ANY);
        message.uint(PW_PERM_R | PW_PERM_X);
        _ = self.connection.end(proxy, PW_CLIENT_METHOD_UPDATE_PERMISSIONS) catch self.fail();
    }
    fn nodeInfo(self: *Session, id: u32, body: *wire.Reader) !void {
        const global = self.globals.get(id) orelse return;
        _ = try body.uint();
        _ = try body.int();
        _ = try body.int();
        const mask: u64 = @bitCast(try body.long());
        _ = try body.int();
        _ = try body.int();
        const state: i32 = @bitCast(try body.id());
        _ = try body.string();
        var dict = try body.dict();
        if (mask & spa.PW_NODE_CHANGE_MASK_PROPS != 0) {
            global.props.clear();
            try global.props.updateWire(&dict);
            self.scheduleRescan();
        }
        if (mask & spa.PW_NODE_CHANGE_MASK_STATE != 0) {
            global.state = state;
            self.idleChanged(global);
        }
    }

    /// Suspends an ALSA node that stays idle, closing the device.
    fn idleChanged(self: *Session, global: *Global) void {
        if (global.props.get("api.alsa.path") == null) return;
        if (global.state == PW_NODE_STATE_IDLE) {
            if (global.suspend_timer == 0) global.suspend_timer = self.loop.timeout(suspend_ms, &suspendIdle, global);
        } else if (global.suspend_timer != 0) {
            self.loop.cancel(global.suspend_timer);
            global.suspend_timer = 0;
        }
    }
    fn suspendIdle(data: ?*anyopaque) void {
        const global: *Global = @ptrCast(@alignCast(data.?));
        global.suspend_timer = 0;
        const self = current orelse return;
        if (global.state == PW_NODE_STATE_IDLE and global.proxy != 0) self.command(global.proxy, spa.SPA_NODE_COMMAND_Suspend);
    }

    // Defaults.

    fn metadataProperty(self: *Session, subject: u32, key: []const u8, value: ?[]const u8) !void {
        if (subject == 0) {
            inline for (.{ Kind.sink, Kind.source }) |kind| if (std.mem.eql(u8, key, kind.key())) {
                const text = value orelse return;
                const name = jsonName(self.allocator, text) orelse return;
                defer self.allocator.free(name);
                if (self.state.choose(kind, name) catch false) {
                    self.saveState();
                    self.scheduleRescan();
                }
            };
            return;
        }
        if (std.mem.eql(u8, key, "target.object") or std.mem.eql(u8, key, "target.node")) {
            if (self.targets.fetchRemove(subject)) |old| self.allocator.free(old.value);
            if (value) |text| {
                const target = jsonName(self.allocator, text) orelse try self.allocator.dupe(u8, std.mem.trim(u8, text, "\""));
                try self.targets.put(self.allocator, subject, target);
            }
            self.scheduleRescan();
        }
    }
    /// The "name" of a `{ "name": ... }` value.
    fn jsonName(a: std.mem.Allocator, text: []const u8) ?[]u8 {
        const parsed = std.json.parseFromSlice(struct { name: []const u8 }, a, text, .{ .ignore_unknown_fields = true }) catch return null;
        defer parsed.deinit();
        return a.dupe(u8, parsed.value.name) catch null;
    }

    fn findNode(self: *Session, reference: []const u8) ?*Global {
        const number = std.fmt.parseInt(u32, reference, 10) catch null;
        for (self.globals.values()) |global| {
            if (global.kind != .node) continue;
            if (std.mem.eql(u8, global.props.get("node.name") orelse "", reference)) return global;
            if (number) |value| if (global.number("object.serial") == value or global.id == value) return global;
        }
        return null;
    }
    fn isDevice(global: *const Global, kind: Kind) bool {
        const class = global.class();
        return switch (kind) {
            .sink => std.mem.eql(u8, class, "Audio/Sink") or std.mem.eql(u8, class, "Audio/Duplex"),
            .source => std.mem.eql(u8, class, "Audio/Source") or std.mem.eql(u8, class, "Audio/Source/Virtual") or std.mem.eql(u8, class, "Audio/Duplex"),
        };
    }
    /// Whether a card's node has something plugged in, as the jacks of its
    /// routes tell, so that priority alone does not pick a node with nothing
    /// connected, like an HDMI output without a monitor.
    fn available(self: *Session, global: *const Global) bool {
        const device = std.fmt.parseInt(u32, global.props.get("device.id") orelse return true, 10) catch return true;
        const index = std.fmt.parseInt(i32, global.props.get("card.profile.device") orelse return true, 10) catch return true;
        for (self.cards.items) |card| if ((card.global orelse continue) == device) return card.available(index);
        return true;
    }
    /// The user's choice or the highest priority device, preferring ones with
    /// something plugged in.
    fn chooseDefault(self: *Session, kind: Kind) ?*Global {
        return self.pickDefault(kind, true) orelse self.pickDefault(kind, false);
    }
    fn pickDefault(self: *Session, kind: Kind, plugged_only: bool) ?*Global {
        for (self.state.chosen(kind)) |name| if (self.findNode(name)) |global| if (isDevice(global, kind) and (!plugged_only or self.available(global))) return global;
        var best: ?*Global = null;
        var best_priority: i64 = std.math.minInt(i64);
        for (self.globals.values()) |global| {
            if (global.kind != .node or !isDevice(global, kind)) continue;
            if (plugged_only and !self.available(global)) continue;
            const priority = std.fmt.parseInt(i64, global.props.get("priority.session") orelse "0", 10) catch 0;
            if (priority > best_priority) {
                best = global;
                best_priority = priority;
            }
        }
        return best;
    }
    fn publishDefaults(self: *Session) void {
        inline for (.{ Kind.sink, Kind.source }, .{ "default.audio.sink", "default.audio.source" }) |kind, key| {
            const chosen = self.chooseDefault(kind);
            const name: ?[]const u8 = if (chosen) |global| global.props.get("node.name") else null;
            const slot = &self.published[@backingInt(kind)];
            const same = if (slot.*) |old| (name != null and std.mem.eql(u8, old, name.?)) else name == null;
            if (!same) {
                if (slot.*) |old| self.allocator.free(old);
                slot.* = if (name) |value| self.allocator.dupe(u8, value) catch null else null;
                if (name) |value| {
                    var buffer: [512]u8 = undefined;
                    const json = std.fmt.bufPrint(&buffer, "{{ \"name\": \"{s}\" }}", .{value}) catch return;
                    self.setMetadata(key, json);
                } else self.setMetadata(key, null);
            }
        }
    }
    fn publishConfigured(self: *Session) void {
        inline for (.{ Kind.sink, Kind.source }) |kind| {
            const chosen = self.state.chosen(kind);
            if (chosen.len > 0) {
                var buffer: [512]u8 = undefined;
                const json = std.fmt.bufPrint(&buffer, "{{ \"name\": \"{s}\" }}", .{chosen[0]}) catch return;
                self.setMetadata(kind.key(), json);
            }
        }
    }

    // Linking.

    pub fn scheduleRescan(self: *Session) void {
        if (self.rescan_timer == 0) self.rescan_timer = self.loop.timeout(rescan_ms, &rescan, self);
    }
    fn rescan(data: ?*anyopaque) void {
        const self: *Session = @ptrCast(@alignCast(data.?));
        self.rescan_timer = 0;
        for (self.globals.values()) |global| if (global.kind == .node) self.configureDevice(global);
        self.publishDefaults();
        for (self.globals.values()) |global| {
            if (global.kind != .node) continue;
            const class = global.class();
            const playback = std.mem.eql(u8, class, "Stream/Output/Audio");
            const capture = std.mem.eql(u8, class, "Stream/Input/Audio");
            const video = std.mem.eql(u8, class, "Stream/Input/Video");
            if (!playback and !capture and !video) continue;
            if (!global.props.flag("node.autoconnect")) continue;
            const target = self.resolveTarget(global, playback, video) orelse {
                self.unlink(global.id, null);
                continue;
            };
            self.connect(global, target, playback, video);
        }
    }
    fn resolveTarget(self: *Session, stream: *Global, playback: bool, video: bool) ?*Global {
        const explicit: ?[]const u8 = self.targets.get(stream.id) orelse stream.props.get("target.object") orelse stream.props.get("node.target");
        if (explicit) |reference| if (reference.len > 0 and !std.mem.eql(u8, reference, "-1")) {
            if (self.findNode(reference)) |target| if (target.id != stream.id) return target;
            if (stream.props.flag("node.dont-fallback")) return null;
        };
        if (video) {
            var best: ?*Global = null;
            var best_priority: i64 = std.math.minInt(i64);
            for (self.globals.values()) |global| {
                if (global.kind != .node or !std.mem.eql(u8, global.class(), "Video/Source")) continue;
                const priority = std.fmt.parseInt(i64, global.props.get("priority.session") orelse "0", 10) catch 0;
                if (priority > best_priority) {
                    best = global;
                    best_priority = priority;
                }
            }
            return best;
        }
        if (playback or stream.props.flag("stream.capture.sink")) return self.chooseDefault(.sink);
        return self.chooseDefault(.source);
    }
    fn portsOf(self: *Session, node: u32, output: bool, monitor: ?bool, out: *std.ArrayList(*Global)) void {
        for (self.globals.values()) |global| {
            if (global.kind != .port or global.node() != node or global.output() != output) continue;
            if (global.props.flag("port.control")) continue;
            if (monitor) |wanted| if (global.props.flag("port.monitor") != wanted) continue;
            out.append(self.allocator, global) catch return;
        }
        std.mem.sort(*Global, out.items, {}, struct {
            fn less(_: void, a: *Global, b: *Global) bool {
                return a.number("port.id") < b.number("port.id");
            }
        }.less);
    }
    fn connect(self: *Session, stream: *Global, target: *Global, playback: bool, video: bool) void {
        // A sink is captured through its monitor ports.
        const target_is_sink = std.mem.eql(u8, target.class(), "Audio/Sink") or std.mem.eql(u8, target.class(), "Audio/Duplex");
        if (!video and !stream.props.flag("stream.dont-remix")) self.configure(stream, target, playback);
        var outs: std.ArrayList(*Global) = .empty;
        defer outs.deinit(self.allocator);
        var ins: std.ArrayList(*Global) = .empty;
        defer ins.deinit(self.allocator);
        if (playback) {
            self.portsOf(stream.id, true, null, &outs);
            self.portsOf(target.id, false, null, &ins);
        } else {
            self.portsOf(target.id, true, if (video) null else target_is_sink, &outs);
            self.portsOf(stream.id, false, null, &ins);
        }
        if (outs.items.len == 0 or ins.items.len == 0) return;
        var pairs: std.ArrayList([2]u32) = .empty;
        defer pairs.deinit(self.allocator);
        var visited = std.DynamicBitSetUnmanaged.initEmpty(self.allocator, ins.items.len) catch return;
        defer visited.deinit(self.allocator);
        for (outs.items, 0..) |out, out_index| {
            var best: ?usize = null;
            var best_score: u32 = 0;
            for (ins.items, 0..) |in, index| {
                const value = if (video) (if (index == out_index) @as(u32, 100) else 0) else score(out.props.get("audio.channel") orelse "", in.props.get("audio.channel") orelse "", visited.isSet(index));
                if (value > best_score) {
                    best_score = value;
                    best = index;
                }
            }
            const index = best orelse continue;
            if (visited.isSet(index)) continue;
            visited.set(index);
            pairs.append(self.allocator, .{ out.id, ins.items[index].id }) catch return;
        }
        self.unlink(stream.id, pairs.items);
        for (pairs.items) |pair| {
            if (self.linked(pair[0], pair[1])) continue;
            var props = Props.init(self.allocator);
            defer props.deinit();
            const output_node = if (playback) stream.id else target.id;
            const input_node = if (playback) target.id else stream.id;
            props.print("link.output.node", "{d}", .{output_node}) catch return;
            props.print("link.output.port", "{d}", .{pair[0]}) catch return;
            props.print("link.input.node", "{d}", .{input_node}) catch return;
            props.print("link.input.port", "{d}", .{pair[1]}) catch return;
            props.set("object.linger", "false") catch return;
            const proxy = self.createObject("link-factory", PW_TYPE_INTERFACE_Link, 3, &props) catch return;
            self.proxies.put(self.allocator, proxy, .link) catch {};
            self.own_links.append(self.allocator, .{ .proxy = proxy, .stream = stream.id, .out_port = pair[0], .in_port = pair[1] }) catch {};
        }
    }
    fn linked(self: *Session, out_port: u32, in_port: u32) bool {
        for (self.own_links.items) |link| if (link.out_port == out_port and link.in_port == in_port) return true;
        for (self.globals.values()) |global| {
            if (global.kind == .link and global.number("link.output.port") == out_port and global.number("link.input.port") == in_port) return true;
        }
        return false;
    }
    /// Removes this session's links of `stream` other than `keep`.
    fn unlink(self: *Session, stream: u32, keep: ?[]const [2]u32) void {
        var index: usize = 0;
        while (index < self.own_links.items.len) {
            const link = self.own_links.items[index];
            var wanted = false;
            if (keep) |pairs| for (pairs) |pair| {
                wanted = wanted or (pair[0] == link.out_port and pair[1] == link.in_port);
            };
            if (link.stream == stream and !wanted) {
                _ = self.own_links.orderedRemove(index);
                self.destroyProxy(link.proxy);
            } else index += 1;
        }
    }
    /// The channel layout of a node: its `audio.position`, else the usual
    /// layout for its `audio.channels`.
    fn layout(global: *const Global) []const u8 {
        if (global.props.get("audio.position")) |position| return position;
        const channels = global.number("audio.channels");
        return switch (channels) {
            1 => "MONO",
            3 => "FL,FR,LFE",
            4 => "FL,FR,RL,RR",
            5 => "FL,FR,FC,RL,RR",
            6 => "FL,FR,FC,LFE,RL,RR",
            8 => "FL,FR,FC,LFE,RL,RR,SL,SR",
            else => "FL,FR",
        };
    }
    /// Sets a node's ports to one DSP port per channel of `position`.
    fn portConfig(self: *Session, node: *Global, direction: u32, monitor: bool, position: []const u8) void {
        var names: [64][]const u8 = undefined;
        const count = positions(position, &names);
        if (count == 0 or node.proxy == 0) return;
        var ids: [64]u32 = undefined;
        for (names[0..count], ids[0..count]) |name, *id| id.* = channelId(name);
        var format_buffer: [512]u8 align(8) = undefined;
        var format = Pod.Builder.init(&format_buffer, spa.SPA_TYPE_OBJECT_Format, spa.SPA_PARAM_Format) catch return;
        format.identifier(spa.SPA_FORMAT_mediaType, spa.SPA_MEDIA_TYPE_audio) catch return;
        format.identifier(spa.SPA_FORMAT_mediaSubtype, spa.SPA_MEDIA_SUBTYPE_raw) catch return;
        format.identifier(spa.SPA_FORMAT_AUDIO_format, spa.SPA_AUDIO_FORMAT_F32P) catch return;
        format.integer(spa.SPA_FORMAT_AUDIO_channels, @intCast(count)) catch return;
        format.ids(spa.SPA_FORMAT_AUDIO_position, ids[0..count]) catch return;
        var config_buffer: [768]u8 align(8) = undefined;
        var config = Pod.Builder.init(&config_buffer, SPA_TYPE_OBJECT_ParamPortConfig, spa.SPA_PARAM_PortConfig) catch return;
        config.identifier(SPA_PARAM_PORT_CONFIG_direction, direction) catch return;
        config.identifier(SPA_PARAM_PORT_CONFIG_mode, SPA_PARAM_PORT_CONFIG_MODE_dsp) catch return;
        config.boolean(SPA_PARAM_PORT_CONFIG_monitor, monitor) catch return;
        config.boolean(SPA_PARAM_PORT_CONFIG_control, false) catch return;
        config.object(SPA_PARAM_PORT_CONFIG_format, format.view()) catch return;
        // PortConfig only applies to a node that is not running.
        if (node.state >= PW_NODE_STATE_IDLE) self.command(node.proxy, spa.SPA_NODE_COMMAND_Suspend);
        self.setParam(node.proxy, spa.SPA_PARAM_PortConfig, config.view());
    }
    /// Gives a device node without configured ports one port per channel,
    /// with monitor ports on sinks.
    fn configureDevice(self: *Session, node: *Global) void {
        if (node.configured_for != 0 or node.proxy == 0) return;
        // Only adapters take a PortConfig; ALSA nodes configure themselves.
        if (!std.mem.startsWith(u8, node.props.get("library.name") orelse "", "audioconvert/")) return;
        if (node.props.get("adapter.auto-port-config") != null) return;
        const sink = isDevice(node, .sink);
        const source = isDevice(node, .source);
        if (!sink and !source) return;
        node.configured_for = node.id;
        // Ports left by an earlier session run stay as they are.
        if (self.hasPorts(node.id, !sink)) return;
        self.portConfig(node, if (sink) SPA_DIRECTION_INPUT else spa.SPA_DIRECTION_OUTPUT, sink, layout(node));
    }
    fn hasPorts(self: *Session, node: u32, output: bool) bool {
        for (self.globals.values()) |global| if (global.kind == .port and global.node() == node and global.output() == output) return true;
        return false;
    }
    /// Whether a node already has one port per channel of `position`, in order.
    fn portsMatch(self: *Session, node: u32, output: bool, position: []const u8) bool {
        var names: [64][]const u8 = undefined;
        const count = positions(position, &names);
        var ports: std.ArrayList(*Global) = .empty;
        defer ports.deinit(self.allocator);
        self.portsOf(node, output, null, &ports);
        if (ports.items.len != count) return false;
        for (ports.items, names[0..count]) |port, name| if (!std.mem.eql(u8, port.props.get("audio.channel") orelse "", name)) return false;
        return true;
    }
    /// Converts a stream to its target's channel layout in the stream itself.
    fn configure(self: *Session, stream: *Global, target: *Global, playback: bool) void {
        const position = layout(target);
        const hash = std.hash.Wyhash.hash(0, position);
        if (stream.configured_for == target.id and stream.configured_layout == hash) return;
        stream.configured_for = target.id;
        stream.configured_layout = hash;
        if (self.portsMatch(stream.id, playback, position)) return;
        self.portConfig(stream, if (playback) spa.SPA_DIRECTION_OUTPUT else SPA_DIRECTION_INPUT, false, position);
    }
};

var current: ?*Session = null;

pub fn run(a: std.mem.Allocator, io: std.Io) !void {
    const loop = try Loop.create(a, io);
    defer loop.destroy();
    const connection = wire.Connection.connect(a, io, &.{
        .{ "application.name", "Desktop audio session" },
        .{ "media.category", "Manager" },
    }) catch return error.PipeWireUnavailable;
    var session = Session{ .allocator = a, .io = io, .loop = loop, .connection = connection, .state = .{ .allocator = a } };
    current = &session;
    defer {
        current = null;
        for (session.cards.items) |card| card.destroy();
        session.cards.deinit(a);
        for (session.globals.values()) |global| {
            global.props.deinit();
            a.destroy(global);
        }
        session.globals.deinit(a);
        var targets = session.targets.valueIterator();
        while (targets.next()) |value| a.free(value.*);
        session.targets.deinit(a);
        session.proxies.deinit(a);
        session.own_links.deinit(a);
        while (session.meta.items.len > 0) session.metaRemove(0);
        session.meta.deinit(a);
        for (session.published) |value| if (value) |name| a.free(name);
        if (session.state_path) |path| a.free(path);
        session.state.deinit();
        if (session.inotify >= 0) _ = linux.close(session.inotify);
        connection.destroy();
    }
    session.loadState();
    session.registry = connection.newId();
    var message = connection.begin();
    message.int(spa.PW_VERSION_REGISTRY);
    message.uint(session.registry);
    _ = try connection.end(spa.PW_ID_CORE, spa.PW_CORE_METHOD_GET_REGISTRY);
    var metadata = Props.init(a);
    defer metadata.deinit();
    try metadata.set("metadata.name", "default");
    session.metadata = try session.createObject("metadata", spa.PW_TYPE_INTERFACE_Metadata, 3, &metadata);
    try session.proxies.put(a, session.metadata, .metadata);
    session.publishConfigured();
    try loop.watch(connection.fd, Loop.IN, &Session.receive, &session);
    session.watchCards();
    Session.scanCards(&session);
    while (!session.failed) try loop.iterate();
    return error.PipeWireDisconnected;
}

test "channel names map to SPA positions and ports score like WirePlumber" {
    try std.testing.expectEqual(@as(u32, 3), channelId("FL"));
    try std.testing.expectEqual(@as(u32, 2), channelId("MONO"));
    try std.testing.expectEqual(@as(u32, SPA_AUDIO_CHANNEL_START_Aux + 7), channelId("AUX7"));
    var names: [8][]const u8 = undefined;
    const count = positions("[ FL, FR, RL, RR ]", &names);
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expectEqualStrings("RR", names[3]);
    try std.testing.expectEqual(@as(u32, 105), score("FL", "FL", false));
    try std.testing.expectEqual(@as(u32, 65), score("SL", "RL", false));
    try std.testing.expectEqual(@as(u32, 15), score("MONO", "FL", false));
    try std.testing.expectEqual(@as(u32, 0), score("MONO", "FL", true));
    try std.testing.expectEqual(@as(u32, 0), score("FL", "FR", false));
}

test "the JSON name of a metadata value" {
    const a = std.testing.allocator;
    const name = Session.jsonName(a, "{ \"name\": \"alsa_output.pci-0000_00_1f.3.analog-stereo\" }").?;
    defer a.free(name);
    try std.testing.expectEqualStrings("alsa_output.pci-0000_00_1f.3.analog-stereo", name);
    try std.testing.expect(Session.jsonName(a, "not json") == null);
}

test "loop timers fire in deadline order and can be cancelled" {
    const a = std.testing.allocator;
    const loop = try Loop.create(a, std.testing.io);
    defer loop.destroy();
    const Recorder = struct {
        var order: [4]u8 = undefined;
        var count: usize = 0;
        fn first(_: ?*anyopaque) void {
            order[count] = 1;
            count += 1;
        }
        fn second(_: ?*anyopaque) void {
            order[count] = 2;
            count += 1;
        }
    };
    Recorder.count = 0;
    _ = loop.timeout(5, Recorder.second, null);
    _ = loop.timeout(0, Recorder.first, null);
    const cancelled = loop.timeout(0, Recorder.second, null);
    loop.cancel(cancelled);
    while (Recorder.count < 2) try loop.iterate();
    try std.testing.expectEqualSlices(u8, &.{ 1, 2 }, Recorder.order[0..2]);
}
