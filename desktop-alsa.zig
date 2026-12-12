//! Native Linux ALSA card, PCM, jack, ELD and hardware mixer interface over
//! /dev/snd/controlC* ioctls.
const std = @import("std");
const linux = std.os.linux;
const spa = @import("desktop-spa.zig");

// ------------------------------------------------------------------ Linux ALSA UAPI ABI

pub const abi = struct {
    pub const SNDRV_PCM_STREAM_PLAYBACK: c_int = 0;
    pub const SNDRV_PCM_STREAM_CAPTURE: c_int = 1;

    pub const SNDRV_CTL_ELEM_TYPE_BOOLEAN: c_int = 1;
    pub const SNDRV_CTL_ELEM_TYPE_INTEGER: c_int = 2;
    pub const SNDRV_CTL_ELEM_TYPE_BYTES: c_int = 4;
    pub const SNDRV_CTL_ELEM_TYPE_INTEGER64: c_int = 6;

    pub const SNDRV_CTL_ELEM_IFACE_CARD: c_int = 0;
    pub const SNDRV_CTL_ELEM_IFACE_MIXER: c_int = 2;
    pub const SNDRV_CTL_ELEM_IFACE_PCM: c_int = 3;

    pub const SNDRV_CTL_ELEM_ACCESS_TLV_READ: u32 = 1 << 4;

    pub const SNDRV_CTL_TLVT_CONTAINER: u32 = 0;
    pub const SNDRV_CTL_TLVT_DB_SCALE: u32 = 1;
    pub const SNDRV_CTL_TLVT_DB_LINEAR: u32 = 2;
    pub const SNDRV_CTL_TLVT_DB_RANGE: u32 = 3;
    pub const SNDRV_CTL_TLVT_DB_MINMAX: u32 = 4;
    pub const SNDRV_CTL_TLVT_DB_MINMAX_MUTE: u32 = 5;
    pub const SNDRV_CTL_TLVD_DB_SCALE_MASK: u32 = 0xffff;
    pub const SNDRV_CTL_TLVD_DB_SCALE_MUTE: u32 = 0x10000;

    pub const snd_pcm_info = extern struct {
        device: u32 = 0,
        subdevice: u32 = 0,
        stream: c_int = 0,
        card: c_int = 0,
        id: [64]u8 = @splat(0),
        name: [80]u8 = @splat(0),
        subname: [32]u8 = @splat(0),
        dev_class: c_int = 0,
        dev_subclass: c_int = 0,
        subdevices_count: u32 = 0,
        subdevices_avail: u32 = 0,
        pad1: [16]u8 = @splat(0),
        reserved: [64]u8 = @splat(0),
    };

    pub const snd_ctl_card_info = extern struct {
        card: c_int = 0,
        pad: c_int = 0,
        id: [16]u8 = @splat(0),
        driver: [16]u8 = @splat(0),
        name: [32]u8 = @splat(0),
        longname: [80]u8 = @splat(0),
        reserved_: [16]u8 = @splat(0),
        mixername: [80]u8 = @splat(0),
        components: [128]u8 = @splat(0),
    };

    pub const snd_ctl_elem_id = extern struct {
        numid: u32 = 0,
        iface: c_int = 0,
        device: u32 = 0,
        subdevice: u32 = 0,
        name: [44]u8 = @splat(0),
        index: u32 = 0,
    };

    pub const snd_ctl_elem_list = extern struct {
        offset: u32 = 0,
        space: u32 = 0,
        used: u32 = 0,
        count: u32 = 0,
        pids: ?[*]snd_ctl_elem_id = null,
        reserved: [50]u8 = @splat(0),
    };

    pub const snd_ctl_elem_info = extern struct {
        id: snd_ctl_elem_id = .{},
        type: c_int = 0,
        access: u32 = 0,
        count: u32 = 0,
        owner: i32 = 0,
        value: extern union {
            integer: extern struct { min: c_long, max: c_long, step: c_long },
            integer64: extern struct { min: i64, max: i64, step: i64 },
            reserved: [128]u8,
        } = .{ .reserved = @splat(0) },
        reserved: [64]u8 = @splat(0),
    };

    pub const snd_ctl_elem_value = extern struct {
        id: snd_ctl_elem_id = .{},
        indirect: u32 = 0,
        value: extern union {
            integer: [128]c_long,
            integer64: [64]i64,
            enumerated: [128]u32,
            bytes: [512]u8,
        } = .{ .integer = @splat(0) },
        reserved: [128]u8 = @splat(0),
    };

    pub const snd_ctl_tlv = extern struct {
        numid: u32 = 0,
        length: u32 = 0,
    };

    pub const snd_ctl_event = extern struct {
        type: c_int = 0,
        data: extern union {
            elem: extern struct {
                mask: u32,
                id: snd_ctl_elem_id,
            },
            data8: [60]u8,
        } = .{ .data8 = @splat(0) },
    };
    pub const SNDRV_CTL_EVENT_ELEM: c_int = 0;
    pub const SNDRV_CTL_EVENT_MASK_VALUE: u32 = 1 << 0;

    pub const SNDRV_CTL_IOCTL_CARD_INFO = linux.IOCTL.IOR('U', 0x01, snd_ctl_card_info);
    pub const SNDRV_CTL_IOCTL_ELEM_LIST = linux.IOCTL.IOWR('U', 0x10, snd_ctl_elem_list);
    pub const SNDRV_CTL_IOCTL_ELEM_INFO = linux.IOCTL.IOWR('U', 0x11, snd_ctl_elem_info);
    pub const SNDRV_CTL_IOCTL_ELEM_READ = linux.IOCTL.IOWR('U', 0x12, snd_ctl_elem_value);
    pub const SNDRV_CTL_IOCTL_ELEM_WRITE = linux.IOCTL.IOWR('U', 0x13, snd_ctl_elem_value);
    pub const SNDRV_CTL_IOCTL_SUBSCRIBE_EVENTS = linux.IOCTL.IOWR('U', 0x16, c_int);
    pub const SNDRV_CTL_IOCTL_TLV_READ = linux.IOCTL.IOWR('U', 0x1a, snd_ctl_tlv);
    pub const SNDRV_CTL_IOCTL_PCM_NEXT_DEVICE = linux.IOCTL.IOR('U', 0x30, c_int);
    pub const SNDRV_CTL_IOCTL_PCM_INFO = linux.IOCTL.IOWR('U', 0x31, snd_pcm_info);
};

