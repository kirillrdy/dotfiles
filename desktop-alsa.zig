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
    pub const SNDRV_CTL_TLVD_DB_GAIN_MUTE: i32 = -9999999;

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

    pub const ALSA_ELEM_VALUE_SIZE = @sizeOf(ElemValue);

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
    pub const SNDRV_CTL_IOCTL_SUBSCRIBE_EVENTS = linux.IOCTL.IOWR('U', 0x16, c_int);
    pub const SNDRV_CTL_IOCTL_TLV_READ = linux.IOCTL.IOWR('U', 0x1a, snd_ctl_tlv);
    pub const SNDRV_CTL_IOCTL_PCM_NEXT_DEVICE = linux.IOCTL.IOR('U', 0x30, c_int);
    pub const SNDRV_CTL_IOCTL_PCM_INFO = linux.IOCTL.IOWR('U', 0x31, snd_pcm_info);
};

const ElemValue = extern struct {
    id: abi.snd_ctl_elem_id = .{},
    indirect: u32 = 0,
    value: extern union {
        integer: [128]c_long,
        integer64: [64]i64,
        enumerated: [128]u32,
        bytes: [512]u8,
    } = .{ .integer = @splat(0) },
    reserved: [128]u8 = @splat(0),
};
const ioctl_elem_read = linux.IOCTL.IOWR('U', 0x12, ElemValue);
const ioctl_elem_write = linux.IOCTL.IOWR('U', 0x13, ElemValue);

// ------------------------------------------------------------------ TLV & dB conversion

/// Hardware volume range in centibels (0.01 dB units), parsed from ALSA TLV.
pub const DbRange = struct {
    min_cb: i32,
    max_cb: i32,
    mute_at_min: bool = false,
};

/// Parses an ALSA TLV word buffer into a dB range if one is present.
pub fn parseTlvDb(words: []const u32, raw_min: i64, raw_max: i64) ?DbRange {
    if (words.len < 2) return null;
    const kind = words[0];
    const byte_len = words[1];
    const word_len = byte_len / 4;
    if (2 + word_len > words.len) return null;
    const body = words[2 .. 2 + word_len];
    switch (kind) {
        abi.SNDRV_CTL_TLVT_DB_SCALE => {
            if (body.len < 2) return null;
            const min_cb: i32 = @bitCast(body[0]);
            const step_word = body[1];
            const step_cb: i64 = @intCast(step_word & abi.SNDRV_CTL_TLVD_DB_SCALE_MASK);
            const mute = (step_word & abi.SNDRV_CTL_TLVD_DB_SCALE_MUTE) != 0;
            const span = @max(raw_max -| raw_min, 0);
            const max_cb_wide = @as(i64, min_cb) +| (span *| step_cb);
            const max_cb: i32 = @intCast(std.math.clamp(max_cb_wide, std.math.minInt(i32), std.math.maxInt(i32)));
            return .{ .min_cb = min_cb, .max_cb = max_cb, .mute_at_min = mute };
        },
        abi.SNDRV_CTL_TLVT_DB_MINMAX, abi.SNDRV_CTL_TLVT_DB_MINMAX_MUTE, abi.SNDRV_CTL_TLVT_DB_LINEAR => {
            if (body.len < 2) return null;
            return .{
                .min_cb = @bitCast(body[0]),
                .max_cb = @bitCast(body[1]),
                .mute_at_min = kind == abi.SNDRV_CTL_TLVT_DB_MINMAX_MUTE,
            };
        },
        abi.SNDRV_CTL_TLVT_CONTAINER => {
            var offset: usize = 0;
            while (offset + 2 <= body.len) {
                const sub_words: usize = (@as(usize, body[offset + 1]) + 3) / 4;
                if (offset + 2 + sub_words > body.len) break;
                if (parseTlvDb(body[offset .. offset + 2 + sub_words], raw_min, raw_max)) |range| return range;
                offset += 2 + sub_words;
            }
            return null;
        },
        abi.SNDRV_CTL_TLVT_DB_RANGE => {
            var best_min: ?i32 = null;
            var best_max: ?i32 = null;
            var mute = false;
            var offset: usize = 0;
            while (offset + 4 <= body.len) {
                const sub_min: i64 = @intCast(@as(i32, @bitCast(body[offset])));
                const sub_max: i64 = @intCast(@as(i32, @bitCast(body[offset + 1])));
                const sub_words: usize = (@as(usize, body[offset + 3]) + 3) / 4;
                if (offset + 4 + sub_words > body.len) break;
                if (parseTlvDb(body[offset + 2 .. offset + 4 + sub_words], sub_min, sub_max)) |range| {
                    if (range.min_cb <= abi.SNDRV_CTL_TLVD_DB_GAIN_MUTE) {
                        // A sub-range at SNDRV_CTL_TLVD_DB_GAIN_MUTE only marks its raw
                        // values as mute; folding -99999.99 dB into the minimum would
                        // push every audible level to the top of the raw range.
                        mute = true;
                    } else {
                        if (best_min == null or range.min_cb < best_min.?) {
                            best_min = range.min_cb;
                            mute = mute or range.mute_at_min;
                        }
                        if (best_max == null or range.max_cb > best_max.?) best_max = range.max_cb;
                    }
                }
                offset += 4 + sub_words;
            }
            if (best_min != null and best_max != null) {
                return .{ .min_cb = best_min.?, .max_cb = best_max.?, .mute_at_min = mute };
            }
            return null;
        },
        else => return null,
    }
}

