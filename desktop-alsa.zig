//! Native Linux ALSA card, PCM, jack, ELD and hardware mixer interface over
//! /dev/snd/controlC* ioctls, replacing PipeWire's libspa-alsa.so ACP plugin.
const std = @import("std");
const linux = std.os.linux;

// ------------------------------------------------------------------ Linux ALSA UAPI ABI

pub const abi = struct {
    pub const SNDRV_PCM_STREAM_PLAYBACK: c_int = 0;
    pub const SNDRV_PCM_STREAM_CAPTURE: c_int = 1;

    pub const SNDRV_CTL_ELEM_TYPE_NONE: c_int = 0;
    pub const SNDRV_CTL_ELEM_TYPE_BOOLEAN: c_int = 1;
    pub const SNDRV_CTL_ELEM_TYPE_INTEGER: c_int = 2;
    pub const SNDRV_CTL_ELEM_TYPE_ENUMERATED: c_int = 3;
    pub const SNDRV_CTL_ELEM_TYPE_BYTES: c_int = 4;
    pub const SNDRV_CTL_ELEM_TYPE_IEC958: c_int = 5;
    pub const SNDRV_CTL_ELEM_TYPE_INTEGER64: c_int = 6;

    pub const SNDRV_CTL_ELEM_IFACE_CARD: c_int = 0;
    pub const SNDRV_CTL_ELEM_IFACE_HWDEP: c_int = 1;
    pub const SNDRV_CTL_ELEM_IFACE_MIXER: c_int = 2;
    pub const SNDRV_CTL_ELEM_IFACE_PCM: c_int = 3;

    pub const SNDRV_CTL_ELEM_ACCESS_READ: u32 = 1 << 0;
    pub const SNDRV_CTL_ELEM_ACCESS_WRITE: u32 = 1 << 1;
    pub const SNDRV_CTL_ELEM_ACCESS_TLV_READ: u32 = 1 << 4;
    pub const SNDRV_CTL_ELEM_ACCESS_INACTIVE: u32 = 1 << 8;

    pub const SNDRV_CTL_EVENT_ELEM: c_int = 0;
    pub const SNDRV_CTL_EVENT_MASK_VALUE: u32 = 1 << 0;
    pub const SNDRV_CTL_EVENT_MASK_INFO: u32 = 1 << 1;
    pub const SNDRV_CTL_EVENT_MASK_ADD: u32 = 1 << 2;
    pub const SNDRV_CTL_EVENT_MASK_TLV: u32 = 1 << 3;
    pub const SNDRV_CTL_EVENT_MASK_REMOVE: u32 = 0xffffffff;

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
            enumerated: extern struct { items: u32, item: u32, name: [64]u8, names_ptr: u64, names_length: u32 },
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

    fn ioc(dir: u32, kind: u8, nr: u8, size: u32) u32 {
        return (dir << 30) | (size << 16) | (@as(u32, kind) << 8) | nr;
    }
    fn ior(kind: u8, nr: u8, comptime T: type) u32 {
        return ioc(2, kind, nr, @sizeOf(T));
    }
    fn iowr(kind: u8, nr: u8, comptime T: type) u32 {
        return ioc(3, kind, nr, @sizeOf(T));
    }

    pub const SNDRV_CTL_IOCTL_CARD_INFO = ior('U', 0x01, snd_ctl_card_info);
    pub const SNDRV_CTL_IOCTL_ELEM_LIST = iowr('U', 0x10, snd_ctl_elem_list);
    pub const SNDRV_CTL_IOCTL_ELEM_INFO = iowr('U', 0x11, snd_ctl_elem_info);
    pub const SNDRV_CTL_IOCTL_SUBSCRIBE_EVENTS = iowr('U', 0x16, c_int);
    pub const SNDRV_CTL_IOCTL_TLV_READ = iowr('U', 0x1a, snd_ctl_tlv);
    pub const SNDRV_CTL_IOCTL_PCM_NEXT_DEVICE = ior('U', 0x30, c_int);
    pub const SNDRV_CTL_IOCTL_PCM_INFO = iowr('U', 0x31, snd_pcm_info);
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
const ioctl_elem_read = abi.iowr('U', 0x12, ElemValue);
const ioctl_elem_write = abi.iowr('U', 0x13, ElemValue);

fn cstr(buf: []const u8) []const u8 {
    return std.mem.sliceTo(buf, 0);
}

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

pub const PcmInfo = struct {
    device: u32,
    playback: bool,
    id: [64]u8 = @splat(0),
    id_len: usize = 0,
    name: [80]u8 = @splat(0),
    name_len: usize = 0,

    pub fn idSlice(self: *const PcmInfo) []const u8 {
        return self.id[0..self.id_len];
    }
    pub fn nameSlice(self: *const PcmInfo) []const u8 {
        return self.name[0..self.name_len];
    }
};

pub const Element = struct {
    numid: u32,
    iface: c_int,
    device: u32,
    index: u32,
    kind: c_int,
    access: u32,
    count: u32,
    min: i64 = 0,
    max: i64 = 0,
    db: ?DbRange = null,
    name: [44]u8 = @splat(0),
    name_len: usize = 0,

    pub fn nameSlice(self: *const Element) []const u8 {
        return self.name[0..self.name_len];
    }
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

    pub fn readEvent(self: *const Control) ?abi.snd_ctl_event {
        var event: abi.snd_ctl_event = .{};
        const rc = linux.read(self.fd, std.mem.asBytes(&event).ptr, @sizeOf(abi.snd_ctl_event));
        if (linux.errno(rc) != .SUCCESS or rc != @sizeOf(abi.snd_ctl_event)) return null;
        return event;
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
                var entry: PcmInfo = .{ .device = @intCast(dev), .playback = stream == abi.SNDRV_PCM_STREAM_PLAYBACK };
                const id_s = cstr(&info.id);
                const name_s = cstr(&info.name);
                @memcpy(entry.id[0..id_s.len], id_s);
                entry.id_len = id_s.len;
                @memcpy(entry.name[0..name_s.len], name_s);
                entry.name_len = name_s.len;
                try list.append(a, entry);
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
                .index = info.id.index,
                .kind = info.type,
                .access = info.access,
                .count = info.count,
            };
            const name_s = cstr(&info.id.name);
            @memcpy(elem.name[0..name_s.len], name_s);
            elem.name_len = name_s.len;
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

    pub fn readBool(self: *const Control, numid: u32) !bool {
        var val: ElemValue = .{ .id = .{ .numid = numid } };
        try self.ioctl(ioctl_elem_read, @intFromPtr(&val));
        return val.value.integer[0] != 0;
    }

    pub fn writeBool(self: *const Control, numid: u32, count: u32, on: bool) !void {
        var val: ElemValue = .{ .id = .{ .numid = numid } };
        const n = @min(@max(count, 1), 128);
        for (0..n) |i| val.value.integer[i] = if (on) 1 else 0;
        try self.ioctl(ioctl_elem_write, @intFromPtr(&val));
    }

    pub fn writeInt(self: *const Control, numid: u32, count: u32, values: []const i64) !void {
        if (values.len == 0) return;
        var val: ElemValue = .{ .id = .{ .numid = numid } };
        const n = @min(@max(count, 1), 128);
        for (0..n) |i| {
            const v = if (i < values.len) values[i] else values[0];
            val.value.integer[i] = @intCast(v);
        }
        try self.ioctl(ioctl_elem_write, @intFromPtr(&val));
    }

    pub fn readBytes(self: *const Control, numid: u32, out: []u8) !usize {
        var val: ElemValue = .{ .id = .{ .numid = numid } };
        try self.ioctl(ioctl_elem_read, @intFromPtr(&val));
        const n = @min(out.len, val.value.bytes.len);
        @memcpy(out[0..n], val.value.bytes[0..n]);
        return n;
    }
};

// ------------------------------------------------------------------ Card profile & route discovery

pub const PcmKind = enum { analog, hdmi, iec958 };

pub fn classifyPcm(id: []const u8, name: []const u8) PcmKind {
    if (containsIgnoreCase(id, "hdmi") or containsIgnoreCase(name, "hdmi") or
        containsIgnoreCase(id, "displayport") or containsIgnoreCase(name, "displayport"))
    {
        return .hdmi;
    }
    if (containsIgnoreCase(id, "digital") or containsIgnoreCase(name, "digital") or
        containsIgnoreCase(id, "iec958") or containsIgnoreCase(name, "iec958") or
        containsIgnoreCase(id, "spdif") or containsIgnoreCase(name, "spdif"))
    {
        return .iec958;
    }
    return .analog;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub const Availability = enum(u32) {
    unknown = 0,
    no = 1,
    yes = 2,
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
    /// ACP-compatible logical device index (unique per card).
    id: i32,
    playback: bool,
    pcm_device: u32,
    kind: PcmKind,
    profile_name: [64]u8 = @splat(0),
    profile_name_len: usize = 0,
    profile_desc: [96]u8 = @splat(0),
    profile_desc_len: usize = 0,
    pcm_id: [64]u8 = @splat(0),
    pcm_id_len: usize = 0,
    pcm_name: [80]u8 = @splat(0),
    pcm_name_len: usize = 0,
    hdmi_product: [32]u8 = @splat(0),
    hdmi_product_len: usize = 0,
    eld_numid: ?u32 = null,
    jack_numid: ?u32 = null,

    pub fn profileName(self: *const DeviceSpec) []const u8 {
        return self.profile_name[0..self.profile_name_len];
    }
    pub fn profileDesc(self: *const DeviceSpec) []const u8 {
        return self.profile_desc[0..self.profile_desc_len];
    }
    pub fn pcmId(self: *const DeviceSpec) []const u8 {
        return self.pcm_id[0..self.pcm_id_len];
    }
    pub fn pcmName(self: *const DeviceSpec) []const u8 {
        return self.pcm_name[0..self.pcm_name_len];
    }
    pub fn hdmiProduct(self: *const DeviceSpec) ?[]const u8 {
        return if (self.hdmi_product_len > 0) self.hdmi_product[0..self.hdmi_product_len] else null;
    }
};

pub const RouteSpec = struct {
    index: i32,
    device_id: i32,
    playback: bool,
    name: [64]u8 = @splat(0),
    name_len: usize = 0,
    desc: [96]u8 = @splat(0),
    desc_len: usize = 0,
    priority: i32,
    jack_numid: ?u32 = null,
    available: Availability = .unknown,
    mixer: MixerControls = .{},
    channels: u32 = 2,
    volumes: [2]f32 = .{ 1.0, 1.0 },
    mute: bool = false,
    save: bool = false,

    pub fn nameSlice(self: *const RouteSpec) []const u8 {
        return self.name[0..self.name_len];
    }
    pub fn descSlice(self: *const RouteSpec) []const u8 {
        return self.desc[0..self.desc_len];
    }
};

pub const ProfileSpec = struct {
    index: i32,
    name: [96]u8 = @splat(0),
    name_len: usize = 0,
    desc: [128]u8 = @splat(0),
    desc_len: usize = 0,
    priority: i32,
    /// Up to 2 logical device ids (e.g. one playback + one capture).
    devices: [2]i32 = .{ -1, -1 },
    n_devices: usize = 0,

    pub fn nameSlice(self: *const ProfileSpec) []const u8 {
        return self.name[0..self.name_len];
    }
    pub fn descSlice(self: *const ProfileSpec) []const u8 {
        return self.desc[0..self.desc_len];
    }
    pub fn deviceIds(self: *const ProfileSpec) []const i32 {
        return self.devices[0..self.n_devices];
    }
};

pub const Topology = struct {
    devices: std.ArrayList(DeviceSpec) = .empty,
    routes: std.ArrayList(RouteSpec) = .empty,
    profiles: std.ArrayList(ProfileSpec) = .empty,

    pub fn deinit(self: *Topology, a: std.mem.Allocator) void {
        self.devices.deinit(a);
        self.routes.deinit(a);
        self.profiles.deinit(a);
    }

    pub fn deviceById(self: *const Topology, id: i32) ?*const DeviceSpec {
        for (self.devices.items) |*dev| if (dev.id == id) return dev;
        return null;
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

fn setFixed(dest: []u8, text: []const u8) usize {
    const n = @min(dest.len, text.len);
    @memcpy(dest[0..n], text[0..n]);
    return n;
}

fn findElem(elements: []const Element, iface: c_int, exact_name: []const u8) ?Element {
    for (elements) |e| {
        if (e.iface == iface and std.mem.eql(u8, e.nameSlice(), exact_name)) return e;
    }
    return null;
}

fn findElemSuffix(elements: []const Element, iface: c_int, kind: c_int, suffix: []const u8) ?Element {
    for (elements) |e| {
        if (e.iface == iface and e.kind == kind and std.mem.endsWith(u8, e.nameSlice(), suffix)) return e;
    }
    return null;
}

fn findHdmiJack(elements: []const Element, pcm_device: u32) ?u32 {
    var pat1: [48]u8 = undefined;
    const s1 = std.fmt.bufPrint(&pat1, "HDMI/DP,pcm={d} Jack", .{pcm_device}) catch return null;
    for (elements) |e| {
        if (e.kind == abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN and std.mem.eql(u8, e.nameSlice(), s1)) return e.numid;
    }
    return null;
}

fn findEld(elements: []const Element, pcm_device: u32) ?u32 {
    for (elements) |e| {
        if (e.iface == abi.SNDRV_CTL_ELEM_IFACE_PCM and e.device == pcm_device and
            e.kind == abi.SNDRV_CTL_ELEM_TYPE_BYTES and std.mem.eql(u8, e.nameSlice(), "ELD"))
        {
            return e.numid;
        }
    }
    return null;
}

/// Builds the card's logical devices, routes and profiles from its ALSA PCMs
/// and control elements. Pure function so unit tests can exercise it without
/// real sound hardware.
pub fn buildTopology(a: std.mem.Allocator, pcms: []const PcmInfo, elements: []const Element) !Topology {
    var topo: Topology = .{};
    errdefer topo.deinit(a);

    // Profile 0 is always "off".
    {
        var off: ProfileSpec = .{ .index = 0, .priority = 0 };
        off.name_len = setFixed(&off.name, "off");
        off.desc_len = setFixed(&off.desc, "Off");
        try topo.profiles.append(a, off);
    }

    var primary_analog_out: ?i32 = null;
    var primary_analog_in: ?i32 = null;
    var primary_iec958_out: ?i32 = null;
    var hdmi_outs: [8]i32 = undefined;
    var hdmi_count: usize = 0;

    var next_dev_id: i32 = 0;
    var next_route_id: i32 = 0;

    const master_vol = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Master Playback Volume");
    const master_sw = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Master Playback Switch");
    const speaker_vol = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Speaker Playback Volume") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "PCM Playback Volume");
    // Only a speaker-specific switch may be muted for another route: the PCM
    // fallback feeds every output, so it serves as the speaker route's own switch.
    const speaker_only_sw = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Speaker Playback Switch");
    const speaker_sw = speaker_only_sw orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "PCM Playback Switch");
    const dac_sw = findElemSuffix(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN, " DAC Switch");
    const hp_vol = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Headphone Playback Volume") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Headset Playback Volume");
    const hp_sw = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Headphone Playback Switch") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Headset Playback Switch");
    const line_vol = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Line Out Playback Volume") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Front Playback Volume");
    const line_sw = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Line Out Playback Switch") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Front Playback Switch");
    const cap_vol = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Capture Volume") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Mic Capture Volume") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Digital Capture Volume");
    const cap_sw = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Capture Switch") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_MIXER, "Mic Capture Switch");

    const hp_jack = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_CARD, "Headphone Jack") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_CARD, "Front Headphone Jack") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_CARD, "Headphone Mic Jack");
    const line_jack = findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_CARD, "Line Out Jack") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_CARD, "Line Out Front Jack") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_CARD, "Rear Line Out Jack");
    // The single capture route covers a built-in mic too, so an external mic jack
    // only decides its availability on cards without one: a headset jack, or any
    // jack beside an "Internal Mic" control, would mark the built-in mic unplugged.
    const has_internal_mic = for (elements) |e| {
        if (std.mem.startsWith(u8, e.nameSlice(), "Internal Mic")) break true;
    } else false;
    const mic_jack = if (has_internal_mic) null else findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_CARD, "Mic Jack") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_CARD, "Front Mic Jack") orelse
        findElem(elements, abi.SNDRV_CTL_ELEM_IFACE_CARD, "Rear Mic Jack");

    for (pcms) |pcm| {
        const kind = classifyPcm(pcm.idSlice(), pcm.nameSlice());
        switch (kind) {
            .analog => {
                if (pcm.playback and primary_analog_out == null) {
                    const dev_id = next_dev_id;
                    next_dev_id += 1;
                    var dev: DeviceSpec = .{ .id = dev_id, .playback = true, .pcm_device = pcm.device, .kind = .analog };
                    dev.profile_name_len = setFixed(&dev.profile_name, "analog-stereo");
                    dev.profile_desc_len = setFixed(&dev.profile_desc, "Analog Stereo");
                    dev.pcm_id_len = setFixed(&dev.pcm_id, pcm.idSlice());
                    dev.pcm_name_len = setFixed(&dev.pcm_name, pcm.nameSlice());
                    try topo.devices.append(a, dev);
                    primary_analog_out = dev_id;

                    // Output routes: Speaker / Line Out / Headphones.
                    if (hp_jack != null or line_jack != null) {
                        // Built-in / HDA style multi-route analog output.
                        if (speaker_sw != null or speaker_vol != null or dac_sw != null or line_jack == null) {
                            var r: RouteSpec = .{
                                .index = next_route_id,
                                .device_id = dev_id,
                                .playback = true,
                                .priority = 100,
                                .available = .unknown,
                                .mixer = .{
                                    .master_vol = master_vol,
                                    .master_sw = master_sw,
                                    .vol = speaker_vol,
                                    .sw = speaker_sw,
                                    .extra_sw = dac_sw,
                                    .mute_others = .{ hp_sw, null, null, null },
                                },
                            };
                            next_route_id += 1;
                            r.name_len = setFixed(&r.name, "analog-output-speaker");
                            r.desc_len = setFixed(&r.desc, "Speakers");
                            try topo.routes.append(a, r);
                        }
                        if (line_jack) |jack| {
                            var r: RouteSpec = .{
                                .index = next_route_id,
                                .device_id = dev_id,
                                .playback = true,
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
                            };
                            next_route_id += 1;
                            r.name_len = setFixed(&r.name, "analog-output-lineout");
                            r.desc_len = setFixed(&r.desc, "Line Out");
                            try topo.routes.append(a, r);
                        }
                        if (hp_jack) |jack| {
                            var r: RouteSpec = .{
                                .index = next_route_id,
                                .device_id = dev_id,
                                .playback = true,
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
                            };
                            next_route_id += 1;
                            r.name_len = setFixed(&r.name, "analog-output-headphones");
                            r.desc_len = setFixed(&r.desc, "Headphones");
                            try topo.routes.append(a, r);
                        }
                    } else {
                        var r: RouteSpec = .{
                            .index = next_route_id,
                            .device_id = dev_id,
                            .playback = true,
                            .priority = 100,
                            .available = .unknown,
                            .mixer = .{
                                .master_vol = master_vol,
                                .master_sw = master_sw,
                                .vol = speaker_vol orelse hp_vol,
                                .sw = speaker_sw orelse hp_sw,
                                .extra_sw = dac_sw,
                            },
                        };
                        next_route_id += 1;
                        r.name_len = setFixed(&r.name, "analog-output");
                        r.desc_len = setFixed(&r.desc, "Analog Output");
                        try topo.routes.append(a, r);
                    }
                } else if (!pcm.playback and primary_analog_in == null) {
                    const dev_id = next_dev_id;
                    next_dev_id += 1;
                    var dev: DeviceSpec = .{ .id = dev_id, .playback = false, .pcm_device = pcm.device, .kind = .analog };
                    dev.profile_name_len = setFixed(&dev.profile_name, "analog-stereo");
                    dev.profile_desc_len = setFixed(&dev.profile_desc, "Analog Stereo");
                    dev.pcm_id_len = setFixed(&dev.pcm_id, pcm.idSlice());
                    dev.pcm_name_len = setFixed(&dev.pcm_name, pcm.nameSlice());
                    try topo.devices.append(a, dev);
                    primary_analog_in = dev_id;

                    var r: RouteSpec = .{
                        .index = next_route_id,
                        .device_id = dev_id,
                        .playback = false,
                        .priority = 87,
                        .jack_numid = if (mic_jack) |j| j.numid else null,
                        .available = .unknown,
                        .mixer = .{ .vol = cap_vol, .sw = cap_sw },
                    };
                    next_route_id += 1;
                    r.name_len = setFixed(&r.name, "analog-input-mic");
                    r.desc_len = setFixed(&r.desc, "Microphone");
                    try topo.routes.append(a, r);
                }
            },
            .hdmi => {
                if (!pcm.playback or hdmi_count >= hdmi_outs.len) continue;
                const dev_id = next_dev_id;
                next_dev_id += 1;
                const idx = hdmi_count;
                hdmi_outs[hdmi_count] = dev_id;
                hdmi_count += 1;
                var dev: DeviceSpec = .{
                    .id = dev_id,
                    .playback = true,
                    .pcm_device = pcm.device,
                    .kind = .hdmi,
                    .eld_numid = findEld(elements, pcm.device),
                    .jack_numid = findHdmiJack(elements, pcm.device),
                };
                var name_buf: [64]u8 = undefined;
                const pname = if (idx == 0) "hdmi-stereo" else (std.fmt.bufPrint(&name_buf, "hdmi-stereo-extra{d}", .{idx}) catch "hdmi-stereo");
                var desc_buf: [96]u8 = undefined;
                const pdesc = if (idx == 0) "Digital Stereo (HDMI)" else (std.fmt.bufPrint(&desc_buf, "Digital Stereo (HDMI {d})", .{idx + 1}) catch "Digital Stereo (HDMI)");
                dev.profile_name_len = setFixed(&dev.profile_name, pname);
                dev.profile_desc_len = setFixed(&dev.profile_desc, pdesc);
                dev.pcm_id_len = setFixed(&dev.pcm_id, pcm.idSlice());
                dev.pcm_name_len = setFixed(&dev.pcm_name, pcm.nameSlice());
                try topo.devices.append(a, dev);

                var r: RouteSpec = .{
                    .index = next_route_id,
                    .device_id = dev_id,
                    .playback = true,
                    .priority = 59 - @as(i32, @intCast(idx)),
                    .jack_numid = dev.jack_numid,
                    .available = if (dev.jack_numid != null) .no else .unknown,
                };
                next_route_id += 1;
                var rname_buf: [64]u8 = undefined;
                const rname = std.fmt.bufPrint(&rname_buf, "hdmi-output-{d}", .{idx}) catch "hdmi-output-0";
                r.name_len = setFixed(&r.name, rname);
                r.desc_len = setFixed(&r.desc, "HDMI / DisplayPort");
                try topo.routes.append(a, r);
            },
            .iec958 => {
                if (!pcm.playback or primary_iec958_out != null) continue;
                const dev_id = next_dev_id;
                next_dev_id += 1;
                var dev: DeviceSpec = .{ .id = dev_id, .playback = true, .pcm_device = pcm.device, .kind = .iec958 };
                dev.profile_name_len = setFixed(&dev.profile_name, "iec958-stereo");
                dev.profile_desc_len = setFixed(&dev.profile_desc, "Digital Stereo (IEC958)");
                dev.pcm_id_len = setFixed(&dev.pcm_id, pcm.idSlice());
                dev.pcm_name_len = setFixed(&dev.pcm_name, pcm.nameSlice());
                try topo.devices.append(a, dev);
                primary_iec958_out = dev_id;

                var r: RouteSpec = .{
                    .index = next_route_id,
                    .device_id = dev_id,
                    .playback = true,
                    .priority = 55,
                    .available = .unknown,
                };
                next_route_id += 1;
                r.name_len = setFixed(&r.name, "iec958-stereo-output");
                r.desc_len = setFixed(&r.desc, "Digital Output (S/PDIF)");
                try topo.routes.append(a, r);
            },
        }
    }

    var next_profile_id: i32 = 1;
    if (primary_analog_out) |out_id| {
        if (primary_analog_in) |in_id| {
            var p: ProfileSpec = .{ .index = next_profile_id, .priority = 6565, .devices = .{ out_id, in_id }, .n_devices = 2 };
            next_profile_id += 1;
            p.name_len = setFixed(&p.name, "output:analog-stereo+input:analog-stereo");
            p.desc_len = setFixed(&p.desc, "Analog Stereo Duplex");
            try topo.profiles.append(a, p);
        }
        var p: ProfileSpec = .{ .index = next_profile_id, .priority = 6500, .devices = .{ out_id, -1 }, .n_devices = 1 };
        next_profile_id += 1;
        p.name_len = setFixed(&p.name, "output:analog-stereo");
        p.desc_len = setFixed(&p.desc, "Analog Stereo Output");
        try topo.profiles.append(a, p);
    }
    for (hdmi_outs[0..hdmi_count], 0..) |out_id, idx| {
        const dev = topo.deviceById(out_id).?;
        const base_prio: i32 = 5900 - @as(i32, @intCast(idx)) * 100;
        if (primary_analog_in) |in_id| {
            var p: ProfileSpec = .{ .index = next_profile_id, .priority = base_prio + 65, .devices = .{ out_id, in_id }, .n_devices = 2 };
            next_profile_id += 1;
            var nbuf: [96]u8 = undefined;
            var dbuf: [128]u8 = undefined;
            p.name_len = setFixed(&p.name, std.fmt.bufPrint(&nbuf, "output:{s}+input:analog-stereo", .{dev.profileName()}) catch "output:hdmi-stereo+input:analog-stereo");
            p.desc_len = setFixed(&p.desc, std.fmt.bufPrint(&dbuf, "{s} Output + Analog Stereo Input", .{dev.profileDesc()}) catch "Digital Stereo (HDMI) Output + Analog Stereo Input");
            try topo.profiles.append(a, p);
        }
        var p: ProfileSpec = .{ .index = next_profile_id, .priority = base_prio, .devices = .{ out_id, -1 }, .n_devices = 1 };
        next_profile_id += 1;
        var nbuf: [96]u8 = undefined;
        var dbuf: [128]u8 = undefined;
        p.name_len = setFixed(&p.name, std.fmt.bufPrint(&nbuf, "output:{s}", .{dev.profileName()}) catch "output:hdmi-stereo");
        p.desc_len = setFixed(&p.desc, std.fmt.bufPrint(&dbuf, "{s} Output", .{dev.profileDesc()}) catch "Digital Stereo (HDMI) Output");
        try topo.profiles.append(a, p);
    }
    if (primary_iec958_out) |out_id| {
        var p: ProfileSpec = .{ .index = next_profile_id, .priority = 5500, .devices = .{ out_id, -1 }, .n_devices = 1 };
        next_profile_id += 1;
        p.name_len = setFixed(&p.name, "output:iec958-stereo");
        p.desc_len = setFixed(&p.desc, "Digital Stereo (IEC958) Output");
        try topo.profiles.append(a, p);
    }
    if (primary_analog_in) |in_id| {
        var p: ProfileSpec = .{ .index = next_profile_id, .priority = 65, .devices = .{ in_id, -1 }, .n_devices = 1 };
        next_profile_id += 1;
        p.name_len = setFixed(&p.name, "input:analog-stereo");
        p.desc_len = setFixed(&p.desc, "Analog Stereo Input");
        try topo.profiles.append(a, p);
    }

    return topo;
}