// ------------------------------------------------------------------ 0 dB step from TLV

/// The raw step of an integer control nearest 0 dB, from its ALSA TLV dB
/// description, or null when that has none. When the whole range is above or
/// below 0 dB, the nearest end.
pub fn unityStep(tlv: []const u32, raw_min: i64, raw_max: i64) ?i64 {
    if (tlv.len < 2 or 2 + tlv[1] / 4 > tlv.len) return null;
    const body = tlv[2 .. 2 + tlv[1] / 4];
    switch (tlv[0]) {
        abi.SNDRV_CTL_TLVT_DB_SCALE => {
            if (body.len < 2) return null;
            const min_cb: i64 = @as(i32, @bitCast(body[0]));
            const step_cb: i64 = body[1] & abi.SNDRV_CTL_TLVD_DB_SCALE_MASK;
            if (step_cb == 0) return raw_max;
            return std.math.clamp(raw_min + @divFloor(@divFloor(step_cb, 2) - min_cb, step_cb), raw_min, raw_max);
        },
        abi.SNDRV_CTL_TLVT_DB_MINMAX, abi.SNDRV_CTL_TLVT_DB_MINMAX_MUTE, abi.SNDRV_CTL_TLVT_DB_LINEAR => {
            if (body.len < 2) return null;
            const min_cb: f64 = @floatFromInt(@as(i32, @bitCast(body[0])));
            const max_cb: f64 = @floatFromInt(@as(i32, @bitCast(body[1])));
            if (max_cb <= min_cb) return raw_max;
            const frac = std.math.clamp(-min_cb / (max_cb - min_cb), 0, 1);
            return raw_min + @as(i64, @intFromFloat(@round(frac * @as(f64, @floatFromInt(raw_max - raw_min)))));
        },
        abi.SNDRV_CTL_TLVT_CONTAINER => {
            var rest = body;
            while (rest.len >= 2) {
                const item_len = 2 + (rest[1] + 3) / 4;
                if (item_len > rest.len) break;
                if (unityStep(rest[0..item_len], raw_min, raw_max)) |step| return step;
                rest = rest[item_len..];
            }
            return null;
        },
        abi.SNDRV_CTL_TLVT_DB_RANGE => {
            // Sub-ranges rise in dB: 0 dB is in the first one whose step
            // falls short of its top, else at the top of the last.
            var last: ?i64 = null;
            var rest = body;
            while (rest.len >= 4) {
                const item_len = 4 + (rest[3] + 3) / 4;
                if (item_len > rest.len) break;
                defer rest = rest[item_len..];
                const sub_max: i64 = @as(i32, @bitCast(rest[1]));
                const step = unityStep(rest[2..item_len], @as(i32, @bitCast(rest[0])), sub_max) orelse continue;
                if (step < sub_max) return step;
                last = step;
            }
            return last;
        },
        else => return null,
    }
}

/// Extracts the monitor product name from a raw HDMI/DP ELD byte block.
pub fn parseEldMonitorName(eld: []const u8) ?[]const u8 {
    if (eld.len < 20) return null;
    const mnl: usize = eld[4] & 0x1f;
    if (mnl == 0 or 20 + mnl > eld.len) return null;
    const raw = std.mem.trim(u8, eld[20 .. 20 + mnl], " \t\r\n\x00");
    return if (raw.len == 0) null else raw;
}

// ------------------------------------------------------------------ Control device handle

pub const PcmInfo = struct {
    device: u32,
    playback: bool,
    id: []const u8 = "",
    name: []const u8 = "",
};

pub const Element = struct {
    numid: u32,
    iface: c_int,
    device: u32 = 0,
    kind: c_int,
    count: u32,
    /// For an integer control, its raw step at 0 dB, else its top step.
    unity: i64 = 0,
    name: []const u8,
};