/// Converts a PipeWire linear amplitude gain (0..1+) into an ALSA integer
/// control value and a software residual multiplier (around 1.0 when hardware
/// covers the requested level).
pub fn linearToRaw(linear: f32, raw_min: i64, raw_max: i64, db: ?DbRange) struct { raw: i64, soft: f32 } {
    if (linear <= 0.00001) return .{ .raw = raw_min, .soft = 0.0 };
    if (raw_max <= raw_min) return .{ .raw = raw_min, .soft = linear };
    if (db) |range| {
        if (range.max_cb > range.min_cb) {
            const target_db: f64 = 20.0 * std.math.log10(@as(f64, linear));
            const target_cb: f64 = target_db * 100.0;
            const clamped_cb = std.math.clamp(target_cb, @as(f64, @floatFromInt(range.min_cb)), @as(f64, @floatFromInt(range.max_cb)));
            const frac = (clamped_cb - @as(f64, @floatFromInt(range.min_cb))) / @as(f64, @floatFromInt(range.max_cb - range.min_cb));
            const span: f64 = @floatFromInt(raw_max - raw_min);
            const raw: i64 = raw_min + @as(i64, @intFromFloat(@round(frac * span)));
            const actual_frac: f64 = @as(f64, @floatFromInt(raw - raw_min)) / span;
            const actual_db: f64 = (@as(f64, @floatFromInt(range.min_cb)) + actual_frac * @as(f64, @floatFromInt(range.max_cb - range.min_cb))) / 100.0;
            const hw_gain: f64 = std.math.pow(f64, 10.0, actual_db / 20.0);
            const soft: f32 = if (hw_gain > 1e-6) @floatCast(@min(@as(f64, linear) / hw_gain, 1.0)) else linear;
            return .{ .raw = std.math.clamp(raw, raw_min, raw_max), .soft = if (@abs(soft - 1.0) < 0.005) 1.0 else soft };
        }
    }
    // No dB metadata: map cubic UI scale linearly across the hardware range.
    const ui = std.math.clamp(std.math.cbrt(@as(f64, linear)), 0.0, 1.0);
    const span: f64 = @floatFromInt(raw_max - raw_min);
    const raw: i64 = raw_min + @as(i64, @intFromFloat(@round(ui * span)));
    return .{ .raw = std.math.clamp(raw, raw_min, raw_max), .soft = 1.0 };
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

/// Text kept in a fixed buffer; longer text is truncated.
pub fn Text(comptime capacity: usize) type {
    return struct {
        buf: [capacity]u8 = @splat(0),
        len: usize = 0,

        pub fn init(text: []const u8) @This() {
            var self: @This() = .{};
            self.set(text);
            return self;
        }
        pub fn set(self: *@This(), text: []const u8) void {
            self.len = @min(capacity, text.len);
            @memcpy(self.buf[0..self.len], text[0..self.len]);
        }
        pub fn slice(self: *const @This()) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

pub const PcmInfo = struct {
    device: u32,
    playback: bool,
    id: Text(64) = .{},
    name: Text(80) = .{},
};

pub const Element = struct {
    numid: u32,
    iface: c_int,
    device: u32,
    kind: c_int,
    count: u32,
    min: i64 = 0,
    max: i64 = 0,
    db: ?DbRange = null,
    name: Text(44) = .{},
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

    fn ioctl(self: *const Control, req: u32, arg: usize) !void {
        const rc = linux.ioctl(self.fd, req, arg);
        if (linux.errno(rc) != .SUCCESS) return error.IoctlFailed;
    }

    pub fn cardInfo(self: *const Control) !abi.snd_ctl_card_info {
        var info: abi.snd_ctl_card_info = .{};
        try self.ioctl(abi.SNDRV_CTL_IOCTL_CARD_INFO, @intFromPtr(&info));
        return info;
    }

    pub fn subscribeEvents(self: *const Control, enable: bool) !void {
        var value: c_int = if (enable) 1 else 0;
        try self.ioctl(abi.SNDRV_CTL_IOCTL_SUBSCRIBE_EVENTS, @intFromPtr(&value));
    }

    pub fn enumPcms(self: *const Control, a: std.mem.Allocator) ![]PcmInfo {
        var list: std.ArrayList(PcmInfo) = .empty;
        errdefer list.deinit(a);
        var dev: c_int = -1;
        while (true) {
            self.ioctl(abi.SNDRV_CTL_IOCTL_PCM_NEXT_DEVICE, @intFromPtr(&dev)) catch break;
            if (dev < 0) break;
            for ([_]c_int{ abi.SNDRV_PCM_STREAM_PLAYBACK, abi.SNDRV_PCM_STREAM_CAPTURE }) |stream| {
                var info: abi.snd_pcm_info = .{ .device = @intCast(dev), .subdevice = 0, .stream = stream };
                self.ioctl(abi.SNDRV_CTL_IOCTL_PCM_INFO, @intFromPtr(&info)) catch continue;
                try list.append(a, .{
                    .device = @intCast(dev),
                    .playback = stream == abi.SNDRV_PCM_STREAM_PLAYBACK,
                    .id = .init(std.mem.sliceTo(&info.id, 0)),
                    .name = .init(std.mem.sliceTo(&info.name, 0)),
                });
            }
        }
        return list.toOwnedSlice(a);
    }

    pub fn enumElements(self: *const Control, a: std.mem.Allocator) ![]Element {
        var list_req: abi.snd_ctl_elem_list = .{};
        try self.ioctl(abi.SNDRV_CTL_IOCTL_ELEM_LIST, @intFromPtr(&list_req));
        if (list_req.count == 0) return &.{};
        const ids = try a.alloc(abi.snd_ctl_elem_id, list_req.count);
        defer a.free(ids);
        @memset(std.mem.sliceAsBytes(ids), 0);
        list_req.offset = 0;
        list_req.space = list_req.count;
        list_req.pids = ids.ptr;
        try self.ioctl(abi.SNDRV_CTL_IOCTL_ELEM_LIST, @intFromPtr(&list_req));
        var elements: std.ArrayList(Element) = .empty;
        errdefer elements.deinit(a);
        for (ids[0..list_req.used]) |id| {
            var info: abi.snd_ctl_elem_info = .{ .id = id };
            self.ioctl(abi.SNDRV_CTL_IOCTL_ELEM_INFO, @intFromPtr(&info)) catch continue;
            var elem: Element = .{
                .numid = info.id.numid,
                .iface = info.id.iface,
                .device = info.id.device,
                .kind = info.type,
                .count = info.count,
                .name = .init(std.mem.sliceTo(&info.id.name, 0)),
            };
            if (info.type == abi.SNDRV_CTL_ELEM_TYPE_INTEGER) {
                elem.min = info.value.integer.min;
                elem.max = info.value.integer.max;
            } else if (info.type == abi.SNDRV_CTL_ELEM_TYPE_INTEGER64) {
                elem.min = info.value.integer64.min;
                elem.max = info.value.integer64.max;
            }
            if (info.access & abi.SNDRV_CTL_ELEM_ACCESS_TLV_READ != 0 and
                (info.type == abi.SNDRV_CTL_ELEM_TYPE_INTEGER or info.type == abi.SNDRV_CTL_ELEM_TYPE_INTEGER64))
            {
                var tlv_buf: [64]u32 = @splat(0);
                tlv_buf[0] = info.id.numid;
                tlv_buf[1] = (tlv_buf.len - 2) * @sizeOf(u32);
                if (self.ioctl(abi.SNDRV_CTL_IOCTL_TLV_READ, @intFromPtr(&tlv_buf))) |_| {
                    const words: usize = @min(@as(usize, tlv_buf[1] / 4), tlv_buf.len - 2);
                    elem.db = parseTlvDb(tlv_buf[2 .. 2 + words], elem.min, elem.max);
                } else |_| {}
            }
            try elements.append(a, elem);
        }
        return elements.toOwnedSlice(a);
    }

    fn readValue(self: *const Control, numid: u32) !ElemValue {
        var val: ElemValue = .{ .id = .{ .numid = numid } };
        try self.ioctl(ioctl_elem_read, @intFromPtr(&val));
        return val;
    }

    pub fn readBool(self: *const Control, numid: u32) !bool {
        return (try self.readValue(numid)).value.integer[0] != 0;
    }

    pub fn writeBool(self: *const Control, numid: u32, count: u32, on: bool) !void {
        try self.writeInt(numid, count, &.{@intFromBool(on)});
    }

    pub fn writeInt(self: *const Control, numid: u32, count: u32, values: []const i64) !void {
        if (values.len == 0) return;
        var val: ElemValue = .{ .id = .{ .numid = numid } };
        const n = std.math.clamp(count, 1, 128);
        for (0..n) |i| {
            const v = if (i < values.len) values[i] else values[0];
            val.value.integer[i] = @intCast(v);
        }
        try self.ioctl(ioctl_elem_write, @intFromPtr(&val));
    }

    pub fn readBytes(self: *const Control, numid: u32, out: []u8) !usize {
        const val = try self.readValue(numid);
        const n = @min(out.len, val.value.bytes.len);
        @memcpy(out[0..n], val.value.bytes[0..n]);
        return n;
    }
};

// ------------------------------------------------------------------ Card profile & route discovery

pub const PcmKind = enum { analog, hdmi, iec958, ignore };

pub fn classifyPcm(id: []const u8, name: []const u8) PcmKind {
    const kinds = [_]struct { PcmKind, []const []const u8 }{
        .{ .ignore, &.{ "deepbuffer", "deep buffer" } },
        .{ .hdmi, &.{ "hdmi", "displayport" } },
        .{ .iec958, &.{ "digital", "iec958", "spdif" } },
    };
    for (kinds) |entry| for (entry[1]) |word| {
        if (std.ascii.findIgnoreCase(id, word) != null or std.ascii.findIgnoreCase(name, word) != null) return entry[0];
    };
    return .analog;
}

fn pcmMatches(pcm: PcmInfo, words: []const []const u8) bool {
    for (words) |word| {
        if (std.ascii.findIgnoreCase(pcm.id.slice(), word) != null or std.ascii.findIgnoreCase(pcm.name.slice(), word) != null) return true;
    }
    return false;
}

/// A port's availability, valued as PipeWire's SPA_PARAM_AVAILABILITY_*.
pub const Availability = enum(u32) {
    unknown = spa.SPA_PARAM_AVAILABILITY_unknown,
    no = spa.SPA_PARAM_AVAILABILITY_no,
    yes = spa.SPA_PARAM_AVAILABILITY_yes,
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
    /// Other output switches to mute when this route is active (e.g. mute Speaker when Headphones active).
    mute_others: [4]?Element = @splat(null),
};

pub const DeviceSpec = struct {
    /// Assigned by buildTopology: the position in its list.
    id: i32,
    pcm: PcmInfo,
    profile_name: Text(64) = .{},
    profile_desc: Text(96) = .{},
    hdmi_product: Text(32) = .{},
    eld_numid: ?u32 = null,
    jack_numid: ?u32 = null,
    /// The index of the route in use, set by the card.
    active_route: ?i32 = null,
};

pub const RouteSpec = struct {
    /// Assigned by buildTopology: the position in its list, and the device
    /// whose PCM carries the route.
    index: i32 = 0,
    device_id: i32 = 0,
    name: Text(64) = .{},
    desc: Text(96) = .{},
    priority: i32,
    jack_numid: ?u32 = null,
    available: Availability = .unknown,
    mixer: MixerControls = .{},
    volumes: [2]f32 = .{ 1.0, 1.0 },
    mute: bool = false,
    save: bool = false,
};

pub const ProfileSpec = struct {
    index: i32,
    name: Text(96) = .{},
    desc: Text(128) = .{},
    priority: i32,
    /// Logical device ids active under this profile.
    devices: [8]i32 = @splat(-1),
    n_devices: usize = 0,

    pub fn deviceIds(self: *const ProfileSpec) []const i32 {
        return self.devices[0..self.n_devices];
    }
};

/// The item at `index` of a topology list, whose ids and indexes are list
/// positions, or null when out of range.
pub fn at(items: anytype, index: i32) ?@TypeOf(&items[0]) {
    const position = std.math.cast(usize, index) orelse return null;
    return if (position < items.len) &items[position] else null;
}

pub const Topology = struct {
    devices: std.ArrayList(DeviceSpec) = .empty,
    routes: std.ArrayList(RouteSpec) = .empty,
    profiles: std.ArrayList(ProfileSpec) = .empty,

    pub fn deinit(self: *Topology, a: std.mem.Allocator) void {
        self.devices.deinit(a);
        self.routes.deinit(a);
        self.profiles.deinit(a);
    }

    /// Whether `route` is an output: the direction of its device's PCM.
    pub fn isPlayback(self: *const Topology, route: *const RouteSpec) bool {
        return self.devices.items[@intCast(route.device_id)].pcm.playback;
    }
    pub fn profileAvailability(self: *const Topology, profile: *const ProfileSpec) Availability {
        if (profile.n_devices == 0) return .yes;
        var any_yes = false;
        var any_unknown = false;
        for (profile.deviceIds()) |dev_id| {
            const avail = self.deviceAvailability(dev_id);
            if (avail == .yes) any_yes = true else if (avail == .unknown) any_unknown = true;
        }
        if (any_yes) return .yes;
        if (any_unknown) return .unknown;
        return .no;
    }
    pub fn deviceAvailability(self: *const Topology, dev_id: i32) Availability {
        var saw_route = false;
        var any_unknown = false;
        for (self.routes.items) |*route| {
            if (route.device_id != dev_id) continue;
            saw_route = true;
            if (route.available == .yes) return .yes;
            if (route.available == .unknown) any_unknown = true;
        }
        if (!saw_route or any_unknown) return .unknown;
        return .no;
    }
    pub fn bestProfile(self: *const Topology) i32 {
        var best: i32 = 0;
        var best_prio: i32 = -1;
        var fallback: i32 = 0;
        var fallback_prio: i32 = -1;
        for (self.profiles.items) |*profile| {
            if (profile.index == 0) continue;
            const avail = self.profileAvailability(profile);
            if (avail != .no and profile.priority > best_prio) {
                best = profile.index;
                best_prio = profile.priority;
            }
            if (profile.priority > fallback_prio) {
                fallback = profile.index;
                fallback_prio = profile.priority;
            }
        }
        return if (best != 0) best else fallback;
    }
    pub fn bestRouteForDevice(self: *const Topology, dev_id: i32) ?i32 {
        var best: ?i32 = null;
        var best_prio: i32 = std.math.minInt(i32);
        var fallback: ?i32 = null;
        var fallback_prio: i32 = std.math.minInt(i32);
        for (self.routes.items) |*route| {
            if (route.device_id != dev_id) continue;
            if (route.available == .yes and route.priority > best_prio) {
                best = route.index;
                best_prio = route.priority;
            }
            if (route.available != .no and route.priority > fallback_prio) {
                fallback = route.index;
                fallback_prio = route.priority;
            }
        }
        if (best) |id| return id;
        if (fallback) |id| return id;
        for (self.routes.items) |*route| if (route.device_id == dev_id) return route.index;
        return null;
    }
};

/// The first of `names`, in order, that the card has on `iface`.
fn findFirst(elements: []const Element, iface: c_int, names: []const []const u8) ?Element {
    for (names) |name| for (elements) |e| {
        if (e.iface == iface and std.mem.eql(u8, e.name.slice(), name)) return e;
    };
    return null;
}

fn findElemSuffix(elements: []const Element, iface: c_int, kind: c_int, suffix: []const u8) ?Element {
    for (elements) |e| {
        if (e.iface == iface and e.kind == kind and std.mem.endsWith(u8, e.name.slice(), suffix)) return e;
    }
    return null;
}

/// The numid of the element of `kind` named `name`, on PCM device `pcm_device`
/// when one is given.
fn findNumid(elements: []const Element, kind: c_int, name: []const u8, pcm_device: ?u32) ?u32 {
    for (elements) |e| {
        if (e.kind != kind or !std.mem.eql(u8, e.name.slice(), name)) continue;
        if (pcm_device) |device| if (e.iface != abi.SNDRV_CTL_ELEM_IFACE_PCM or e.device != device) continue;
        return e.numid;
    }
    return null;
}

/// Appends a logical device for `pcm`; its id is its position in the list.
fn addDevice(topo: *Topology, a: std.mem.Allocator, pcm: PcmInfo, profile_name: []const u8, profile_desc: []const u8) !*DeviceSpec {
    try topo.devices.append(a, .{
        .id = @intCast(topo.devices.items.len),
        .pcm = pcm,
        .profile_name = .init(profile_name),
        .profile_desc = .init(profile_desc),
    });
    return &topo.devices.items[topo.devices.items.len - 1];
}

/// Appends a route on `device_id`; its index is its position in the list.
fn addRoute(topo: *Topology, a: std.mem.Allocator, device_id: i32, route: RouteSpec) !void {
    var r = route;
    r.index = @intCast(topo.routes.items.len);
    r.device_id = device_id;
    try topo.routes.append(a, r);
}

/// Appends a profile over `devices`; its index is its position in the list.
fn addProfile(topo: *Topology, a: std.mem.Allocator, name: []const u8, desc: []const u8, priority: i32, devices: []const i32) !void {
    var p: ProfileSpec = .{ .index = @intCast(topo.profiles.items.len), .name = .init(name), .desc = .init(desc), .priority = priority, .n_devices = devices.len };
    @memcpy(p.devices[0..devices.len], devices);
    try topo.profiles.append(a, p);
}

/// Builds the card's logical devices, routes and profiles from its ALSA PCMs
/// and control elements. Pure function so unit tests can exercise it without
/// real sound hardware.
pub fn buildTopology(a: std.mem.Allocator, pcms: []const PcmInfo, elements: []const Element) !Topology {
    var topo: Topology = .{};
    errdefer topo.deinit(a);

    // Profile 0 is always "off".
    try addProfile(&topo, a, "off", "Off", 0, &.{});

    var analog_outs: [2]i32 = undefined;
    var analog_out_count: usize = 0;
    var analog_ins: [2]i32 = undefined;
    var analog_in_count: usize = 0;
    var primary_iec958_out: ?i32 = null;
    var hdmi_outs: [8]i32 = undefined;
    var hdmi_count: usize = 0;

    const mixer = abi.SNDRV_CTL_ELEM_IFACE_MIXER;
    const card = abi.SNDRV_CTL_ELEM_IFACE_CARD;
    const master_vol = findFirst(elements, mixer, &.{"Master Playback Volume"});
    const master_sw = findFirst(elements, mixer, &.{"Master Playback Switch"});
    const speaker_vol = findFirst(elements, mixer, &.{ "Speaker Playback Volume", "Pre Mixer Speaker Playback Volume", "Post Mixer Speaker Playback Volume", "PCM Playback Volume" });
    // Only a speaker-specific switch may be muted for another route: the PCM
    // fallback feeds every output, so it serves as the speaker route's own switch.
    const speaker_only_sw = findFirst(elements, mixer, &.{ "Speaker Playback Switch", "Speaker Switch" });
    const speaker_sw = speaker_only_sw orelse findFirst(elements, mixer, &.{"PCM Playback Switch"});
    const dac_sw = findElemSuffix(elements, mixer, abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN, " DAC Switch");
    const hp_vol = findFirst(elements, mixer, &.{ "Headphone Playback Volume", "Headset Playback Volume", "Pre Mixer Jack Out Playback Volume", "Post Mixer Jack Out Playback Volume" });
    const hp_sw = findFirst(elements, mixer, &.{ "Headphone Playback Switch", "Headset Playback Switch", "Headphone Switch" });
    const line_vol = findFirst(elements, mixer, &.{ "Line Out Playback Volume", "Front Playback Volume" });
    const line_sw = findFirst(elements, mixer, &.{ "Line Out Playback Switch", "Front Playback Switch" });
    const cap_vol = findFirst(elements, mixer, &.{ "Capture Volume", "Mic Capture Volume", "Digital Capture Volume" });
    const cap_sw = findFirst(elements, mixer, &.{ "Capture Switch", "Mic Capture Switch" });

    const hp_jack = findFirst(elements, card, &.{ "Headphone Jack", "Front Headphone Jack", "Headphone Mic Jack" });
    const line_jack = findFirst(elements, card, &.{ "Line Out Jack", "Line Out Front Jack", "Rear Line Out Jack" });
    const headset_mic_jack = findFirst(elements, card, &.{ "Headset Mic Jack", "Mic Jack", "Front Mic Jack", "Rear Mic Jack" });
    // The single capture route covers a built-in mic too, so an external mic jack
    // only decides its availability on cards without one: a headset jack, or any
    // jack beside an "Internal Mic" control, would mark the built-in mic unplugged.
    const has_internal_mic = for (elements) |e| {
        if (std.mem.startsWith(u8, e.name.slice(), "Internal Mic")) break true;
    } else false;
    const mic_jack = if (has_internal_mic) null else findFirst(elements, card, &.{ "Mic Jack", "Front Mic Jack", "Rear Mic Jack" });

    // SOF / SoundWire cards expose speakers and headphones (and internal DMIC
    // and headset mic) as separate PCMs rather than routes on one HDA PCM.
    var first_analog_out: ?PcmInfo = null;
    var speaker_pcm: ?PcmInfo = null;
    var jack_out_pcm: ?PcmInfo = null;
    var first_analog_in: ?PcmInfo = null;
    var dmic_pcm: ?PcmInfo = null;
    var jack_in_pcm: ?PcmInfo = null;

    for (pcms) |pcm| {
        if (classifyPcm(pcm.id.slice(), pcm.name.slice()) != .analog) continue;
        if (pcm.playback) {
            if (first_analog_out == null) first_analog_out = pcm;
            if (speaker_pcm == null and pcmMatches(pcm, &.{"speaker"})) speaker_pcm = pcm;
            if (jack_out_pcm == null and pcmMatches(pcm, &.{ "jack", "headphone", "headset" })) jack_out_pcm = pcm;
        } else {
            if (first_analog_in == null) first_analog_in = pcm;
            if (dmic_pcm == null and pcmMatches(pcm, &.{ "dmic", "internal" })) dmic_pcm = pcm;
            if (jack_in_pcm == null and pcmMatches(pcm, &.{ "jack", "headset" })) jack_in_pcm = pcm;
        }
    }

    if (speaker_pcm != null and jack_out_pcm != null and speaker_pcm.?.device != jack_out_pcm.?.device) {
        // Dedicated PCMs for speakers and headphones: each becomes its own node
        // in the active profile so they do not mute each other.
        const spk_id = (try addDevice(&topo, a, speaker_pcm.?, "analog-speaker", "Speaker")).id;
        analog_outs[analog_out_count] = spk_id;
        analog_out_count += 1;
        try addRoute(&topo, a, spk_id, .{
            .name = .init("analog-output-speaker"),
            .desc = .init("Speakers"),
            .priority = 100,
            .mixer = .{
                .master_vol = master_vol,
                .master_sw = master_sw,
                .vol = speaker_vol,
                .sw = speaker_sw,
                .extra_sw = dac_sw,
            },
        });

        const hp_id = (try addDevice(&topo, a, jack_out_pcm.?, "analog-headphones", "Headphones")).id;
        analog_outs[analog_out_count] = hp_id;
        analog_out_count += 1;
        try addRoute(&topo, a, hp_id, .{
            .name = .init("analog-output-headphones"),
            .desc = .init("Headphones"),
            .priority = 99,
            .jack_numid = if (hp_jack) |j| j.numid else null,
            .available = if (hp_jack != null) .no else .unknown,
            .mixer = .{
                .master_vol = master_vol,
                .master_sw = master_sw,
                .vol = hp_vol,
                .sw = hp_sw,
            },
        });
    } else if (first_analog_out) |pcm| {
        const dev_id = (try addDevice(&topo, a, pcm, "analog-stereo", "Analog Stereo")).id;
        analog_outs[analog_out_count] = dev_id;
        analog_out_count += 1;

        // Output routes: Speaker / Line Out / Headphones.
        if (hp_jack != null or line_jack != null) {
            // Built-in / HDA style multi-route analog output.
            if (speaker_sw != null or speaker_vol != null or dac_sw != null or line_jack == null) {
                try addRoute(&topo, a, dev_id, .{
                    .name = .init("analog-output-speaker"),
                    .desc = .init("Speakers"),
                    .priority = 100,
                    .mixer = .{
                        .master_vol = master_vol,
                        .master_sw = master_sw,
                        .vol = speaker_vol,
                        .sw = speaker_sw,
                        .extra_sw = dac_sw,
                        .mute_others = .{ hp_sw, null, null, null },
                    },
                });
            }
            if (line_jack) |jack| {
                try addRoute(&topo, a, dev_id, .{
                    .name = .init("analog-output-lineout"),
                    .desc = .init("Line Out"),
                    .priority = 90,
                    .jack_numid = jack.numid,
                    .available = .no,
                    .mixer = .{
                        .master_vol = master_vol,
                        .master_sw = master_sw,
                        .vol = line_vol,
                        .sw = line_sw,
                        .mute_others = .{ hp_sw, null, null, null },
                    },
                });
            }
            if (hp_jack) |jack| {
                try addRoute(&topo, a, dev_id, .{
                    .name = .init("analog-output-headphones"),
                    .desc = .init("Headphones"),
                    .priority = 99,
                    .jack_numid = jack.numid,
                    .available = .no,
                    .mixer = .{
                        .master_vol = master_vol,
                        .master_sw = master_sw,
                        .vol = hp_vol,
                        .sw = hp_sw,
                        .mute_others = .{ speaker_only_sw, dac_sw, line_sw, null },
                    },
                });
            }
        } else {
            try addRoute(&topo, a, dev_id, .{
                .name = .init("analog-output"),
                .desc = .init("Analog Output"),
                .priority = 100,
                .mixer = .{
                    .master_vol = master_vol,
                    .master_sw = master_sw,
                    .vol = speaker_vol orelse hp_vol,
                    .sw = speaker_sw orelse hp_sw,
                    .extra_sw = dac_sw,
                },
            });
        }
    }

    if (dmic_pcm != null and jack_in_pcm != null and dmic_pcm.?.device != jack_in_pcm.?.device) {
        const dmic_vol = findFirst(elements, mixer, &.{ "Dmic0 Capture Volume", "Internal Mic Capture Volume", "Digital Capture Volume", "Capture Volume", "Mic Capture Volume" });
        const dmic_sw = findFirst(elements, mixer, &.{ "Dmic0 Capture Switch", "Internal Mic Capture Switch", "Capture Switch", "Mic Capture Switch" });
        const mic_id = (try addDevice(&topo, a, dmic_pcm.?, "analog-mic", "Microphone")).id;
        analog_ins[analog_in_count] = mic_id;
        analog_in_count += 1;
        try addRoute(&topo, a, mic_id, .{
            .name = .init("analog-input-mic"),
            .desc = .init("Microphone"),
            .priority = 87,
            .mixer = .{ .vol = dmic_vol, .sw = dmic_sw },
        });

        const hs_sw = findFirst(elements, mixer, &.{ "Headset Mic Capture Switch", "Headset Mic Switch", "Mic Capture Switch", "Capture Switch" });
        const hs_extra_sw = for (elements) |e| {
            if (e.iface == mixer and e.kind == abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN and std.mem.endsWith(u8, e.name.slice(), " Capture Switch")) {
                if ((dmic_sw == null or e.numid != dmic_sw.?.numid) and (hs_sw == null or e.numid != hs_sw.?.numid)) break e;
            }
        } else null;
        const hs_vol = findFirst(elements, mixer, &.{ "Headset Mic Capture Volume", "Mic Capture Volume", "Capture Volume" }) orelse for (elements) |e| {
            if (e.iface == mixer and e.kind == abi.SNDRV_CTL_ELEM_TYPE_INTEGER and std.mem.endsWith(u8, e.name.slice(), " Capture Volume")) {
                if (dmic_vol == null or e.numid != dmic_vol.?.numid) break e;
            }
        } else null;
        const hs_id = (try addDevice(&topo, a, jack_in_pcm.?, "analog-headset-mic", "Headset Microphone")).id;
        analog_ins[analog_in_count] = hs_id;
        analog_in_count += 1;
        try addRoute(&topo, a, hs_id, .{
            .name = .init("analog-input-headset-mic"),
            .desc = .init("Headset Microphone"),
            .priority = 88,
            .jack_numid = if (headset_mic_jack) |j| j.numid else null,
            .available = if (headset_mic_jack != null) .no else .unknown,
            .mixer = .{ .vol = hs_vol, .sw = hs_sw, .extra_sw = hs_extra_sw },
        });
    } else if (first_analog_in) |pcm| {
        const dev_id = (try addDevice(&topo, a, pcm, "analog-stereo", "Analog Stereo")).id;
        analog_ins[analog_in_count] = dev_id;
        analog_in_count += 1;
        try addRoute(&topo, a, dev_id, .{
            .name = .init("analog-input-mic"),
            .desc = .init("Microphone"),
            .priority = 87,
            .jack_numid = if (mic_jack) |j| j.numid else null,
            .mixer = .{ .vol = cap_vol, .sw = cap_sw },
        });
    }

    for (pcms) |pcm| {
        switch (classifyPcm(pcm.id.slice(), pcm.name.slice())) {
            .hdmi => {
                if (!pcm.playback or hdmi_count >= hdmi_outs.len) continue;
                const idx = hdmi_count;
                var name_buf: [64]u8 = undefined;
                const pname = if (idx == 0) "hdmi-stereo" else (std.fmt.bufPrint(&name_buf, "hdmi-stereo-extra{d}", .{idx}) catch "hdmi-stereo");
                var desc_buf: [96]u8 = undefined;
                const pdesc = if (idx == 0) "Digital Stereo (HDMI)" else (std.fmt.bufPrint(&desc_buf, "Digital Stereo (HDMI {d})", .{idx + 1}) catch "Digital Stereo (HDMI)");
                const dev = try addDevice(&topo, a, pcm, pname, pdesc);
                dev.eld_numid = findNumid(elements, abi.SNDRV_CTL_ELEM_TYPE_BYTES, "ELD", pcm.device);
                var jack_buf: [48]u8 = undefined;
                const jack_name = std.fmt.bufPrint(&jack_buf, "HDMI/DP,pcm={d} Jack", .{pcm.device}) catch unreachable;
                dev.jack_numid = findNumid(elements, abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN, jack_name, null);
                hdmi_outs[hdmi_count] = dev.id;
                hdmi_count += 1;

                var rname_buf: [64]u8 = undefined;
                try addRoute(&topo, a, dev.id, .{
                    .name = .init(std.fmt.bufPrint(&rname_buf, "hdmi-output-{d}", .{idx}) catch "hdmi-output-0"),
                    .desc = .init("HDMI / DisplayPort"),
                    .priority = 59 - @as(i32, @intCast(idx)),
                    .jack_numid = dev.jack_numid,
                    .available = if (dev.jack_numid != null) .no else .unknown,
                });
            },
            .iec958 => {
                if (!pcm.playback or primary_iec958_out != null) continue;
                const dev_id = (try addDevice(&topo, a, pcm, "iec958-stereo", "Digital Stereo (IEC958)")).id;
                primary_iec958_out = dev_id;
                try addRoute(&topo, a, dev_id, .{
                    .name = .init("iec958-stereo-output"),
                    .desc = .init("Digital Output (S/PDIF)"),
                    .priority = 55,
                });
            },
            .analog, .ignore => {},
        }
    }

    const outs = analog_outs[0..analog_out_count];
    const ins = analog_ins[0..analog_in_count];
    if (outs.len > 0) {
        if (ins.len > 0) {
            var duplex: [4]i32 = undefined;
            @memcpy(duplex[0..outs.len], outs);
            @memcpy(duplex[outs.len..][0..ins.len], ins);
            try addProfile(&topo, a, "output:analog-stereo+input:analog-stereo", "Analog Stereo Duplex", 6565, duplex[0 .. outs.len + ins.len]);
        }
        try addProfile(&topo, a, "output:analog-stereo", "Analog Stereo Output", 6500, outs);
    }
    for (hdmi_outs[0..hdmi_count], 0..) |out_id, idx| {
        const dev = &topo.devices.items[@intCast(out_id)];
        const base_prio: i32 = 5900 - @as(i32, @intCast(idx)) * 100;
        var nbuf: [96]u8 = undefined;
        var dbuf: [128]u8 = undefined;
        if (ins.len > 0) {
            var combo: [3]i32 = undefined;
            combo[0] = out_id;
            @memcpy(combo[1..][0..ins.len], ins);
            const name = std.fmt.bufPrint(&nbuf, "output:{s}+input:analog-stereo", .{dev.profile_name.slice()}) catch "output:hdmi-stereo+input:analog-stereo";
            const desc = std.fmt.bufPrint(&dbuf, "{s} Output + Analog Stereo Input", .{dev.profile_desc.slice()}) catch "Digital Stereo (HDMI) Output + Analog Stereo Input";
            try addProfile(&topo, a, name, desc, base_prio + 65, combo[0 .. 1 + ins.len]);
        }
        const name = std.fmt.bufPrint(&nbuf, "output:{s}", .{dev.profile_name.slice()}) catch "output:hdmi-stereo";
        const desc = std.fmt.bufPrint(&dbuf, "{s} Output", .{dev.profile_desc.slice()}) catch "Digital Stereo (HDMI) Output";
        try addProfile(&topo, a, name, desc, base_prio, &.{out_id});
    }
    if (primary_iec958_out) |out_id| try addProfile(&topo, a, "output:iec958-stereo", "Digital Stereo (IEC958) Output", 5500, &.{out_id});
    if (ins.len > 0) try addProfile(&topo, a, "input:analog-stereo", "Analog Stereo Input", 65, ins);

    return topo;
}

/// Refreshes jack availability and HDMI ELD monitor names from the kernel.
pub fn refreshHardwareState(control: *const Control, topo: *Topology) void {
    for (topo.devices.items) |*dev| {
        if (dev.eld_numid) |numid| {
            var buf: [128]u8 = undefined;
            if (control.readBytes(numid, &buf)) |n| {
                dev.hdmi_product.set(parseEldMonitorName(buf[0..n]) orelse "");
            } else |_| {}
        }
    }
    for (topo.routes.items) |*route| {
        if (route.jack_numid) |numid| {
            if (control.readBool(numid)) |plugged| {
                route.available = if (plugged) .yes else .no;
            } else |_| {}
        }
    }
}

/// Whether `event` can change what `refreshHardwareState` reads: a value change
/// on a tracked jack or ELD element, or any change to an element's info or TLV,
/// or to the element set. Volume and switch value changes (ours or alsamixer's)
/// change nothing this module reports.
pub fn eventAffectsState(topo: *const Topology, event: abi.snd_ctl_event) bool {
    if (event.type != abi.SNDRV_CTL_EVENT_ELEM) return true;
    if (event.data.elem.mask & ~abi.SNDRV_CTL_EVENT_MASK_VALUE != 0) return true;
    const numid = event.data.elem.id.numid;
    for (topo.devices.items) |dev| if (dev.eld_numid) |eld| if (eld == numid) return true;
    for (topo.routes.items) |route| if (route.jack_numid) |jack| if (jack == numid) return true;
    return false;
}

/// Two channel levels from `values`: a single value covers both channels, and
/// none gives `fallback`.
pub fn stereo(values: []align(1) const f32, fallback: f32) [2]f32 {
    return switch (values.len) {
        0 => .{ fallback, fallback },
        1 => .{ values[0], values[0] },
        else => .{ values[0], values[1] },
    };
}

/// Applies `volumes` and `mute` to the route's hardware mixer controls (if any)
/// and returns the software residual volumes to send to the PipeWire adapter
/// node. The node gets `mute` as well, so even hardware without a mute switch
/// (like HDMI or snd-dummy) is silent.
pub fn applyMixer(control: *const Control, route: *const RouteSpec, volumes: []const f32, mute: bool) [2]f32 {
    var soft = stereo(volumes, 1.0);
    // Mute competing output switches (e.g. mute Speakers when Headphones are active).
    for (route.mixer.mute_others) |other| if (other) |sw| {
        control.writeBool(sw.numid, sw.count, false) catch {};
    };
    // Toggle mute switches (master + route-specific + SoundWire DAC switch).
    for ([_]?Element{ route.mixer.master_sw, route.mixer.sw, route.mixer.extra_sw }) |switch_elem| if (switch_elem) |sw| {
        control.writeBool(sw.numid, sw.count, !mute) catch {};
    };
    // Apply hardware volume on the primary volume control (prefer route-specific, else master).
    // When using route-specific volume, set master to 0 dB (max) so it doesn't attenuate twice.
    const primary_vol = route.mixer.vol orelse route.mixer.master_vol;
    if (route.mixer.vol != null) {
        if (route.mixer.master_vol) |mvol| {
            const full = linearToRaw(1.0, mvol.min, mvol.max, mvol.db).raw;
            control.writeInt(mvol.numid, mvol.count, &.{ full, full }) catch {};
        }
    }
    if (primary_vol) |vol| {
        var raws: [2]i64 = undefined;
        if (vol.count == 1) {
            // A mono control carries the louder channel; each channel's residual
            // is relative to that one hardware gain, which keeps the balance.
            const loud = @max(soft[0], soft[1]);
            const res = linearToRaw(loud, vol.min, vol.max, vol.db);
            raws = .{ res.raw, res.raw };
            for (&soft) |*s| s.* = if (loud > 0) s.* / loud * res.soft else 0;
        } else for (0..2) |ch| {
            const res = linearToRaw(soft[ch], vol.min, vol.max, vol.db);
            raws[ch] = res.raw;
            soft[ch] = res.soft;
        }
        if (control.writeInt(vol.numid, vol.count, &raws)) |_| {} else |_| {
            // Hardware write failed; fall back to full software volume.
            soft = stereo(volumes, 1.0);
        }
    }
    return soft;
}

// ------------------------------------------------------------------ Tests

test "TLV dB scale and linear-to-raw conversion match ALSA dB math" {
    const scale = [_]u32{ abi.SNDRV_CTL_TLVT_DB_SCALE, 8, @bitCast(@as(i32, -6400)), 100 | abi.SNDRV_CTL_TLVD_DB_SCALE_MUTE };
    const range = parseTlvDb(&scale, 0, 64).?;
    try std.testing.expectEqual(@as(i32, -6400), range.min_cb);
    try std.testing.expectEqual(@as(i32, 0), range.max_cb);
    try std.testing.expect(range.mute_at_min);

    const full = linearToRaw(1.0, 0, 64, range);
    try std.testing.expectEqual(@as(i64, 64), full.raw);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), full.soft, 0.01);

    // 0.064 linear ~= -23.87 dB -> raw step 40 (-24.00 dB) with tiny software residual.
    const forty_pct = linearToRaw(0.064, 0, 64, range);
    try std.testing.expectEqual(@as(i64, 40), forty_pct.raw);
    try std.testing.expect(forty_pct.soft > 0.95 and forty_pct.soft <= 1.0);

    const zero = linearToRaw(0.0, 0, 64, range);
    try std.testing.expectEqual(@as(i64, 0), zero.raw);
    try std.testing.expectEqual(@as(f32, 0.0), zero.soft);
}

test "HDMI ELD parser extracts monitor product names" {
    var eld: [32]u8 = @splat(0);
    eld[4] = 9; // mnl = 9
    @memcpy(eld[20..29], "PHL 273V7");
    try std.testing.expectEqualStrings("PHL 273V7", parseEldMonitorName(&eld).?);
    try std.testing.expect(parseEldMonitorName(eld[0..19]) == null);
    eld[4] = 0;
    try std.testing.expect(parseEldMonitorName(&eld) == null);
}

fn testElement(numid: u32, iface: c_int, kind: c_int, count: u32, name: []const u8) Element {
    return .{ .numid = numid, .iface = iface, .device = 0, .kind = kind, .count = count, .max = 64, .name = .init(name) };
}

test "topology discovers HDA analog duplex, headphones/speaker routes, HDMI and SoundWire DAC switch" {
    const a = std.testing.allocator;
    const pcms = [_]PcmInfo{
        .{ .device = 0, .playback = true, .name = .init("ALC897 Analog") },
        .{ .device = 0, .playback = false, .name = .init("ALC897 Analog") },
        .{ .device = 3, .playback = true, .name = .init("HDMI 0") },
    };
    const mixer = abi.SNDRV_CTL_ELEM_IFACE_MIXER;
    const card = abi.SNDRV_CTL_ELEM_IFACE_CARD;
    const boolean = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN;
    const elems = [_]Element{
        testElement(1, mixer, abi.SNDRV_CTL_ELEM_TYPE_INTEGER, 2, "Master Playback Volume"),
        testElement(2, mixer, boolean, 2, "Master Playback Switch"),
        testElement(3, mixer, boolean, 1, "rt1318-1 DAC Switch"),
        testElement(4, card, boolean, 1, "Headphone Jack"),
        testElement(5, card, boolean, 1, "HDMI/DP,pcm=3 Jack"),
    };

    var topo = try buildTopology(a, &pcms, &elems);
    defer topo.deinit(a);

    try std.testing.expectEqual(@as(usize, 3), topo.devices.items.len);
    // Profile 1 should be Analog Stereo Duplex and chosen as best.
    try std.testing.expectEqual(@as(i32, 1), topo.bestProfile());
    try std.testing.expectEqualStrings("output:analog-stereo+input:analog-stereo", topo.profiles.items[1].name.slice());
    // Speaker route should capture the SoundWire DAC switch.
    try std.testing.expectEqualStrings("analog-output-speaker", topo.routes.items[0].name.slice());
    try std.testing.expectEqual(@as(u32, 3), topo.routes.items[0].mixer.extra_sw.?.numid);
    // Headphone jack route should be present and inactive until plugged.
    try std.testing.expectEqualStrings("analog-output-headphones", topo.routes.items[1].name.slice());
    try std.testing.expectEqual(@as(i32, 0), topo.bestRouteForDevice(0).?);
    topo.routes.items[1].available = .yes;
    try std.testing.expectEqual(@as(i32, 1), topo.bestRouteForDevice(0).?);
}

test "TLV dB range keeps a mute sub-range out of the audible minimum" {
    const gain_mute: u32 = @bitCast(abi.SNDRV_CTL_TLVD_DB_GAIN_MUTE);
    const tlv = [_]u32{
        abi.SNDRV_CTL_TLVT_DB_RANGE, 48,
        0,                           0,
        abi.SNDRV_CTL_TLVT_DB_SCALE, 8,
        gain_mute,                   abi.SNDRV_CTL_TLVD_DB_SCALE_MUTE,
        1,                           64,
        abi.SNDRV_CTL_TLVT_DB_SCALE, 8,
        @bitCast(@as(i32, -6300)),   100,
    };
    const range = parseTlvDb(&tlv, 0, 64).?;
    try std.testing.expectEqual(@as(i32, -6300), range.min_cb);
    try std.testing.expectEqual(@as(i32, 0), range.max_cb);
    try std.testing.expect(range.mute_at_min);
    // -20 dB lands in the middle of the raw range, not at the top.
    const level = linearToRaw(0.1, 0, 64, range);
    try std.testing.expect(level.raw > 40 and level.raw < 50);
}

test "headphones never mute the shared PCM switch, and a headset jack leaves the built-in mic available" {
    const a = std.testing.allocator;
    const pcms = [_]PcmInfo{
        .{ .device = 0, .playback = true, .name = .init("ALC256 Analog") },
        .{ .device = 0, .playback = false, .name = .init("ALC256 Analog") },
    };
    const mixer = abi.SNDRV_CTL_ELEM_IFACE_MIXER;
    const card = abi.SNDRV_CTL_ELEM_IFACE_CARD;
    const boolean = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN;
    const elems = [_]Element{
        testElement(1, mixer, boolean, 2, "PCM Playback Switch"),
        testElement(2, mixer, boolean, 2, "Headphone Playback Switch"),
        testElement(3, card, boolean, 1, "Headphone Jack"),
        testElement(4, card, boolean, 1, "Headset Mic Jack"),
    };
    var topo = try buildTopology(a, &pcms, &elems);
    defer topo.deinit(a);

    try std.testing.expectEqualStrings("analog-output-speaker", topo.routes.items[0].name.slice());
    try std.testing.expectEqual(@as(u32, 1), topo.routes.items[0].mixer.sw.?.numid);
    try std.testing.expectEqualStrings("analog-output-headphones", topo.routes.items[1].name.slice());
    for (topo.routes.items[1].mixer.mute_others) |other| if (other) |sw| try std.testing.expect(sw.numid != 1);

    const mic = topo.routes.items[2];
    try std.testing.expectEqualStrings("analog-input-mic", mic.name.slice());
    try std.testing.expect(mic.jack_numid == null);
    try std.testing.expect(topo.deviceAvailability(mic.device_id) != .no);
}

test "a plain mic jack decides availability only on cards without an internal mic" {
    const a = std.testing.allocator;
    const pcms = [_]PcmInfo{.{ .device = 0, .playback = false, .name = .init("USB Audio") }};
    const card = abi.SNDRV_CTL_ELEM_IFACE_CARD;
    const boolean = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN;

    const external = [_]Element{testElement(1, card, boolean, 1, "Mic Jack")};
    var desktop = try buildTopology(a, &pcms, &external);
    defer desktop.deinit(a);
    try std.testing.expectEqual(@as(?u32, 1), desktop.routes.items[0].jack_numid);

    // Only the jack's value changes, or info and element-set changes, need a refresh.
    var event: abi.snd_ctl_event = .{ .data = .{ .elem = .{ .mask = abi.SNDRV_CTL_EVENT_MASK_VALUE, .id = .{ .numid = 1 } } } };
    try std.testing.expect(eventAffectsState(&desktop, event));
    event.data.elem.id.numid = 7;
    try std.testing.expect(!eventAffectsState(&desktop, event));
    event.data.elem.mask = ~@as(u32, 0); // SNDRV_CTL_EVENT_MASK_REMOVE
    try std.testing.expect(eventAffectsState(&desktop, event));

    const laptop = [_]Element{
        testElement(1, card, boolean, 1, "Mic Jack"),
        testElement(2, card, boolean, 1, "Internal Mic Phantom Jack"),
    };
    var built_in = try buildTopology(a, &pcms, &laptop);
    defer built_in.deinit(a);
    try std.testing.expect(built_in.routes.items[0].jack_numid == null);
}

test "split SOF SoundWire PCMs become separate speaker, headphone and mic devices" {
    const a = std.testing.allocator;
    const pcms = [_]PcmInfo{
        .{ .device = 0, .playback = true, .id = .init("Jack Out (*)") },
        .{ .device = 1, .playback = false, .id = .init("Jack In (*)") },
        .{ .device = 2, .playback = true, .id = .init("Speaker (*)") },
        .{ .device = 5, .playback = true, .id = .init("HDMI1 (*)") },
        .{ .device = 10, .playback = false, .id = .init("DMIC Raw (*)") },
        .{ .device = 31, .playback = true, .id = .init("Deepbuffer Jack Out (*)") },
    };
    const mixer = abi.SNDRV_CTL_ELEM_IFACE_MIXER;
    const card = abi.SNDRV_CTL_ELEM_IFACE_CARD;
    const boolean = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN;
    const integer = abi.SNDRV_CTL_ELEM_TYPE_INTEGER;
    const elems = [_]Element{
        testElement(2, mixer, boolean, 2, "rt713 FU0F Capture Switch"),
        testElement(3, mixer, integer, 2, "rt713 FU0F Capture Volume"),
        testElement(7, mixer, boolean, 1, "Headphone Switch"),
        testElement(8, mixer, boolean, 1, "Headset Mic Switch"),
        testElement(9, card, boolean, 1, "Headphone Jack"),
        testElement(10, card, boolean, 1, "Headset Mic Jack"),
        testElement(11, mixer, boolean, 1, "Speaker Switch"),
        testElement(12, card, boolean, 1, "HDMI/DP,pcm=5 Jack"),
        testElement(34, mixer, integer, 2, "Pre Mixer Jack Out Playback Volume"),
        testElement(38, mixer, integer, 2, "Pre Mixer Speaker Playback Volume"),
        testElement(50, mixer, integer, 2, "Dmic0 Capture Volume"),
        testElement(51, mixer, boolean, 4, "Dmic0 Capture Switch"),
        testElement(52, mixer, boolean, 2, "rt1318-1 DAC Switch"),
    };

    var topo = try buildTopology(a, &pcms, &elems);
    defer topo.deinit(a);

    // Duplex profile is best and activates speaker, headphones, DMIC and headset mic.
    const best = topo.profiles.items[@intCast(topo.bestProfile())];
    try std.testing.expectEqualStrings("output:analog-stereo+input:analog-stereo", best.name.slice());
    try std.testing.expectEqual(@as(usize, 4), best.deviceIds().len);

    // Speaker is on PCM 2 with its own switch, amp DAC switch and mixer volume, and no competing mute_others.
    const spk_dev = topo.devices.items[@intCast(best.deviceIds()[0])];
    try std.testing.expectEqual(@as(u32, 2), spk_dev.pcm.device);
    const spk_route = topo.routes.items[@intCast(topo.bestRouteForDevice(spk_dev.id).?)];
    try std.testing.expectEqual(@as(u32, 11), spk_route.mixer.sw.?.numid);
    try std.testing.expectEqual(@as(u32, 52), spk_route.mixer.extra_sw.?.numid);
    try std.testing.expectEqual(@as(u32, 38), spk_route.mixer.vol.?.numid);
    try std.testing.expect(topo.deviceAvailability(spk_dev.id) != .no);

    // Headphones is on PCM 0, starts unavailable until Headphone Jack is plugged.
    const hp_dev = topo.devices.items[@intCast(best.deviceIds()[1])];
    try std.testing.expectEqual(@as(u32, 0), hp_dev.pcm.device);
    const hp_route = topo.routes.items[@intCast(topo.bestRouteForDevice(hp_dev.id).?)];
    try std.testing.expectEqual(@as(?u32, 9), hp_route.jack_numid);
    try std.testing.expectEqual(@as(u32, 7), hp_route.mixer.sw.?.numid);
    try std.testing.expectEqual(@as(u32, 34), hp_route.mixer.vol.?.numid);
    try std.testing.expectEqual(Availability.no, topo.deviceAvailability(hp_dev.id));

    // Built-in DMIC is on PCM 10 and available; headset mic is on PCM 1 and gated by its jack.
    const mic_dev = topo.devices.items[@intCast(best.deviceIds()[2])];
    try std.testing.expectEqual(@as(u32, 10), mic_dev.pcm.device);
    const mic_route = topo.routes.items[@intCast(topo.bestRouteForDevice(mic_dev.id).?)];
    try std.testing.expectEqual(@as(u32, 50), mic_route.mixer.vol.?.numid);
    try std.testing.expectEqual(@as(u32, 51), mic_route.mixer.sw.?.numid);
    try std.testing.expect(topo.deviceAvailability(mic_dev.id) != .no);

    const hs_dev = topo.devices.items[@intCast(best.deviceIds()[3])];
    try std.testing.expectEqual(@as(u32, 1), hs_dev.pcm.device);
    const hs_route = topo.routes.items[@intCast(topo.bestRouteForDevice(hs_dev.id).?)];
    try std.testing.expectEqual(@as(?u32, 10), hs_route.jack_numid);
    try std.testing.expectEqual(@as(u32, 8), hs_route.mixer.sw.?.numid);
    try std.testing.expectEqual(@as(u32, 2), hs_route.mixer.extra_sw.?.numid);
    try std.testing.expectEqual(@as(u32, 3), hs_route.mixer.vol.?.numid);
    try std.testing.expectEqual(Availability.no, topo.deviceAvailability(hs_dev.id));
}