/// Refreshes jack availability and HDMI ELD monitor names from the kernel.
pub fn refreshHardwareState(control: *const Control, topo: *Topology) void {
    for (topo.devices.items) |*dev| {
        if (dev.eld_numid) |numid| {
            var buf: [128]u8 = undefined;
            if (control.readBytes(numid, &buf)) |n| {
                if (parseEldMonitorName(buf[0..n])) |product| {
                    dev.hdmi_product_len = setFixed(&dev.hdmi_product, product);
                } else {
                    dev.hdmi_product_len = 0;
                }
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

/// Applies `volumes` and `mute` to the route's hardware mixer controls (if any)
/// and returns the software residual volumes and mute flag to send to the
/// PipeWire adapter node.
pub fn applyMixer(control: *const Control, route: *const RouteSpec, volumes: []const f32, mute: bool) struct { soft_volumes: [2]f32, soft_mute: bool } {
    var soft: [2]f32 = .{ if (volumes.len > 0) volumes[0] else 1.0, if (volumes.len > 1) volumes[1] else if (volumes.len > 0) volumes[0] else 1.0 };
    var has_hw_mute = false;
    // Mute competing output switches (e.g. mute Speakers when Headphones are active).
    for (route.mixer.mute_others) |other| if (other) |sw| {
        control.writeBool(sw.numid, sw.count, false) catch {};
    };
    // Toggle mute switches (master + route-specific + SoundWire DAC switch).
    const unmuted = !mute;
    if (route.mixer.master_sw) |sw| {
        if (control.writeBool(sw.numid, sw.count, unmuted)) |_| {
            has_hw_mute = true;
        } else |_| {}
    }
    if (route.mixer.sw) |sw| {
        if (control.writeBool(sw.numid, sw.count, unmuted)) |_| {
            has_hw_mute = true;
        } else |_| {}
    }
    if (route.mixer.extra_sw) |sw| {
        if (control.writeBool(sw.numid, sw.count, unmuted)) |_| {
            has_hw_mute = true;
        } else |_| {}
    }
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
            soft = .{ if (volumes.len > 0) volumes[0] else 1.0, if (volumes.len > 1) volumes[1] else if (volumes.len > 0) volumes[0] else 1.0 };
        }
    }
    // Always keep soft_mute synchronized when muted so even hardware without a
    // mute switch (like HDMI or snd-dummy) is silent.
    return .{ .soft_volumes = soft, .soft_mute = if (has_hw_mute) mute else mute };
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

test "topology discovers HDA analog duplex, headphones/speaker routes, HDMI and SoundWire DAC switch" {
    const a = std.testing.allocator;
    var pcms = [_]PcmInfo{
        .{ .device = 0, .playback = true },
        .{ .device = 0, .playback = false },
        .{ .device = 3, .playback = true },
    };
    pcms[0].name_len = setFixed(&pcms[0].name, "ALC897 Analog");
    pcms[1].name_len = setFixed(&pcms[1].name, "ALC897 Analog");
    pcms[2].name_len = setFixed(&pcms[2].name, "HDMI 0");

    var elems = [_]Element{
        .{ .numid = 1, .iface = abi.SNDRV_CTL_ELEM_IFACE_MIXER, .device = 0, .index = 0, .kind = abi.SNDRV_CTL_ELEM_TYPE_INTEGER, .access = abi.SNDRV_CTL_ELEM_ACCESS_READ | abi.SNDRV_CTL_ELEM_ACCESS_WRITE, .count = 2, .min = 0, .max = 64 },
        .{ .numid = 2, .iface = abi.SNDRV_CTL_ELEM_IFACE_MIXER, .device = 0, .index = 0, .kind = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN, .access = abi.SNDRV_CTL_ELEM_ACCESS_READ | abi.SNDRV_CTL_ELEM_ACCESS_WRITE, .count = 2 },
        .{ .numid = 3, .iface = abi.SNDRV_CTL_ELEM_IFACE_MIXER, .device = 0, .index = 0, .kind = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN, .access = abi.SNDRV_CTL_ELEM_ACCESS_READ | abi.SNDRV_CTL_ELEM_ACCESS_WRITE, .count = 1 },
        .{ .numid = 4, .iface = abi.SNDRV_CTL_ELEM_IFACE_CARD, .device = 0, .index = 0, .kind = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN, .access = abi.SNDRV_CTL_ELEM_ACCESS_READ, .count = 1 },
        .{ .numid = 5, .iface = abi.SNDRV_CTL_ELEM_IFACE_CARD, .device = 0, .index = 0, .kind = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN, .access = abi.SNDRV_CTL_ELEM_ACCESS_READ, .count = 1 },
    };
    elems[0].name_len = setFixed(&elems[0].name, "Master Playback Volume");
    elems[1].name_len = setFixed(&elems[1].name, "Master Playback Switch");
    elems[2].name_len = setFixed(&elems[2].name, "rt1318-1 DAC Switch");
    elems[3].name_len = setFixed(&elems[3].name, "Headphone Jack");
    elems[4].name_len = setFixed(&elems[4].name, "HDMI/DP,pcm=3 Jack");

    var topo = try buildTopology(a, &pcms, &elems);
    defer topo.deinit(a);

    try std.testing.expectEqual(@as(usize, 3), topo.devices.items.len);
    // Profile 1 should be Analog Stereo Duplex and chosen as best.
    try std.testing.expectEqual(@as(i32, 1), topo.bestProfile());
    try std.testing.expectEqualStrings("output:analog-stereo+input:analog-stereo", topo.profiles.items[1].nameSlice());
    // Speaker route should capture the SoundWire DAC switch.
    try std.testing.expectEqualStrings("analog-output-speaker", topo.routes.items[0].nameSlice());
    try std.testing.expectEqual(@as(u32, 3), topo.routes.items[0].mixer.extra_sw.?.numid);
    // Headphone jack route should be present and inactive until plugged.
    try std.testing.expectEqualStrings("analog-output-headphones", topo.routes.items[1].nameSlice());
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

fn testElement(numid: u32, iface: c_int, kind: c_int, count: u32, name: []const u8) Element {
    var e: Element = .{ .numid = numid, .iface = iface, .device = 0, .index = 0, .kind = kind, .access = abi.SNDRV_CTL_ELEM_ACCESS_READ | abi.SNDRV_CTL_ELEM_ACCESS_WRITE, .count = count, .max = 64 };
    e.name_len = setFixed(&e.name, name);
    return e;
}

test "headphones never mute the shared PCM switch, and a headset jack leaves the built-in mic available" {
    const a = std.testing.allocator;
    var pcms = [_]PcmInfo{
        .{ .device = 0, .playback = true },
        .{ .device = 0, .playback = false },
    };
    pcms[0].name_len = setFixed(&pcms[0].name, "ALC256 Analog");
    pcms[1].name_len = setFixed(&pcms[1].name, "ALC256 Analog");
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

    try std.testing.expectEqualStrings("analog-output-speaker", topo.routes.items[0].nameSlice());
    try std.testing.expectEqual(@as(u32, 1), topo.routes.items[0].mixer.sw.?.numid);
    try std.testing.expectEqualStrings("analog-output-headphones", topo.routes.items[1].nameSlice());
    for (topo.routes.items[1].mixer.mute_others) |other| if (other) |sw| try std.testing.expect(sw.numid != 1);

    const mic = topo.routes.items[2];
    try std.testing.expectEqualStrings("analog-input-mic", mic.nameSlice());
    try std.testing.expect(mic.jack_numid == null);
    try std.testing.expect(topo.deviceAvailability(mic.device_id) != .no);
}

test "a plain mic jack decides availability only on cards without an internal mic" {
    const a = std.testing.allocator;
    var pcms = [_]PcmInfo{.{ .device = 0, .playback = false }};
    pcms[0].name_len = setFixed(&pcms[0].name, "USB Audio");
    const card = abi.SNDRV_CTL_ELEM_IFACE_CARD;
    const boolean = abi.SNDRV_CTL_ELEM_TYPE_BOOLEAN;

    const external = [_]Element{testElement(1, card, boolean, 1, "Mic Jack")};
    var desktop = try buildTopology(a, &pcms, &external);
    defer desktop.deinit(a);
    try std.testing.expectEqual(@as(?u32, 1), desktop.routes.items[0].jack_numid);

    const laptop = [_]Element{
        testElement(1, card, boolean, 1, "Mic Jack"),
        testElement(2, card, boolean, 1, "Internal Mic Phantom Jack"),
    };
    var built_in = try buildTopology(a, &pcms, &laptop);
    defer built_in.deinit(a);
    try std.testing.expect(built_in.routes.items[0].jack_numid == null);
}