pub const Control = struct {
    fd: i32,

    pub fn open(number: u32) !Control {
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&path_buf, "/dev/snd/controlC{d}", .{number}, 0) catch return error.DeviceUnavailable;
        const rc = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.DeviceUnavailable;
        return .{ .fd = @intCast(rc) };
    }

    pub fn close(self: *Control) void {
        if (self.fd >= 0) {
            _ = linux.close(self.fd);
            self.fd = -1;
        }
    }

    fn ioctl(self: *const Control, req: u32, arg: anytype) !void {
        const rc = linux.ioctl(self.fd, req, @intFromPtr(arg));
        if (linux.errno(rc) != .SUCCESS) return error.IoctlFailed;
    }

    pub fn cardInfo(self: *const Control) !abi.snd_ctl_card_info {
        var info: abi.snd_ctl_card_info = .{};
        try self.ioctl(abi.SNDRV_CTL_IOCTL_CARD_INFO, &info);
        return info;
    }

    pub fn subscribeEvents(self: *const Control) !void {
        var enable: c_int = 1;
        try self.ioctl(abi.SNDRV_CTL_IOCTL_SUBSCRIBE_EVENTS, &enable);
    }

    /// The card's PCM streams, with their names allocated in `a`.
    pub fn enumPcms(self: *const Control, allocator: std.mem.Allocator) ![]PcmInfo {
        var list: std.ArrayList(PcmInfo) = .empty;
        var dev: c_int = -1;
        while (true) {
            self.ioctl(abi.SNDRV_CTL_IOCTL_PCM_NEXT_DEVICE, &dev) catch break;
            if (dev < 0) break;
            for ([_]c_int{ abi.SNDRV_PCM_STREAM_PLAYBACK, abi.SNDRV_PCM_STREAM_CAPTURE }) |stream| {
                var info: abi.snd_pcm_info = .{ .device = @intCast(dev), .stream = stream };
                self.ioctl(abi.SNDRV_CTL_IOCTL_PCM_INFO, &info) catch continue;
                try list.append(allocator, .{
                    .device = info.device,
                    .playback = stream == abi.SNDRV_PCM_STREAM_PLAYBACK,
                    .id = try allocator.dupe(u8, std.mem.sliceTo(&info.id, 0)),
                    .name = try allocator.dupe(u8, std.mem.sliceTo(&info.name, 0)),
                });
            }
        }
        return list.items;
    }

    /// The card's control elements, with their names allocated in `a`.
    pub fn enumElements(self: *const Control, allocator: std.mem.Allocator) ![]Element {
        var list_req: abi.snd_ctl_elem_list = .{};
        try self.ioctl(abi.SNDRV_CTL_IOCTL_ELEM_LIST, &list_req);
        const ids = try allocator.alloc(abi.snd_ctl_elem_id, list_req.count);
        @memset(ids, .{});
        list_req.space = list_req.count;
        list_req.pids = ids.ptr;
        try self.ioctl(abi.SNDRV_CTL_IOCTL_ELEM_LIST, &list_req);
        var elements: std.ArrayList(Element) = .empty;
        for (ids[0..list_req.used]) |id| {
            var info: abi.snd_ctl_elem_info = .{ .id = id };
            self.ioctl(abi.SNDRV_CTL_IOCTL_ELEM_INFO, &info) catch continue;
            var elem: Element = .{
                .numid = info.id.numid,
                .iface = info.id.iface,
                .device = info.id.device,
                .kind = info.type,
                .count = info.count,
                .name = try allocator.dupe(u8, std.mem.sliceTo(&info.id.name, 0)),
            };
            const min: i64, const max: i64 = switch (info.type) {
                abi.SNDRV_CTL_ELEM_TYPE_INTEGER => .{ info.value.integer.min, info.value.integer.max },
                abi.SNDRV_CTL_ELEM_TYPE_INTEGER64 => .{ info.value.integer64.min, info.value.integer64.max },
                else => .{ 0, 0 },
            };
            elem.unity = max;
            // An integer volume may carry its dB scale.
            if (max > min and info.access & abi.SNDRV_CTL_ELEM_ACCESS_TLV_READ != 0) {
                var tlv: [64]u32 = @splat(0);
                tlv[0] = info.id.numid;
                tlv[1] = (tlv.len - 2) * @sizeOf(u32);
                if (self.ioctl(abi.SNDRV_CTL_IOCTL_TLV_READ, &tlv)) |_| {
                    elem.unity = unityStep(tlv[2..], min, max) orelse max;
                } else |_| {}
            }
            try elements.append(allocator, elem);
        }
        return elements.items;
    }

    fn read(self: *const Control, numid: u32) !abi.snd_ctl_elem_value {
        var value: abi.snd_ctl_elem_value = .{ .id = .{ .numid = numid } };
        try self.ioctl(abi.SNDRV_CTL_IOCTL_ELEM_READ, &value);
        return value;
    }

    pub fn readBool(self: *const Control, numid: u32) !bool {
        return (try self.read(numid)).value.integer[0] != 0;
    }

    pub fn readBytes(self: *const Control, numid: u32, out: []u8) ![]u8 {
        const value = try self.read(numid);
        const n = @min(out.len, value.value.bytes.len);
        @memcpy(out[0..n], value.value.bytes[0..n]);
        return out[0..n];
    }

    /// Writes `values` to the element's channels; channels past the last value
    /// repeat the first.
    pub fn write(self: *const Control, elem: Element, values: []const i64) !void {
        var value: abi.snd_ctl_elem_value = .{ .id = .{ .numid = elem.numid } };
        for (value.value.integer[0..std.math.clamp(elem.count, 1, 128)], 0..) |*slot, i| {
            slot.* = @intCast(if (i < values.len) values[i] else values[0]);
        }
        try self.ioctl(abi.SNDRV_CTL_IOCTL_ELEM_WRITE, &value);
    }
};

// ------------------------------------------------------------------ Card devices and routes

/// A port's availability, valued as PipeWire's SPA_PARAM_AVAILABILITY_*.
pub const Availability = enum(u32) {
    unknown = spa.SPA_PARAM_AVAILABILITY_unknown,
    no = spa.SPA_PARAM_AVAILABILITY_no,
    yes = spa.SPA_PARAM_AVAILABILITY_yes,

    fn rank(self: Availability) u2 {
        return switch (self) {
            .no => 0,
            .unknown => 1,
            .yes => 2,
        };
    }
};

pub const MixerControls = struct {
    /// Master volume/switch shared by analog outputs (optional).
    master_vol: ?Element = null,
    master_sw: ?Element = null,
    /// Route-specific volume/switch (optional).
    vol: ?Element = null,
    sw: ?Element = null,
    /// Secondary amp mute switch (e.g. SoundWire `rt1318-1 DAC Switch`).
    extra_sw: ?Element = null,
    /// The other output's switches, muted while this route is active.
    mute_others: [2]?Element = @splat(null),
};

pub const DeviceSpec = struct {
    /// Its position in the topology's devices.
    id: i32 = 0,
    pcm: PcmInfo,
    /// Names the node, as WirePlumber's profile for this PCM would.
    profile_name: []const u8,
    profile_desc: []const u8,
    hdmi_product: []const u8 = "",
    eld_numid: ?u32 = null,
    /// The index of the route in use, set by the card.
    active_route: ?i32 = null,
};

pub const RouteSpec = struct {
    /// Its position in the topology's routes, and the device whose PCM carries it.
    index: i32 = 0,
    device_id: i32 = 0,
    name: []const u8,
    desc: []const u8,
    priority: i32,
    jack_numid: ?u32 = null,
    available: Availability = .unknown,
    mixer: MixerControls = .{},
    volumes: [2]f32 = .{ 1.0, 1.0 },
    mute: bool = false,
    save: bool = false,
};

/// The item at `index` of a topology list, whose ids and indexes are list
/// positions, or null when out of range.
pub fn at(items: anytype, index: i32) ?@TypeOf(&items[0]) {
    const position = std.math.cast(usize, index) orelse return null;
    return if (position < items.len) &items[position] else null;
}

/// A card's logical devices and their routes, all held in one arena.
pub const Topology = struct {
    arena: std.heap.ArenaAllocator,
    devices: []DeviceSpec = &.{},
    routes: []RouteSpec = &.{},

    /// Reads the card's PCMs and controls, builds its topology, and picks the
    /// route each device starts on from the current jack state.
    pub fn read(gpa: std.mem.Allocator, control: *const Control) !Topology {
        var self: Topology = .{ .arena = .init(gpa) };
        errdefer self.deinit();
        const allocator = self.arena.allocator();
        try self.fill(try control.enumPcms(allocator), try control.enumElements(allocator));
        self.refresh(control);
        for (self.devices) |*dev| dev.active_route = self.bestRoute(dev.id);
        return self;
    }

    /// Builds a topology from PCMs and elements that outlive it, so tests can
    /// run without sound hardware.
    pub fn build(gpa: std.mem.Allocator, pcms: []const PcmInfo, elements: []const Element) !Topology {
        var self: Topology = .{ .arena = .init(gpa) };
        errdefer self.deinit();
        try self.fill(pcms, elements);
        return self;
    }

    pub fn deinit(self: *Topology) void {
        self.arena.deinit();
    }

    /// Whether `route` is an output: the direction of its device's PCM.
    pub fn isPlayback(self: *const Topology, route: *const RouteSpec) bool {
        return self.devices[@intCast(route.device_id)].pcm.playback;
    }

    /// Yes when any of the device's routes is plugged, else unknown when any
    /// may be or it has none, else no.
    pub fn deviceAvailability(self: *const Topology, dev_id: i32) Availability {
        const route = at(self.routes, self.bestRoute(dev_id) orelse return .unknown).?;
        return route.available;
    }

    /// The device's highest-priority plugged route, else one that may be,
    /// else its highest-priority one.
    pub fn bestRoute(self: *const Topology, dev_id: i32) ?i32 {
        var best: ?i32 = null;
        var best_score: i64 = std.math.minInt(i64);
        for (self.routes) |route| if (route.device_id == dev_id) {
            const score = @as(i64, route.available.rank()) * (1 << 32) + route.priority;
            if (score > best_score) {
                best = route.index;
                best_score = score;
            }
        };
        return best;
    }

    /// Refreshes jack availability and HDMI ELD monitor names from the kernel.
    pub fn refresh(self: *Topology, control: *const Control) void {
        for (self.devices) |*dev| if (dev.eld_numid) |id| {
            var buf: [128]u8 = undefined;
            const product = parseEldMonitorName(control.readBytes(id, &buf) catch continue) orelse "";
            if (!std.mem.eql(u8, product, dev.hdmi_product)) {
                dev.hdmi_product = self.arena.allocator().dupe(u8, product) catch continue;
            }
        };
        for (self.routes) |*route| if (route.jack_numid) |id| {
            route.available = if (control.readBool(id) catch continue) .yes else .no;
        };
    }

    /// Whether `event` can change what `refresh` reads: a value change on a
    /// tracked jack or ELD element, or any change to an element's info or TLV,
    /// or to the element set. Volume and switch value changes (ours or
    /// alsamixer's) change nothing this module reports.
    pub fn changedBy(self: *const Topology, event: abi.snd_ctl_event) bool {
        if (event.type != abi.SNDRV_CTL_EVENT_ELEM) return true;
        if (event.data.elem.mask & ~abi.SNDRV_CTL_EVENT_MASK_VALUE != 0) return true;
        const id = event.data.elem.id.numid;
        for (self.devices) |dev| if (dev.eld_numid == id) return true;
        for (self.routes) |route| if (route.jack_numid == id) return true;
        return false;
    }

    fn fill(self: *Topology, pcms: []const PcmInfo, elements: []const Element) !void {
        var b: Builder = .{ .allocator = self.arena.allocator(), .elements = elements };
        const mixer = abi.SNDRV_CTL_ELEM_IFACE_MIXER;
        const card = abi.SNDRV_CTL_ELEM_IFACE_CARD;
        const boolean = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN;

        // SOF / SoundWire cards expose speakers and headphones (and internal DMIC
        // and headset mic) as separate PCMs rather than routes on one HDA PCM.
        var first_out: ?PcmInfo = null;
        var speaker_pcm: ?PcmInfo = null;
        var jack_out_pcm: ?PcmInfo = null;
        var first_in: ?PcmInfo = null;
        var dmic_pcm: ?PcmInfo = null;
        var jack_in_pcm: ?PcmInfo = null;
        for (pcms) |pcm| {
            if (classify(pcm) != .analog) continue;
            if (pcm.playback) {
                if (first_out == null) first_out = pcm;
                if (speaker_pcm == null and matches(pcm, &.{"speaker"})) speaker_pcm = pcm;
                if (jack_out_pcm == null and matches(pcm, &.{ "jack", "headphone", "headset" })) jack_out_pcm = pcm;
            } else {
                if (first_in == null) first_in = pcm;
                if (dmic_pcm == null and matches(pcm, &.{ "dmic", "internal" })) dmic_pcm = pcm;
                if (jack_in_pcm == null and matches(pcm, &.{ "jack", "headset" })) jack_in_pcm = pcm;
            }
        }

        const master_vol = b.find(mixer, &.{"Master Playback Volume"});
        const master_sw = b.find(mixer, &.{"Master Playback Switch"});
        const speaker_vol = b.find(mixer, &.{ "Speaker Playback Volume", "Pre Mixer Speaker Playback Volume", "Post Mixer Speaker Playback Volume", "PCM Playback Volume" });
        // Only a speaker-specific switch may be muted for the headphones: the PCM
        // fallback feeds every output, so it serves as the speaker route's own switch.
        const speaker_only_sw = b.find(mixer, &.{ "Speaker Playback Switch", "Speaker Switch" });
        const speaker_sw = speaker_only_sw orelse b.find(mixer, &.{"PCM Playback Switch"});
        const dac_sw = b.findSuffix(mixer, boolean, " DAC Switch", &.{});
        const hp_vol = b.find(mixer, &.{ "Headphone Playback Volume", "Headset Playback Volume", "Pre Mixer Jack Out Playback Volume", "Post Mixer Jack Out Playback Volume" });
        const hp_sw = b.find(mixer, &.{ "Headphone Playback Switch", "Headset Playback Switch", "Headphone Switch" });
        const hp_jack = b.find(card, &.{ "Headphone Jack", "Front Headphone Jack", "Headphone Mic Jack" });

        var speaker: RouteSpec = .{
            .name = "analog-output-speaker",
            .desc = "Speakers",
            .priority = 100,
            .mixer = .{ .master_vol = master_vol, .master_sw = master_sw, .vol = speaker_vol, .sw = speaker_sw, .extra_sw = dac_sw },
        };
        var headphones: RouteSpec = .{
            .name = "analog-output-headphones",
            .desc = "Headphones",
            .priority = 99,
            .jack_numid = elemId(hp_jack),
            .mixer = .{ .master_vol = master_vol, .master_sw = master_sw, .vol = hp_vol, .sw = hp_sw },
        };
        if (distinct(speaker_pcm, jack_out_pcm)) {
            // Each on its own PCM, and so its own node: they do not mute each other.
            try b.device(.{ .pcm = speaker_pcm.?, .profile_name = "analog-speaker", .profile_desc = "Speaker" }, &.{speaker});
            try b.device(.{ .pcm = jack_out_pcm.?, .profile_name = "analog-headphones", .profile_desc = "Headphones" }, &.{headphones});
        } else if (first_out) |pcm| {
            const analog: DeviceSpec = .{ .pcm = pcm, .profile_name = "analog-stereo", .profile_desc = "Analog Stereo" };
            if (hp_jack != null) {
                // Routes on one PCM: each mutes the other's switches.
                speaker.mixer.mute_others = .{ hp_sw, null };
                headphones.mixer.mute_others = .{ speaker_only_sw, dac_sw };
                try b.device(analog, &.{ speaker, headphones });
            } else {
                speaker.name = "analog-output";
                speaker.desc = "Analog Output";
                speaker.mixer.vol = speaker_vol orelse hp_vol;
                speaker.mixer.sw = speaker_sw orelse hp_sw;
                try b.device(analog, &.{speaker});
            }
        }

        if (distinct(dmic_pcm, jack_in_pcm)) {
            const dmic_vol = b.find(mixer, &.{ "Dmic0 Capture Volume", "Internal Mic Capture Volume", "Digital Capture Volume", "Capture Volume", "Mic Capture Volume" });
            const dmic_sw = b.find(mixer, &.{ "Dmic0 Capture Switch", "Internal Mic Capture Switch", "Capture Switch", "Mic Capture Switch" });
            try b.device(.{ .pcm = dmic_pcm.?, .profile_name = "analog-mic", .profile_desc = "Microphone" }, &.{.{
                .name = "analog-input-mic",
                .desc = "Microphone",
                .priority = 87,
                .mixer = .{ .vol = dmic_vol, .sw = dmic_sw },
            }});
            const hs_sw = b.find(mixer, &.{ "Headset Mic Capture Switch", "Headset Mic Switch", "Mic Capture Switch", "Capture Switch" });
            try b.device(.{ .pcm = jack_in_pcm.?, .profile_name = "analog-headset-mic", .profile_desc = "Headset Microphone" }, &.{.{
                .name = "analog-input-headset-mic",
                .desc = "Headset Microphone",
                .priority = 88,
                .jack_numid = elemId(b.find(card, &.{ "Headset Mic Jack", "Mic Jack", "Front Mic Jack", "Rear Mic Jack" })),
                .mixer = .{
                    .vol = b.find(mixer, &.{ "Headset Mic Capture Volume", "Mic Capture Volume", "Capture Volume" }) orelse
                        b.findSuffix(mixer, abi.SNDRV_CTL_ELEM_TYPE_INTEGER, " Capture Volume", &.{dmic_vol}),
                    .sw = hs_sw,
                    .extra_sw = b.findSuffix(mixer, boolean, " Capture Switch", &.{ dmic_sw, hs_sw }),
                },
            }});
        } else if (first_in) |pcm| {
            // The one capture route covers a built-in mic too, so a mic jack only
            // gates it on cards without one: a headset jack, or any jack beside an
            // "Internal Mic" control, would mark the built-in mic unplugged.
            const has_internal_mic = for (elements) |e| {
                if (std.mem.startsWith(u8, e.name, "Internal Mic")) break true;
            } else false;
            try b.device(.{ .pcm = pcm, .profile_name = "analog-stereo", .profile_desc = "Analog Stereo" }, &.{.{
                .name = "analog-input-mic",
                .desc = "Microphone",
                .priority = 87,
                .jack_numid = if (has_internal_mic) null else elemId(b.find(card, &.{ "Mic Jack", "Front Mic Jack", "Rear Mic Jack" })),
                .mixer = .{
                    .vol = b.find(mixer, &.{ "Capture Volume", "Mic Capture Volume", "Digital Capture Volume" }),
                    .sw = b.find(mixer, &.{ "Capture Switch", "Mic Capture Switch" }),
                },
            }});
        }

        var hdmi: usize = 0;
        for (pcms) |pcm| if (pcm.playback and classify(pcm) == .hdmi) {
            defer hdmi += 1;
            const allocator = b.allocator;
            try b.device(.{
                .pcm = pcm,
                .profile_name = if (hdmi == 0) "hdmi-stereo" else try std.fmt.allocPrint(allocator, "hdmi-stereo-extra{d}", .{hdmi}),
                .profile_desc = if (hdmi == 0) "Digital Stereo (HDMI)" else try std.fmt.allocPrint(allocator, "Digital Stereo (HDMI {d})", .{hdmi + 1}),
                .eld_numid = b.findNumid(abi.SNDRV_CTL_ELEM_TYPE_BYTES, "ELD", pcm.device),
            }, &.{.{
                .name = try std.fmt.allocPrint(allocator, "hdmi-output-{d}", .{hdmi}),
                .desc = "HDMI / DisplayPort",
                .priority = 59 - @as(i32, @intCast(hdmi)),
                .jack_numid = b.findNumid(boolean, try std.fmt.allocPrint(allocator, "HDMI/DP,pcm={d} Jack", .{pcm.device}), null),
            }});
        };

        self.devices = b.devices.items;
        self.routes = b.routes.items;
    }
};

fn classify(pcm: PcmInfo) enum { analog, hdmi, ignore } {
    if (matches(pcm, &.{ "deepbuffer", "deep buffer" })) return .ignore;
    if (matches(pcm, &.{ "hdmi", "displayport" })) return .hdmi;
    if (matches(pcm, &.{ "digital", "iec958", "spdif" })) return .ignore;
    return .analog;
}

fn matches(pcm: PcmInfo, words: []const []const u8) bool {
    for (words) |word| {
        if (std.ascii.findIgnoreCase(pcm.id, word) != null or std.ascii.findIgnoreCase(pcm.name, word) != null) return true;
    }
    return false;
}

/// Whether both PCMs exist and are different devices.
fn distinct(first: ?PcmInfo, second: ?PcmInfo) bool {
    return first != null and second != null and first.?.device != second.?.device;
}

fn elemId(elem: ?Element) ?u32 {
    return if (elem) |e| e.numid else null;
}

/// Appends a topology's lists; ids and indexes are list positions.
const Builder = struct {
    allocator: std.mem.Allocator,
    elements: []const Element,
    devices: std.ArrayList(DeviceSpec) = .empty,
    routes: std.ArrayList(RouteSpec) = .empty,

    /// The first of `names`, in order, that the card has on `iface`.
    fn find(self: *const Builder, iface: c_int, names: []const []const u8) ?Element {
        for (names) |name| for (self.elements) |e| {
            if (e.iface == iface and std.mem.eql(u8, e.name, name)) return e;
        };
        return null;
    }

    /// The first element of `kind` on `iface` whose name ends in `suffix`,
    /// other than those in `skip`.
    fn findSuffix(self: *const Builder, iface: c_int, kind: c_int, suffix: []const u8, skip: []const ?Element) ?Element {
        next: for (self.elements) |e| {
            if (e.iface != iface or e.kind != kind or !std.mem.endsWith(u8, e.name, suffix)) continue;
            for (skip) |other| if (elemId(other) == e.numid) continue :next;
            return e;
        }
        return null;
    }

    /// The numid of the element of `kind` named `name`, on PCM device
    /// `pcm_device` when one is given.
    fn findNumid(self: *const Builder, kind: c_int, name: []const u8, pcm_device: ?u32) ?u32 {
        for (self.elements) |e| {
            if (e.kind != kind or !std.mem.eql(u8, e.name, name)) continue;
            if (pcm_device) |wanted| if (e.iface != abi.SNDRV_CTL_ELEM_IFACE_PCM or e.device != wanted) continue;
            return e.numid;
        }
        return null;
    }

    /// Appends a device and its routes. A route with a jack starts unplugged
    /// until the jack is read.
    fn device(self: *Builder, spec: DeviceSpec, routes: []const RouteSpec) !void {
        var dev = spec;
        dev.id = @intCast(self.devices.items.len);
        try self.devices.append(self.allocator, dev);
        for (routes) |spec_route| {
            var route = spec_route;
            route.index = @intCast(self.routes.items.len);
            route.device_id = dev.id;
            if (route.jack_numid != null) route.available = .no;
            try self.routes.append(self.allocator, route);
        }
    }
};

// ------------------------------------------------------------------ Hardware mixer

/// Two channel levels from `values`: a single value covers both channels, and
/// none gives `fallback`.
pub fn stereo(values: []align(1) const f32, fallback: f32) [2]f32 {
    return switch (values.len) {
        0 => .{ fallback, fallback },
        1 => .{ values[0], values[0] },
        else => .{ values[0], values[1] },
    };
}

/// Sets the route's hardware switches, on unless muted and the other
/// output's off, and its volumes to 0 dB: the PipeWire node carries the
/// volume, and the mute too, for hardware without a switch (like HDMI).
pub fn applyMixer(control: *const Control, route: *const RouteSpec, mute: bool) void {
    const m = route.mixer;
    for (m.mute_others) |other| if (other) |sw| control.write(sw, &.{0}) catch {};
    for ([_]?Element{ m.master_sw, m.sw, m.extra_sw }) |elem| if (elem) |sw| {
        control.write(sw, &.{@intFromBool(!mute)}) catch {};
    };
    for ([_]?Element{ m.master_vol, m.vol }) |elem| if (elem) |vol| control.write(vol, &.{vol.unity}) catch {};
}

// ------------------------------------------------------------------ Tests

const testing = std.testing;
const mixer_iface = abi.SNDRV_CTL_ELEM_IFACE_MIXER;
const card_iface = abi.SNDRV_CTL_ELEM_IFACE_CARD;
const switch_kind = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN;
const volume_kind = abi.SNDRV_CTL_ELEM_TYPE_INTEGER;

fn el(id: u32, iface: c_int, kind: c_int, name: []const u8) Element {
    return .{ .numid = id, .iface = iface, .kind = kind, .count = 2, .unity = 64, .name = name };
}

fn db(cb: i32) u32 {
    return @bitCast(cb);
}

test "the 0 dB step of TLV dB scales, and ELD monitor names" {
    const scale = abi.SNDRV_CTL_TLVT_DB_SCALE;
    // -64..0 dB: the top step. -17.25..+30 dB, as Realtek capture volumes: step 23.
    try testing.expectEqual(@as(?i64, 64), unityStep(&.{ scale, 8, db(-6400), 100 | abi.SNDRV_CTL_TLVD_DB_SCALE_MUTE }, 0, 64));
    try testing.expectEqual(@as(?i64, 23), unityStep(&.{ scale, 8, db(-1725), 75 }, 0, 63));
    try testing.expectEqual(@as(?i64, 32), unityStep(&.{ abi.SNDRV_CTL_TLVT_DB_MINMAX, 8, db(-1200), db(1200) }, 0, 64));
    try testing.expectEqual(@as(?i64, null), unityStep(&.{ scale, 8 }, 0, 64));
    // The kernel's TLV fills only the front of the read buffer, as on SOF cards.
    var buffer: [62]u32 = @splat(0);
    buffer[0..4].* = .{ scale, 8, db(-9000), 200 | abi.SNDRV_CTL_TLVD_DB_SCALE_MUTE };
    try testing.expectEqual(@as(?i64, 45), unityStep(&buffer, 0, 45));
    // A range: a mute step, then -63..0 dB.
    try testing.expectEqual(@as(?i64, 64), unityStep(&.{
        abi.SNDRV_CTL_TLVT_DB_RANGE, 48,
        0,                           0,
        scale,                       8,
        db(-9999999),                abi.SNDRV_CTL_TLVD_DB_SCALE_MUTE,
        1,                           64,
        scale,                       8,
        db(-6300),                   100,
    }, 0, 64));
    // A range with 0 dB in its first part, -30..+10 dB, then up to +20 dB.
    try testing.expectEqual(@as(?i64, 30), unityStep(&.{
        abi.SNDRV_CTL_TLVT_DB_RANGE, 48,
        0,                           40,
        scale,                       8,
        db(-3000),                   100,
        41,                          50,
        scale,                       8,
        db(1100),                    100,
    }, 0, 50));

    var eld: [32]u8 = @splat(0);
    eld[4] = 9;
    @memcpy(eld[20..29], "PHL 273V7");
    try testing.expectEqualStrings("PHL 273V7", parseEldMonitorName(&eld).?);
    try testing.expect(parseEldMonitorName(eld[0..19]) == null);
}

test "an HDA card gets speaker and headphone routes on one PCM, its mic and HDMI" {
    const pcms = [_]PcmInfo{
        .{ .device = 0, .playback = true, .name = "ALC256 Analog" },
        .{ .device = 0, .playback = false, .name = "ALC256 Analog" },
        .{ .device = 1, .playback = true, .name = "ALC256 Digital" },
        .{ .device = 3, .playback = true, .name = "HDMI 0" },
    };
    const elems = [_]Element{
        el(1, mixer_iface, switch_kind, "PCM Playback Switch"),
        el(2, mixer_iface, switch_kind, "Headphone Playback Switch"),
        el(3, mixer_iface, switch_kind, "rt1318-1 DAC Switch"),
        el(4, card_iface, switch_kind, "Headphone Jack"),
        el(5, card_iface, switch_kind, "Mic Jack"),
        el(6, card_iface, switch_kind, "Internal Mic Phantom Jack"),
        el(7, card_iface, switch_kind, "HDMI/DP,pcm=3 Jack"),
    };
    var topo = try Topology.build(testing.allocator, &pcms, &elems);
    defer topo.deinit();

    // Analog out, analog in and HDMI; the S/PDIF PCM is skipped.
    try testing.expectEqual(@as(usize, 3), topo.devices.len);
    const speaker, const headphones, const mic, const hdmi = topo.routes[0..4].*;
    try testing.expectEqualStrings("analog-output-speaker", speaker.name);
    try testing.expectEqual(@as(u32, 1), speaker.mixer.sw.?.numid);
    try testing.expectEqual(@as(u32, 3), speaker.mixer.extra_sw.?.numid);
    // The headphones mute the amp, but never the PCM switch that feeds them too.
    try testing.expectEqual(@as(?u32, 4), headphones.jack_numid);
    try testing.expectEqual([2]?Element{ null, elems[2] }, headphones.mixer.mute_others);
    try testing.expectEqual(@as(?i32, 0), topo.bestRoute(0));
    topo.routes[1].available = .yes;
    try testing.expectEqual(@as(?i32, 1), topo.bestRoute(0));
    // Beside an internal mic, the mic jack does not gate the mic.
    try testing.expect(mic.jack_numid == null);
    try testing.expectEqual(Availability.unknown, topo.deviceAvailability(mic.device_id));
    try testing.expectEqualStrings("hdmi-stereo", topo.devices[2].profile_name);
    try testing.expectEqual(@as(?u32, 7), hdmi.jack_numid);
    try testing.expectEqual(Availability.no, topo.deviceAvailability(2));

    // Only the value of a jack, or an element's info or the element set, needs a refresh.
    var event: abi.snd_ctl_event = .{ .data = .{ .elem = .{ .mask = abi.SNDRV_CTL_EVENT_MASK_VALUE, .id = .{ .numid = 4 } } } };
    try testing.expect(topo.changedBy(event));
    event.data.elem.id.numid = 1;
    try testing.expect(!topo.changedBy(event));
    event.data.elem.mask = ~@as(u32, 0);
    try testing.expect(topo.changedBy(event));
}

test "a mic jack gates the mic of a card without an internal one" {
    const pcms = [_]PcmInfo{.{ .device = 0, .playback = false, .name = "USB Audio" }};
    const elems = [_]Element{el(1, card_iface, switch_kind, "Mic Jack")};
    var topo = try Topology.build(testing.allocator, &pcms, &elems);
    defer topo.deinit();
    try testing.expectEqual(@as(?u32, 1), topo.routes[0].jack_numid);
    try testing.expectEqual(Availability.no, topo.deviceAvailability(0));
}

test "split SOF SoundWire PCMs become separate speaker, headphone and mic devices" {
    const pcms = [_]PcmInfo{
        .{ .device = 0, .playback = true, .id = "Jack Out (*)" },
        .{ .device = 1, .playback = false, .id = "Jack In (*)" },
        .{ .device = 2, .playback = true, .id = "Speaker (*)" },
        .{ .device = 10, .playback = false, .id = "DMIC Raw (*)" },
        .{ .device = 31, .playback = true, .id = "Deepbuffer Jack Out (*)" },
    };
    const elems = [_]Element{
        el(2, mixer_iface, switch_kind, "rt713 FU0F Capture Switch"),
        el(3, mixer_iface, volume_kind, "rt713 FU0F Capture Volume"),
        el(7, mixer_iface, switch_kind, "Headphone Switch"),
        el(8, mixer_iface, switch_kind, "Headset Mic Switch"),
        el(9, card_iface, switch_kind, "Headphone Jack"),
        el(10, card_iface, switch_kind, "Headset Mic Jack"),
        el(11, mixer_iface, switch_kind, "Speaker Switch"),
        el(34, mixer_iface, volume_kind, "Pre Mixer Jack Out Playback Volume"),
        el(38, mixer_iface, volume_kind, "Pre Mixer Speaker Playback Volume"),
        el(50, mixer_iface, volume_kind, "Dmic0 Capture Volume"),
        el(51, mixer_iface, switch_kind, "Dmic0 Capture Switch"),
        el(52, mixer_iface, switch_kind, "rt1318-1 DAC Switch"),
    };
    var topo = try Topology.build(testing.allocator, &pcms, &elems);
    defer topo.deinit();

    // One device per PCM, deep-buffer skipped: speaker, headphones, DMIC, headset mic.
    try testing.expectEqual(@as(usize, 4), topo.devices.len);
    for (topo.devices, [_]u32{ 2, 0, 10, 1 }) |dev, pcm| try testing.expectEqual(pcm, dev.pcm.device);
    const speaker, const headphones, const dmic, const headset = topo.routes[0..4].*;
    // Neither output mutes the other.
    try testing.expectEqual([3]?u32{ 38, 11, 52 }, [3]?u32{ elemId(speaker.mixer.vol), elemId(speaker.mixer.sw), elemId(speaker.mixer.extra_sw) });
    try testing.expectEqual([2]?Element{ null, null }, speaker.mixer.mute_others);
    try testing.expectEqual([3]?u32{ 34, 7, 9 }, [3]?u32{ elemId(headphones.mixer.vol), elemId(headphones.mixer.sw), headphones.jack_numid });
    try testing.expectEqual([2]?u32{ 50, 51 }, [2]?u32{ elemId(dmic.mixer.vol), elemId(dmic.mixer.sw) });
    try testing.expectEqual([4]?u32{ 3, 8, 2, 10 }, [4]?u32{ elemId(headset.mixer.vol), elemId(headset.mixer.sw), elemId(headset.mixer.extra_sw), headset.jack_numid });
    try testing.expectEqual(Availability.unknown, topo.deviceAvailability(0));
    try testing.expectEqual(Availability.no, topo.deviceAvailability(1));
    try testing.expectEqual(Availability.no, topo.deviceAvailability(3));
}
