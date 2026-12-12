//! Native Linux input (evdev) and hotplug (NETLINK_KOBJECT_UEVENT) backend for
//! the compositor, replacing libinput and libudev. Reads keyboards, relative
//! mice, absolute pointers (e.g. VM tablets) and multitouch touchpads directly
//! from /dev/input/event* through kernel ioctls and structs.
const std = @import("std");
const linux = std.os.linux;
const mainloop = @import("desktop-loop");

const InputEvent = extern struct {
    sec: isize = 0,
    usec: isize = 0,
    type: u16 = 0,
    code: u16 = 0,
    value: i32 = 0,

    fn timeMs(self: InputEvent) u32 {
        const ms: i64 = @as(i64, self.sec) * 1000 + @divTrunc(@as(i64, self.usec), 1000);
        return @truncate(@as(u64, @bitCast(ms)));
    }

    fn timeUs(self: InputEvent) i64 {
        return @as(i64, self.sec) * 1_000_000 + @as(i64, self.usec);
    }
};

const AbsInfo = extern struct {
    value: i32 = 0,
    minimum: i32 = 0,
    maximum: i32 = 0,
    fuzz: i32 = 0,
    flat: i32 = 0,
    resolution: i32 = 0,
};

const EV_SYN: u16 = 0x00;
const EV_KEY: u16 = 0x01;
const EV_REL: u16 = 0x02;
const EV_ABS: u16 = 0x03;
const EV_LED: u16 = 0x11;

const SYN_REPORT: u16 = 0;
const SYN_DROPPED: u16 = 3;

const REL_X: u16 = 0x00;
const REL_Y: u16 = 0x01;
const REL_HWHEEL: u16 = 0x06;
const REL_WHEEL: u16 = 0x08;
const REL_WHEEL_HI_RES: u16 = 0x0b;
const REL_HWHEEL_HI_RES: u16 = 0x0c;

const ABS_X: u16 = 0x00;
const ABS_Y: u16 = 0x01;
const ABS_MT_SLOT: u16 = 0x2f;
const ABS_MT_POSITION_X: u16 = 0x35;
const ABS_MT_POSITION_Y: u16 = 0x36;
const ABS_MT_TOOL_TYPE: u16 = 0x37;
const ABS_MT_TRACKING_ID: u16 = 0x39;
const ABS_MT_PRESSURE: u16 = 0x3a;

const MT_TOOL_FINGER: i32 = 0;
const MT_TOOL_PALM: i32 = 2;

pub const KEY_ESC: u16 = 1;
const KEY_TAB: u16 = 15;
const KEY_LEFTCTRL: u16 = 29;
const KEY_LEFTSHIFT: u16 = 42;
const KEY_RIGHTSHIFT: u16 = 54;
const KEY_KPASTERISK: u16 = 55;
const KEY_LEFTALT: u16 = 56;
const KEY_CAPSLOCK: u16 = 58;
const KEY_F1: u16 = 59;
const KEY_RIGHTCTRL: u16 = 97;
const KEY_RIGHTALT: u16 = 100;
const KEY_LEFTMETA: u16 = 125;
const KEY_RIGHTMETA: u16 = 126;

const BTN_MOUSE: u16 = 0x110;
pub const BTN_LEFT: u16 = 0x110;
const BTN_RIGHT: u16 = 0x111;
const BTN_MIDDLE: u16 = 0x112;
const BTN_TASK: u16 = 0x117;
const BTN_TOOL_FINGER: u16 = 0x145;
const BTN_TOUCH: u16 = 0x14a;
const BTN_TOOL_DOUBLETAP: u16 = 0x14d;
const BTN_TOOL_TRIPLETAP: u16 = 0x14e;

const KEY_MAX: usize = 0x2ff;
const REL_MAX: usize = 0x0f;
const ABS_MAX: usize = 0x3f;
const INPUT_PROP_MAX: usize = 0x1f;

const INPUT_PROP_DIRECT: u16 = 0x01;
const INPUT_PROP_BUTTONPAD: u16 = 0x02;
const INPUT_PROP_TOPBUTTONPAD: u16 = 0x04;
const INPUT_PROP_POINTING_STICK: u16 = 0x05;

const LED_NUML: u16 = 0x00;
const LED_CAPSL: u16 = 0x01;
const LED_SCROLLL: u16 = 0x02;

pub const led_num_lock: u32 = 1 << 0;
pub const led_caps_lock: u32 = 1 << 1;
const led_scroll_lock: u32 = 1 << 2;

const axis_vertical: u32 = 0;
const axis_horizontal: u32 = 1;

fn ioc(dir: u32, kind: u8, nr: u8, size: u32) u32 {
    return (dir << 30) | (size << 16) | (@as(u32, kind) << 8) | nr;
}
fn eviocgbit(ev: u8, len: u32) u32 {
    return ioc(2, 'E', 0x20 + ev, len);
}
fn eviocgabs(abs: u8) u32 {
    return ioc(2, 'E', 0x40 + abs, @sizeOf(AbsInfo));
}
fn eviocgprop(len: u32) u32 {
    return ioc(2, 'E', 0x09, len);
}
const eviocsclockid: u32 = ioc(1, 'E', 0xa0, @sizeOf(i32));

fn bitSet(bits: []const u8, bit: usize) bool {
    const byte = bit >> 3;
    if (byte >= bits.len) return false;
    return (bits[byte] & (@as(u8, 1) << @intCast(bit & 7))) != 0;
}

const Uevent = struct {
    action: []const u8 = "",
    subsystem: []const u8 = "",
    devname: []const u8 = "",

    pub fn parse(packet: []const u8) Uevent {
        var event: Uevent = .{};
        var it = std.mem.splitScalar(u8, packet, 0);
        while (it.next()) |line| {
            inline for (.{ .{ "ACTION=", "action" }, .{ "SUBSYSTEM=", "subsystem" }, .{ "DEVNAME=", "devname" } }) |key| {
                if (std.mem.startsWith(u8, line, key[0])) @field(event, key[1]) = line[key[0].len..];
            }
        }
        return event;
    }
};

pub const UeventMonitor = struct {
    fd: linux.fd_t,

    pub fn open() !UeventMonitor {
        const rc = linux.socket(linux.AF.NETLINK, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, linux.NETLINK.KOBJECT_UEVENT);
        if (linux.errno(rc) != .SUCCESS) return error.NetlinkFailed;
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);
        var address = linux.sockaddr.nl{ .pid = 0, .groups = 1 };
        if (linux.errno(linux.bind(fd, @ptrCast(&address), @sizeOf(@TypeOf(address)))) != .SUCCESS) return error.NetlinkBindFailed;
        return .{ .fd = fd };
    }

    pub fn close(self: *UeventMonitor) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.fd = -1;
    }

    pub fn receive(self: *const UeventMonitor, buffer: []u8) ?Uevent {
        while (true) {
            var sender = linux.sockaddr.nl{ .pid = 0, .groups = 0 };
            var size: linux.socklen_t = @sizeOf(@TypeOf(sender));
            const rc = linux.recvfrom(self.fd, buffer.ptr, buffer.len, linux.MSG.DONTWAIT, @ptrCast(&sender), &size);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (size < @sizeOf(@TypeOf(sender)) or sender.pid != 0) continue;
                    return Uevent.parse(buffer[0..@intCast(rc)]);
                },
                .INTR => continue,
                else => return null,
            }
        }
    }
};

const ScrollSource = enum { wheel, finger };

pub const Event = union(enum) {
    key: struct { time: u32, code: u32, pressed: bool },
    motion: struct { time: u32, dx: f64, dy: f64 },
    motion_absolute: struct { time: u32, x: f64, y: f64 },
    button: struct { time: u32, button: u32, pressed: bool },
    scroll: struct {
        time: u32,
        axis: u32,
        value: f64,
        value120: ?i32,
        source: ScrollSource,
        inverted: bool,
        stop: bool,
    },
    frame: struct { time: u32 },
};

const EventHandler = *const fn (user_data: ?*anyopaque, event: Event) void;

pub const Sink = struct {
    handler: EventHandler,
    user_data: ?*anyopaque,

    fn emit(self: Sink, event: Event) void {
        self.handler(self.user_data, event);
    }

    fn emitScroll(self: Sink, time: u32, axis: u32, value: f64, value120: ?i32, source: ScrollSource, stop: bool) void {
        self.emit(.{ .scroll = .{ .time = time, .axis = axis, .value = value, .value120 = value120, .source = source, .inverted = source == .finger, .stop = stop } });
    }
};

pub const Interface = struct {
    open_restricted: *const fn (path: [*:0]const u8, user_data: ?*anyopaque) ?linux.fd_t,
    close_restricted: *const fn (fd: linux.fd_t, user_data: ?*anyopaque) void,
    event: EventHandler,
    frame: *const fn (user_data: ?*anyopaque) void,
};

const max_slots = 10;

const ScrollLock = struct {
    active_h: bool = false,
    active_v: bool = false,
    duration_h: i64 = 0,
    duration_v: i64 = 0,
    vector_x: f64 = 0,
    vector_y: f64 = 0,
    time_prev: i64 = 0,

    const active_threshold: i64 = 100_000;
    const inactive_threshold: i64 = 50_000;
    const event_timeout: i64 = 100_000;
    const degree_75 = 3.73;
    const degree_60 = 1.73;
    const degree_30 = 0.57;
    const degree_15 = 0.27;
    const min_vector = 0.15;

    fn apply(self: *ScrollLock, dx_mm: f64, dy_mm: f64, now_us: i64) [2]f64 {
        if (self.active_h and self.active_v) return .{ dx_mm, dy_mm };

        var tdelta: i64 = if (self.time_prev != 0) now_us - self.time_prev else 0;
        if (tdelta > event_timeout or tdelta < 0) tdelta = 0;
        self.time_prev = now_us;

        var decay: f64 = 0;
        if (tdelta > 0) {
            const t: f64 = @floatFromInt(tdelta);
            const timeout: f64 = @floatFromInt(event_timeout);
            decay = if (t <= 0.33 * timeout) (timeout / 2.0 - t) / (timeout / 2.0) else (timeout - t) / (timeout * 2.0);
        }
        self.vector_x = self.vector_x * decay + dx_mm;
        self.vector_y = self.vector_y * decay + dy_mm;
        const length = std.math.hypot(self.vector_x, self.vector_y);
        const slope = if (self.vector_x != 0) @abs(self.vector_y / self.vector_x) else std.math.inf(f64);

        if (slope >= degree_30 and length > min_vector) {
            self.duration_v = @min(self.duration_v + tdelta, active_threshold);
            if (slope >= degree_75) self.duration_h = @max(self.duration_h - tdelta, 0);
        }
        if (slope < degree_60 and length > min_vector) {
            self.duration_h = @min(self.duration_h + tdelta, active_threshold);
            if (slope < degree_15) self.duration_v = @max(self.duration_v - tdelta, 0);
        }
        if (self.duration_h == active_threshold) {
            self.active_h = true;
            if (self.duration_v < inactive_threshold) self.active_v = false;
        }
        if (self.duration_v == active_threshold) {
            self.active_v = true;
            if (self.duration_h < inactive_threshold) self.active_h = false;
        }
        if (length > 5.0 and slope < degree_60 and slope >= degree_30) {
            self.active_h = true;
            self.active_v = true;
        }

        var out: [2]f64 = .{ dx_mm, dy_mm };
        if (self.active_v and !self.active_h) out[0] = 0;
        if (self.active_h and !self.active_v) out[1] = 0;
        if (!self.active_h and !self.active_v) {
            if (slope >= degree_60) out[0] = 0;
            if (slope < degree_30) out[1] = 0;
        }
        return out;
    }
};

const PointerAccel = struct {
    pub const Profile = enum { mouse, touchpad };

    const history_len = 16;
    const motion_timeout_us: i64 = 1_000_000;
    const max_velocity_window_us: i64 = 300_000;
    const max_velocity_diff: f64 = 1.0;
    const default_dt_ms: f64 = 10.0;

    const threshold: f64 = 0.4;
    const max_accel: f64 = 2.0;
    const incline: f64 = 1.1;

    const dpi_per_mm: f64 = 1000.0 / 25.4;
    const tp_magic_slowdown: f64 = 0.2968;
    const tp_baseline: f64 = 0.9;
    const tp_threshold_mm_s: f64 = 130.0;

    const Sample = struct {
        dx: f64 = 0,
        dy: f64 = 0,
        time_us: i64 = 0,
    };

    kind: Profile = .mouse,
    samples: [history_len]Sample = @splat(.{}),
    head: usize = 0,
    count: usize = 0,
    last_velocity: f64 = 0,
    last_us: ?i64 = null,

    pub fn reset(self: *PointerAccel) void {
        self.* = .{ .kind = self.kind };
    }

    pub fn restart(self: *PointerAccel, now_us: i64) void {
        self.last_us = now_us;
    }

    pub fn profile(speed_ms: f64) f64 {
        const s1 = @min(1.0, 0.3 + speed_ms * 10.0);
        const s2 = 1.0 + (speed_ms - threshold) * incline;
        return @min(max_accel, if (s2 > 1.0) s2 else s1);
    }

    fn touchpadProfile(speed_ms: f64) f64 {
        const speed_mm_s = speed_ms * 25.4;
        const factor = if (speed_mm_s < 7.0)
            @min(tp_baseline, 0.3 + speed_mm_s * 0.1)
        else if (speed_mm_s < tp_threshold_mm_s)
            tp_baseline
        else blk: {
            const v = @min(speed_mm_s, tp_threshold_mm_s * 4.0);
            break :blk 0.0025 * (v / tp_threshold_mm_s) * (v - tp_threshold_mm_s) + tp_baseline;
        };
        return factor * tp_magic_slowdown;
    }

    fn evalProfile(self: *const PointerAccel, speed_ms: f64) f64 {
        return switch (self.kind) {
            .mouse => profile(speed_ms),
            .touchpad => touchpadProfile(speed_ms),
        };
    }

    fn velocityMs(self: *const PointerAccel, dx: f64, dy: f64, now_us: i64) f64 {
        var sum_dx = dx;
        var sum_dy = dy;
        var initial_velocity: f64 = 0;
        var result: f64 = 0;
        var have_initial = false;

        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const idx = (self.head + history_len - 1 - i) % history_len;
            const s = self.samples[idx];
            const dt_us = now_us - s.time_us;
            if (dt_us <= 0) {
                sum_dx += s.dx;
                sum_dy += s.dy;
                continue;
            }
            if (dt_us > motion_timeout_us) break;
            if (have_initial and dt_us > max_velocity_window_us) break;

            const dt_ms = @as(f64, @floatFromInt(dt_us)) / 1000.0;
            const v = std.math.hypot(sum_dx, sum_dy) / dt_ms;
            if (!have_initial) {
                initial_velocity = v;
                result = v;
                have_initial = true;
            } else {
                if (@abs(initial_velocity - v) > max_velocity_diff) break;
                result = v;
            }

            const dot = dx * s.dx + dy * s.dy;
            const mag = std.math.hypot(dx, dy) * std.math.hypot(s.dx, s.dy);
            if (mag > 0 and dot < mag * 0.707) break;

            sum_dx += s.dx;
            sum_dy += s.dy;
        }

        if (!have_initial) {
            return std.math.hypot(sum_dx, sum_dy) / default_dt_ms;
        }
        return result;
    }

    pub fn apply(self: *PointerAccel, dx: f64, dy: f64, now_us: i64) [2]f64 {
        if (self.kind == .touchpad) return self.applyInstant(dx, dy, now_us);
        const prev_time = if (self.count > 0) self.samples[(self.head + history_len - 1) % history_len].time_us else 0;
        const timed_out = self.count == 0 or now_us <= prev_time or (now_us - prev_time) > motion_timeout_us;
        const v = self.velocityMs(dx, dy, now_us);
        const v_prev = if (timed_out) v else self.last_velocity;
        const v_mid = (v_prev + v) * 0.5;
        const factor = (self.evalProfile(v_prev) + 4.0 * self.evalProfile(v_mid) + self.evalProfile(v)) / 6.0;

        self.samples[self.head] = .{ .dx = dx, .dy = dy, .time_us = now_us };
        self.head = (self.head + 1) % history_len;
        if (self.count < history_len) self.count += 1;
        self.last_velocity = v;

        return .{ dx * factor, dy * factor };
    }

    fn applyInstant(self: *PointerAccel, dx: f64, dy: f64, now_us: i64) [2]f64 {
        const dt_us: ?i64 = if (self.last_us) |last|
            (if (now_us < last) null else @min(now_us - last, motion_timeout_us))
        else
            motion_timeout_us;
        const v = if (dt_us) |dt| std.math.hypot(dx, dy) / (@as(f64, @floatFromInt(dt + 1)) / 1000.0) else 0;
        const v_prev = self.last_velocity;
        const factor = (self.evalProfile(v_prev) + 4.0 * self.evalProfile((v_prev + v) * 0.5) + self.evalProfile(v)) / 6.0;
        self.last_us = now_us;
        self.last_velocity = v;
        return .{ dx * factor, dy * factor };
    }
};

const PalmState = enum {
    none,
    edge,
    typing,
    trackpoint,
    tool_palm,
    pressure,
};

const KeyboardDwt = struct {
    const timeout_short_us: i64 = 200_000;
    const timeout_long_us: i64 = 500_000;

    mod_mask: u8 = 0,
    typing_keys: u64 = 0,
    active_until_us: i64 = 0,
    last_press_us: i64 = 0,

    fn nonShiftModBit(code: u16) ?u8 {
        return switch (code) {
            KEY_LEFTCTRL => 1 << 0,
            KEY_RIGHTCTRL => 1 << 1,
            KEY_LEFTALT => 1 << 2,
            KEY_RIGHTALT => 1 << 3,
            KEY_LEFTMETA => 1 << 4,
            KEY_RIGHTMETA => 1 << 5,
            KEY_TAB => 1 << 6,
            else => null,
        };
    }

    fn shouldIgnoreKey(code: u16) bool {
        return switch (code) {
            0, KEY_ESC, KEY_KPASTERISK, KEY_LEFTSHIFT, KEY_RIGHTSHIFT, KEY_CAPSLOCK => true,
            else => code >= KEY_F1,
        };
    }

    fn releaseKeys(self: *KeyboardDwt) void {
        self.mod_mask = 0;
        self.typing_keys = 0;
    }

    pub fn isActive(self: *const KeyboardDwt, now_us: i64) bool {
        return self.typing_keys != 0 or now_us < self.active_until_us;
    }

    fn processKey(self: *KeyboardDwt, code: u16, value: i32, now_us: i64) bool {
        if (value != 0 and value != 1) return false;
        const pressed = value == 1;

        if (nonShiftModBit(code)) |bit| {
            if (pressed) self.mod_mask |= bit else self.mod_mask &= ~bit;
            return false;
        }
        if (shouldIgnoreKey(code)) return false;

        const bit_mask = @as(u64, 1) << @intCast(code);

        if (pressed) {
            if (self.mod_mask != 0) return false;
            const timeout = if (self.isActive(now_us)) timeout_long_us else timeout_short_us;
            self.typing_keys |= bit_mask;
            self.active_until_us = now_us + timeout;
            self.last_press_us = now_us;
            return true;
        } else {
            if ((self.typing_keys & bit_mask) == 0) return false;
            if (now_us >= self.active_until_us) {
                const steps = @divFloor(now_us - self.active_until_us, timeout_long_us);
                self.last_press_us = self.active_until_us + steps * timeout_long_us;
                self.active_until_us = self.last_press_us + timeout_long_us;
            }
            self.typing_keys &= ~bit_mask;
            return true;
        }
    }
};

const TrackpointActivity = struct {
    const timeout_us: i64 = 300_000;
    const min_events: u32 = 3;

    frame_motion: bool = false,
    event_count: u32 = 0,
    last_event_us: i64 = 0,

    fn processEvent(self: *TrackpointActivity, ev: InputEvent) bool {
        if (ev.type == EV_REL and (ev.code == REL_X or ev.code == REL_Y) and ev.value != 0) {
            self.frame_motion = true;
            return false;
        }
        if (ev.type != EV_SYN or ev.code != SYN_REPORT or !self.frame_motion) return false;
        self.frame_motion = false;
        const now_us = ev.timeUs();
        if (now_us - self.last_event_us >= timeout_us) self.event_count = 0;
        self.last_event_us = now_us;
        self.event_count +|= 1;
        return self.event_count >= min_events;
    }
};

pub const Activity = struct {
    dwt: KeyboardDwt = .{},
    trackpoint_until_us: i64 = 0,
    trackpoint_last_us: i64 = 0,

    const idle: Activity = .{};

    fn trackpointMoved(self: *Activity, now_us: i64) void {
        self.trackpoint_until_us = now_us + TrackpointActivity.timeout_us;
        self.trackpoint_last_us = now_us;
    }
};

const PalmTrack = struct {
    state: PalmState = .none,
    is_new: bool = false,
    time_us: i64 = 0,
    first_x: i32 = 0,
    first_y: i32 = 0,
};

const TouchSlot = struct {
    tracking_id: i32 = -1,
    x: i32 = 0,
    y: i32 = 0,
    prev_x: i32 = 0,
    prev_y: i32 = 0,
    have_pos: bool = false,
    have_prev: bool = false,
    palm: PalmTrack = .{},
    tool_type: i32 = MT_TOOL_FINGER,
    pressure: i32 = 0,
};

pub const Device = struct {
    const palm_edge_timeout_us: i64 = 200_000;

    fd: linux.fd_t,
    path_buf: [64]u8 = @splat(0),
    source: u32 = 0,
    context: ?*Context = null,

    is_keyboard: bool = false,
    has_leds: bool = false,
    is_relative: bool = false,
    is_pointing_stick: bool = false,
    has_hi_res_wheel: bool = false,
    has_hi_res_hwheel: bool = false,
    is_absolute: bool = false,
    is_touchpad: bool = false,
    is_mt: bool = false,
    is_buttonpad: bool = false,
    has_topbuttons: bool = false,
    has_mt_pressure: bool = false,

    abs_x: AbsInfo = .{},
    abs_y: AbsInfo = .{},
    palm_edges: PalmEdges = .{},

    rel: Rel = .{},
    rel_accel: PointerAccel = .{},

    cur_abs_x: i32 = 0,
    cur_abs_y: i32 = 0,
    abs_dirty: bool = false,

    slots: [max_slots]TouchSlot = @splat(.{}),
    current_slot: usize = 0,
    st_fingers: u8 = 0,
    prev_active_fingers: u8 = 0,
    scrolling_v: bool = false,
    scrolling_h: bool = false,
    scroll_lock: ScrollLock = .{},
    touch_accel: PointerAccel = .{ .kind = .touchpad },
    activity: *const Activity = &Activity.idle,
    stick_activity: TrackpointActivity = .{},
    clickpad_button: ?u16 = null,

    const Rel = struct {
        dx: i32 = 0,
        dy: i32 = 0,
        wheel: i32 = 0,
        hwheel: i32 = 0,
        wheel_hi: i32 = 0,
        hwheel_hi: i32 = 0,
    };

    pub fn path(self: *const Device) []const u8 {
        return std.mem.sliceTo(&self.path_buf, 0);
    }

    pub fn probe(fd: linux.fd_t, dev_path: []const u8) Device {
        var dev: Device = .{ .fd = fd };
        const n = @min(dev_path.len, dev.path_buf.len - 1);
        @memcpy(dev.path_buf[0..n], dev_path[0..n]);

        var clock_id: i32 = @intCast(@backingInt(linux.CLOCK.MONOTONIC));
        _ = linux.ioctl(fd, eviocsclockid, @intFromPtr(&clock_id));

        var ev_bits: [4]u8 = @splat(0);
        var key_bits: [(KEY_MAX / 8) + 1]u8 = @splat(0);
        var rel_bits: [(REL_MAX / 8) + 1]u8 = @splat(0);
        var abs_bits: [(ABS_MAX / 8) + 1]u8 = @splat(0);
        var prop_bits: [(INPUT_PROP_MAX / 8) + 1]u8 = @splat(0);

        _ = linux.ioctl(fd, eviocgbit(0, ev_bits.len), @intFromPtr(&ev_bits));
        if (bitSet(&ev_bits, EV_KEY)) _ = linux.ioctl(fd, eviocgbit(EV_KEY, key_bits.len), @intFromPtr(&key_bits));
        if (bitSet(&ev_bits, EV_REL)) _ = linux.ioctl(fd, eviocgbit(EV_REL, rel_bits.len), @intFromPtr(&rel_bits));
        if (bitSet(&ev_bits, EV_ABS)) _ = linux.ioctl(fd, eviocgbit(EV_ABS, abs_bits.len), @intFromPtr(&abs_bits));
        _ = linux.ioctl(fd, eviocgprop(prop_bits.len), @intFromPtr(&prop_bits));

        dev.has_leds = bitSet(&ev_bits, EV_LED);
        dev.is_buttonpad = bitSet(&prop_bits, INPUT_PROP_BUTTONPAD);
        dev.has_topbuttons = bitSet(&prop_bits, INPUT_PROP_TOPBUTTONPAD);
        dev.is_pointing_stick = bitSet(&prop_bits, INPUT_PROP_POINTING_STICK);

        if (bitSet(&ev_bits, EV_KEY)) {
            for (1..256) |code| {
                if (bitSet(&key_bits, code)) {
                    dev.is_keyboard = true;
                    break;
                }
            }
        }

        if (bitSet(&ev_bits, EV_REL) and bitSet(&rel_bits, REL_X) and bitSet(&rel_bits, REL_Y)) {
            dev.is_relative = true;
            dev.has_hi_res_wheel = bitSet(&rel_bits, REL_WHEEL_HI_RES);
            dev.has_hi_res_hwheel = bitSet(&rel_bits, REL_HWHEEL_HI_RES);
        }

        const has_mt = bitSet(&ev_bits, EV_ABS) and bitSet(&abs_bits, ABS_MT_POSITION_X) and bitSet(&abs_bits, ABS_MT_POSITION_Y);
        const has_st_abs = bitSet(&ev_bits, EV_ABS) and bitSet(&abs_bits, ABS_X) and bitSet(&abs_bits, ABS_Y);
        const is_direct = bitSet(&prop_bits, INPUT_PROP_DIRECT);
        const has_finger = bitSet(&key_bits, BTN_TOOL_FINGER);

        if ((has_mt or has_st_abs) and has_finger and !is_direct) {
            dev.is_touchpad = true;
            dev.is_mt = has_mt and bitSet(&abs_bits, ABS_MT_SLOT) and bitSet(&abs_bits, ABS_MT_TRACKING_ID);
            if (dev.is_mt) {
                dev.readAxes(ABS_MT_POSITION_X, ABS_MT_POSITION_Y);
                dev.has_mt_pressure = bitSet(&abs_bits, ABS_MT_PRESSURE);
                dev.syncSlots();
            } else {
                dev.readAxes(ABS_X, ABS_Y);
            }
            dev.palm_edges = dev.palmEdges();
        } else if (has_st_abs and !has_finger) {
            dev.is_absolute = true;
            dev.readAxes(ABS_X, ABS_Y);
            dev.cur_abs_x = dev.abs_x.value;
            dev.cur_abs_y = dev.abs_y.value;
        }

        return dev;
    }

    fn readAxes(self: *Device, x_code: u8, y_code: u8) void {
        _ = linux.ioctl(self.fd, eviocgabs(x_code), @intFromPtr(&self.abs_x));
        _ = linux.ioctl(self.fd, eviocgabs(y_code), @intFromPtr(&self.abs_y));
    }

    fn setLeds(self: *const Device, leds: u32) void {
        if (!self.is_keyboard or !self.has_leds or self.fd < 0) return;
        const events = [_]InputEvent{
            .{ .type = EV_LED, .code = LED_NUML, .value = @intFromBool(leds & led_num_lock != 0) },
            .{ .type = EV_LED, .code = LED_CAPSL, .value = @intFromBool(leds & led_caps_lock != 0) },
            .{ .type = EV_LED, .code = LED_SCROLLL, .value = @intFromBool(leds & led_scroll_lock != 0) },
            .{ .type = EV_SYN, .code = SYN_REPORT, .value = 0 },
        };
        const bytes = std.mem.asBytes(&events);
        _ = linux.write(self.fd, bytes.ptr, bytes.len);
    }

    fn syncSlots(self: *Device) void {
        if (!self.is_mt or self.fd < 0) return;
        var slot_info: AbsInfo = .{};
        if (linux.errno(linux.ioctl(self.fd, eviocgabs(ABS_MT_SLOT), @intFromPtr(&slot_info))) != .SUCCESS) return;
        const num_slots: usize = @intCast(std.math.clamp(slot_info.maximum + 1, 0, max_slots));
        const codes = [_]u16{ ABS_MT_TRACKING_ID, ABS_MT_POSITION_X, ABS_MT_POSITION_Y, ABS_MT_TOOL_TYPE, ABS_MT_PRESSURE };
        for (codes) |code| {
            var request: extern struct { code: u32, values: [max_slots]i32 } = .{ .code = code, .values = @splat(0) };
            const rc = linux.ioctl(self.fd, linux.IOCTL.IOR('E', 0x0a, @TypeOf(request)), @intFromPtr(&request));
            if (linux.errno(rc) != .SUCCESS) continue;
            for (self.slots[0..num_slots], request.values[0..num_slots]) |*slot, value| switch (code) {
                ABS_MT_TRACKING_ID => {
                    slot.tracking_id = value;
                    slot.have_pos = value >= 0;
                    slot.palm = .{ .is_new = value >= 0 };
                },
                ABS_MT_POSITION_X => slot.x = value,
                ABS_MT_POSITION_Y => slot.y = value,
                ABS_MT_TOOL_TYPE => slot.tool_type = value,
                ABS_MT_PRESSURE => slot.pressure = value,
                else => unreachable,
            };
        }
    }

    fn resetTouch(self: *Device, time: u32, sink: Sink) void {
        for (&self.slots) |*slot| slot.* = .{ .x = slot.x, .y = slot.y, .tool_type = slot.tool_type, .pressure = slot.pressure };
        self.syncSlots();
        self.st_fingers = 0;
        self.prev_active_fingers = 0;
        self.touch_accel.reset();
        self.endScroll(time, sink);
    }

    fn endScroll(self: *Device, time: u32, sink: Sink) void {
        self.scroll_lock = .{};
        if (self.scrolling_v) {
            self.scrolling_v = false;
            sink.emitScroll(time, axis_vertical, 0, null, .finger, true);
        }
        if (self.scrolling_h) {
            self.scrolling_h = false;
            sink.emitScroll(time, axis_horizontal, 0, null, .finger, true);
        }
    }

    const PalmEdges = struct {
        left: i32 = std.math.minInt(i32),
        right: i32 = std.math.maxInt(i32),
        upper: i32 = std.math.minInt(i32),

        fn inSideEdge(edges: PalmEdges, x: i32) bool {
            return x < edges.left or x > edges.right;
        }

        fn inTopEdge(edges: PalmEdges, y: i32) bool {
            return y < edges.upper;
        }

        fn contains(edges: PalmEdges, x: i32, y: i32) bool {
            return edges.inSideEdge(x) or edges.inTopEdge(y);
        }
    };

    fn palmEdges(self: *const Device) PalmEdges {
        const span_x = self.abs_x.maximum - self.abs_x.minimum;
        const span_y = self.abs_y.maximum - self.abs_y.minimum;
        if (span_x <= 0 or span_y <= 0) return .{};
        const res_x = resolution(self.abs_x);
        const res_y = resolution(self.abs_y);
        const width_mm = @as(f64, @floatFromInt(span_x)) / res_x;
        const height_mm = @as(f64, @floatFromInt(span_y)) / res_y;
        if (width_mm < 70.0) return .{};
        const edge_x: i32 = @intFromFloat(@round(@min(width_mm * 0.08, 8.0) * res_x));
        var edges: PalmEdges = .{
            .left = self.abs_x.minimum + edge_x,
            .right = self.abs_x.maximum - edge_x,
        };
        if (!self.has_topbuttons and height_mm > 55.0) {
            edges.upper = self.abs_y.minimum + @as(i32, @intFromFloat(@round(height_mm * 0.05 * res_y)));
        }
        return edges;
    }

    const dir_n: u8 = 1 << 0;
    const dir_ne: u8 = 1 << 1;
    const dir_e: u8 = 1 << 2;
    const dir_se: u8 = 1 << 3;
    const dir_s: u8 = 1 << 4;
    const dir_sw: u8 = 1 << 5;
    const dir_w: u8 = 1 << 6;
    const dir_nw: u8 = 1 << 7;

    fn xyDirection(x: f64, y: f64) u8 {
        if (@abs(x) < 2.0 and @abs(y) < 2.0) {
            if (x > 0 and y > 0) return dir_s | dir_se | dir_e;
            if (x > 0 and y < 0) return dir_n | dir_ne | dir_e;
            if (x < 0 and y > 0) return dir_s | dir_sw | dir_w;
            if (x < 0 and y < 0) return dir_n | dir_nw | dir_w;
            if (x > 0) return dir_ne | dir_e | dir_se;
            if (x < 0) return dir_nw | dir_w | dir_sw;
            if (y > 0) return dir_se | dir_s | dir_sw;
            if (y < 0) return dir_ne | dir_n | dir_nw;
            return 0;
        }
        var r = std.math.atan2(y, x);
        r = @mod(r + 2.5 * std.math.pi, 2.0 * std.math.pi);
        r *= 4.0 / std.math.pi;
        const d1: u3 = @intCast(@as(u32, @intFromFloat(r + 0.9)) % 8);
        const d2: u3 = @intCast(@as(u32, @intFromFloat(r + 0.1)) % 8);
        return (@as(u8, 1) << d1) | (@as(u8, 1) << d2);
    }

    fn palmMovedOutOfEdge(self: *const Device, edges: PalmEdges, t: *const PalmTrack, x: i32, y: i32, now_us: i64) bool {
        if (now_us >= t.time_us + palm_edge_timeout_us or edges.contains(x, y)) return false;
        const directions: u8 = if (edges.inSideEdge(t.first_x))
            dir_ne | dir_e | dir_se | dir_sw | dir_w | dir_nw
        else if (edges.inTopEdge(t.first_y))
            dir_s | dir_se | dir_sw
        else
            0;
        if (directions == 0) return false;
        const dx_mm = @as(f64, @floatFromInt(x - t.first_x)) / resolution(self.abs_x);
        const dy_mm = @as(f64, @floatFromInt(y - t.first_y)) / resolution(self.abs_y);
        const dirs = xyDirection(dx_mm, dy_mm);
        return (dirs & directions) != 0 and (dirs & ~directions) == 0;
    }

    const palm_pressure_threshold: i32 = 130;

    fn isPalmPressure(self: *const Device, pressure: i32) bool {
        return self.has_mt_pressure and pressure > palm_pressure_threshold;
    }

    fn stopActions(self: *Device, time: u32, sink: Sink) void {
        if (self.clickpad_button != null) return;
        self.touch_accel.reset();
        self.endScroll(time, sink);
    }

    fn motionSuppressed(self: *const Device, now_us: i64) bool {
        if (self.clickpad_button != null) return false;
        return self.activity.dwt.isActive(now_us) or now_us < self.activity.trackpoint_until_us;
    }

    fn classifyPalm(self: *const Device, t: *PalmTrack, x: i32, y: i32, tool_type: i32, pressure: i32, other_finger: bool, now_us: i64) bool {
        const was_palm = t.state != .none;
        const begin = t.is_new;
        if (begin) {
            t.is_new = false;
            t.time_us = now_us;
            t.first_x = x;
            t.first_y = y;
        }

        if ((t.state == .none or t.state == .pressure) and self.isPalmPressure(pressure)) t.state = .pressure;
        if (t.state == .pressure) return false;

        if (begin and self.activity.dwt.isActive(now_us)) {
            t.state = .typing;
            return false;
        }
        if (t.state == .typing) {
            if (self.activity.dwt.isActive(now_us) or t.time_us <= self.activity.dwt.last_press_us) return false;
            t.state = .none;
        }

        if (begin and now_us < self.activity.trackpoint_until_us) {
            t.state = .trackpoint;
            return false;
        }
        if (t.state == .trackpoint) {
            if (now_us < self.activity.trackpoint_until_us or t.time_us <= self.activity.trackpoint_last_us) return false;
            t.state = .none;
        }

        if (t.state == .none and tool_type == MT_TOOL_PALM) {
            t.state = .tool_palm;
        } else if (t.state == .tool_palm and tool_type != MT_TOOL_PALM) {
            t.state = .none;
        }
        if (t.state == .tool_palm) return false;

        const edges = self.palm_edges;
        if (t.state == .edge) {
            if (other_finger or self.palmMovedOutOfEdge(edges, t, x, y, now_us)) t.state = .none;
        } else if (begin and !other_finger and edges.contains(x, y)) {
            t.state = .edge;
        }

        return was_palm and t.state == .none;
    }

    fn updatePalmState(self: *Device, now_us: i64) void {
        for (&self.slots, 0..) |*slot, i| {
            if (slot.tracking_id < 0 or !slot.have_pos) continue;
            var other_finger = false;
            for (self.slots, 0..) |other, j| {
                if (j != i and other.tracking_id >= 0 and other.have_pos and other.palm.state == .none) {
                    other_finger = true;
                    break;
                }
            }
            if (self.classifyPalm(&slot.palm, slot.x, slot.y, slot.tool_type, slot.pressure, other_finger, now_us)) {
                slot.have_prev = false;
            }
        }
    }

    fn activeFingerCount(self: *const Device) u8 {
        var count: u8 = 0;
        for (self.slots) |slot| if (slot.tracking_id >= 0 and slot.palm.state == .none) {
            count += 1;
        };
        if (self.is_mt or count == 0) return count;
        return @max(self.st_fingers, 1);
    }

    fn resolution(info: AbsInfo) f64 {
        if (info.resolution > 0) return @floatFromInt(info.resolution);
        const span = info.maximum - info.minimum;
        if (span > 0) return @as(f64, @floatFromInt(span)) / 100.0;
        return 40.0;
    }

    fn processEvent(self: *Device, ev: InputEvent, sink: Sink) void {
        const time = ev.timeMs();
        switch (ev.type) {
            EV_KEY => {
                if (ev.value != 0 and ev.value != 1) return;
                const pressed = ev.value == 1;
                if (self.is_touchpad) {
                    if (ev.code == BTN_TOUCH) {
                        if (!self.is_mt) {
                            const slot = &self.slots[0];
                            if (pressed and slot.tracking_id < 0) {
                                slot.palm = .{ .is_new = true };
                            } else if (!pressed) {
                                slot.palm = .{};
                                slot.have_prev = false;
                            }
                            slot.tracking_id = if (pressed) 0 else -1;
                            slot.have_pos = pressed;
                        }
                        return;
                    }
                    const tool_fingers: ?u8 = switch (ev.code) {
                        BTN_TOOL_FINGER => 1,
                        BTN_TOOL_DOUBLETAP => 2,
                        BTN_TOOL_TRIPLETAP => 3,
                        else => null,
                    };
                    if (tool_fingers) |n| {
                        if (pressed) {
                            self.st_fingers = if (n == 1) @max(self.st_fingers, 1) else n;
                        } else if (self.st_fingers == n) {
                            self.st_fingers = n - 1;
                        }
                        return;
                    }
                    if (ev.code == BTN_LEFT and self.is_buttonpad) {
                        if (pressed) {
                            self.updatePalmState(ev.timeUs());
                            const fingers = self.activeFingerCount();
                            const mapped: u16 = if (fingers >= 3) BTN_MIDDLE else if (fingers == 2) BTN_RIGHT else BTN_LEFT;
                            self.clickpad_button = mapped;
                            sink.emit(.{ .button = .{ .time = time, .button = mapped, .pressed = true } });
                        } else {
                            const mapped = self.clickpad_button orelse BTN_LEFT;
                            self.clickpad_button = null;
                            sink.emit(.{ .button = .{ .time = time, .button = mapped, .pressed = false } });
                        }
                        return;
                    }
                }
                if (ev.code >= BTN_MOUSE and ev.code <= BTN_TASK) {
                    sink.emit(.{ .button = .{ .time = time, .button = ev.code, .pressed = pressed } });
                } else if (self.is_keyboard and (ev.code < BTN_MOUSE or ev.code >= 0x160)) {
                    sink.emit(.{ .key = .{ .time = time, .code = ev.code, .pressed = pressed } });
                }
            },
            EV_REL => switch (ev.code) {
                REL_X => self.rel.dx += ev.value,
                REL_Y => self.rel.dy += ev.value,
                REL_WHEEL => self.rel.wheel += ev.value,
                REL_HWHEEL => self.rel.hwheel += ev.value,
                REL_WHEEL_HI_RES => self.rel.wheel_hi += ev.value,
                REL_HWHEEL_HI_RES => self.rel.hwheel_hi += ev.value,
                else => {},
            },
            EV_ABS => {
                if (self.is_touchpad) {
                    if (self.is_mt) {
                        const slot = &self.slots[self.current_slot];
                        switch (ev.code) {
                            ABS_MT_SLOT => {
                                if (ev.value >= 0 and ev.value < max_slots) self.current_slot = @intCast(ev.value);
                            },
                            ABS_MT_TRACKING_ID => {
                                slot.tracking_id = ev.value;
                                slot.have_prev = false;
                                if (ev.value < 0) {
                                    slot.have_pos = false;
                                    slot.palm = .{};
                                } else {
                                    slot.palm = .{ .is_new = true };
                                }
                            },
                            ABS_MT_POSITION_X => {
                                slot.x = ev.value;
                                slot.have_pos = true;
                            },
                            ABS_MT_POSITION_Y => {
                                slot.y = ev.value;
                                slot.have_pos = true;
                            },
                            ABS_MT_TOOL_TYPE => slot.tool_type = ev.value,
                            ABS_MT_PRESSURE => slot.pressure = ev.value,
                            else => {},
                        }
                    } else {
                        switch (ev.code) {
                            ABS_X => self.slots[0].x = ev.value,
                            ABS_Y => self.slots[0].y = ev.value,
                            else => {},
                        }
                    }
                } else if (self.is_absolute) {
                    switch (ev.code) {
                        ABS_X => {
                            self.cur_abs_x = ev.value;
                            self.abs_dirty = true;
                        },
                        ABS_Y => {
                            self.cur_abs_y = ev.value;
                            self.abs_dirty = true;
                        },
                        else => {},
                    }
                }
            },
            EV_SYN => {
                if (ev.code == SYN_DROPPED) {
                    self.rel = .{};
                    self.rel_accel.reset();
                    self.abs_dirty = false;
                    if (self.is_touchpad) self.resetTouch(time, sink);
                    return;
                }
                if (ev.code != SYN_REPORT) return;
                self.flushFrame(ev, sink);
                sink.emit(.{ .frame = .{ .time = time } });
            },
            else => {},
        }
    }

    fn flushFrame(self: *Device, syn: InputEvent, sink: Sink) void {
        const time = syn.timeMs();
        const now_us = syn.timeUs();

        const rel = self.rel;
        self.rel = .{};
        if (rel.dx != 0 or rel.dy != 0) {
            const raw_dx: f64 = @floatFromInt(rel.dx);
            const raw_dy: f64 = @floatFromInt(rel.dy);
            const accel = self.rel_accel.apply(raw_dx, raw_dy, now_us);
            sink.emit(.{ .motion = .{ .time = time, .dx = accel[0], .dy = accel[1] } });
        }

        const wheel120 = [_]i32{
            if (self.has_hi_res_wheel) -rel.wheel_hi else -rel.wheel * 120,
            if (self.has_hi_res_hwheel) rel.hwheel_hi else rel.hwheel * 120,
        };
        for ([_]u32{ axis_vertical, axis_horizontal }, wheel120) |axis, v120| {
            if (v120 != 0) sink.emitScroll(time, axis, @as(f64, @floatFromInt(v120)) * (15.0 / 120.0), v120, .wheel, false);
        }

        if (self.abs_dirty) {
            self.abs_dirty = false;
            const span_x = self.abs_x.maximum - self.abs_x.minimum;
            const span_y = self.abs_y.maximum - self.abs_y.minimum;
            if (span_x > 0 and span_y > 0) {
                const nx = std.math.clamp(@as(f64, @floatFromInt(self.cur_abs_x - self.abs_x.minimum)) / @as(f64, @floatFromInt(span_x)), 0.0, 1.0);
                const ny = std.math.clamp(@as(f64, @floatFromInt(self.cur_abs_y - self.abs_y.minimum)) / @as(f64, @floatFromInt(span_y)), 0.0, 1.0);
                sink.emit(.{ .motion_absolute = .{ .time = time, .x = nx, .y = ny } });
            }
        }

        if (self.is_touchpad) self.flushTouchpad(time, now_us, sink);
    }

    fn flushTouchpad(self: *Device, time: u32, now_us: i64, sink: Sink) void {
        self.updatePalmState(now_us);

        const res_x = resolution(self.abs_x);
        const res_y = resolution(self.abs_y);
        const active = self.activeFingerCount();
        const transition = active != self.prev_active_fingers;
        defer self.prev_active_fingers = active;

        const suppressed = self.motionSuppressed(now_us);

        if (active != 1 or transition or suppressed) self.touch_accel.restart(now_us);
        if (active != 2 or suppressed) self.endScroll(time, sink);

        var sum_dx: f64 = 0;
        var sum_dy: f64 = 0;
        var moved_fingers: u8 = 0;
        for (&self.slots) |*slot| {
            if (slot.tracking_id < 0 or !slot.have_pos or slot.palm.state != .none) continue;
            if (slot.have_prev and !transition) {
                sum_dx += @as(f64, @floatFromInt(slot.x - slot.prev_x)) / res_x;
                sum_dy += @as(f64, @floatFromInt(slot.y - slot.prev_y)) / res_y;
                moved_fingers += 1;
            }
            slot.prev_x = slot.x;
            slot.prev_y = slot.y;
            slot.have_prev = true;
        }
        if (moved_fingers == 0 or suppressed) return;
        const avg_dx = sum_dx / @as(f64, @floatFromInt(moved_fingers));
        const avg_dy = sum_dy / @as(f64, @floatFromInt(moved_fingers));
        self.emitTouchDelta(active, avg_dx, avg_dy, time, now_us, sink);
    }

    fn emitTouchDelta(self: *Device, active: u8, dx_mm: f64, dy_mm: f64, time: u32, now_us: i64, sink: Sink) void {
        if (active == 1) {
            if (dx_mm == 0 and dy_mm == 0) return;
            const accel = self.touch_accel.apply(dx_mm * PointerAccel.dpi_per_mm, dy_mm * PointerAccel.dpi_per_mm, now_us);
            if (@abs(accel[0]) > 0.01 or @abs(accel[1]) > 0.01) {
                sink.emit(.{ .motion = .{ .time = time, .dx = accel[0], .dy = accel[1] } });
            }
        } else if (active == 2) {
            const scroll_scale = PointerAccel.dpi_per_mm * PointerAccel.tp_baseline * PointerAccel.tp_magic_slowdown;
            const locked = self.scroll_lock.apply(dx_mm, dy_mm, now_us);
            const sv = -locked[1] * scroll_scale;
            const sh = -locked[0] * scroll_scale;
            if (@abs(sv) > 0.05) {
                self.scrolling_v = true;
                sink.emitScroll(time, axis_vertical, sv, null, .finger, false);
            }
            if (@abs(sh) > 0.05) {
                self.scrolling_h = true;
                sink.emitScroll(time, axis_horizontal, sh, null, .finger, false);
            }
        }
    }
};

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    interface: Interface,
    user_data: ?*anyopaque,
    loop: *mainloop.MainLoop,
    uevent: ?UeventMonitor = null,
    uevent_source: u32 = 0,
    devices: std.ArrayList(*Device) = .empty,
    leds: u32 = 0,
    suspended: bool = false,
    activity: Activity = .{},

    pub fn create(allocator: std.mem.Allocator, io: std.Io, loop: *mainloop.MainLoop, interface: Interface, user_data: ?*anyopaque) !*Context {
        const self = try allocator.create(Context);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .interface = interface,
            .user_data = user_data,
            .loop = loop,
        };
        if (UeventMonitor.open()) |mon| {
            self.uevent = mon;
            self.uevent_source = loop.watch(mon.fd, self, ueventReady);
        } else |_| {}
        self.scan();
        return self;
    }

    fn sink(self: *const Context) Sink {
        return .{ .handler = self.interface.event, .user_data = self.user_data };
    }

    fn ueventReady(self: *Context, _: linux.fd_t, _: u32) bool {
        self.drainUevents();
        return true;
    }

    fn deviceReady(dev: *Device, bytes: []const u8, events: u32) bool {
        const self = dev.context.?;
        if (events & mainloop.IN == 0) {
            if (std.mem.indexOfScalar(*Device, self.devices.items, dev)) |index| self.removeDeviceAt(index);
            return false;
        }
        var offset: usize = 0;
        while (offset + @sizeOf(InputEvent) <= bytes.len) : (offset += @sizeOf(InputEvent)) {
            const ev = std.mem.bytesToValue(InputEvent, bytes[offset..][0..@sizeOf(InputEvent)]);
            dev.processEvent(ev, self.sink());
            self.notifyPalmArbitration(dev, ev);
        }
        self.interface.frame(self.user_data);
        return true;
    }

    pub fn destroy(self: *Context) void {
        self.closeAllDevices();
        self.devices.deinit(self.allocator);
        if (self.uevent_source != 0) _ = self.loop.remove(self.uevent_source);
        if (self.uevent) |*mon| mon.close();
        self.allocator.destroy(self);
    }

    pub fn suspendDevices(self: *Context) void {
        if (self.suspended) return;
        self.suspended = true;
        self.activity = .{};
        self.closeAllDevices();
    }

    pub fn resumeDevices(self: *Context) void {
        if (!self.suspended) return;
        self.suspended = false;
        self.scan();
    }

    pub fn updateLeds(self: *Context, leds: u32) void {
        self.leds = leds;
        for (self.devices.items) |dev| dev.setLeds(leds);
    }

    fn closeAllDevices(self: *Context) void {
        for (self.devices.items) |dev| self.closeDevice(dev);
        self.devices.clearRetainingCapacity();
    }

    fn closeDevice(self: *Context, dev: *Device) void {
        if (dev.source != 0) _ = self.loop.remove(dev.source);
        self.interface.close_restricted(dev.fd, self.user_data);
        self.allocator.destroy(dev);
    }

    fn scan(self: *Context) void {
        var dir = std.Io.Dir.cwd().openDir(self.io, "/dev/input", .{ .iterate = true }) catch return;
        defer dir.close(self.io);
        var it = dir.iterate();
        var path_buf: [64]u8 = undefined;
        while (it.next(self.io) catch null) |entry| {
            if (!std.mem.startsWith(u8, entry.name, "event")) continue;
            const path = std.fmt.bufPrintSentinel(&path_buf, "/dev/input/{s}", .{entry.name}, 0) catch continue;
            self.addDevice(path);
        }
    }

    fn indexOfPath(self: *const Context, path: []const u8) ?usize {
        for (self.devices.items, 0..) |dev, index| {
            if (std.mem.eql(u8, dev.path(), path)) return index;
        }
        return null;
    }

    fn addDevice(self: *Context, path: [:0]const u8) void {
        if (self.suspended or self.indexOfPath(path) != null) return;
        const fd = self.interface.open_restricted(path.ptr, self.user_data) orelse return;
        self.addOpenedDevice(fd, path) catch self.interface.close_restricted(fd, self.user_data);
    }

    fn addOpenedDevice(self: *Context, fd: linux.fd_t, path: [:0]const u8) !void {
        const probed = Device.probe(fd, path);
        if (!(probed.is_keyboard or probed.is_relative or probed.is_absolute or probed.is_touchpad)) return error.Unsupported;
        const dev = try self.allocator.create(Device);
        errdefer self.allocator.destroy(dev);
        dev.* = probed;
        try self.devices.append(self.allocator, dev);
        errdefer _ = self.devices.pop();
        dev.context = self;
        dev.activity = &self.activity;
        dev.source = self.loop.read(fd, 64 * @sizeOf(InputEvent), dev, deviceReady);
        dev.setLeds(self.leds);
    }

    fn removeDeviceAt(self: *Context, index: usize) void {
        const dev = self.devices.swapRemove(index);
        if (dev.is_keyboard) self.activity.dwt = .{};
        self.closeDevice(dev);
    }

    fn notifyPalmArbitration(self: *Context, dev: *Device, ev: InputEvent) void {
        if (dev.is_keyboard and ev.type == EV_SYN and ev.code == SYN_DROPPED) self.activity.dwt.releaseKeys();
        if (dev.is_keyboard and ev.type == EV_KEY and self.activity.dwt.processKey(ev.code, ev.value, ev.timeUs()))
            self.stopTouchpads(ev.timeMs());
        if (dev.is_pointing_stick and dev.stick_activity.processEvent(ev)) {
            self.activity.trackpointMoved(ev.timeUs());
            self.stopTouchpads(ev.timeMs());
        }
    }

    fn stopTouchpads(self: *Context, time: u32) void {
        for (self.devices.items) |other| if (other.is_touchpad) other.stopActions(time, self.sink());
    }

    fn drainUevents(self: *Context) void {
        const mon = &(self.uevent orelse return);
        var buf: [4096]u8 = undefined;
        var path_buf: [64]u8 = undefined;
        while (mon.receive(&buf)) |uev| {
            if (!std.mem.eql(u8, uev.subsystem, "input")) continue;
            if (!std.mem.startsWith(u8, uev.devname, "input/event")) continue;
            const path = std.fmt.bufPrintSentinel(&path_buf, "/dev/{s}", .{uev.devname}, 0) catch continue;
            if (std.mem.eql(u8, uev.action, "add")) {
                self.addDevice(path);
            } else if (std.mem.eql(u8, uev.action, "remove")) {
                if (self.indexOfPath(path)) |index| self.removeDeviceAt(index);
            }
        }
    }
};

const Recorder = struct {
    events: [32]Event = undefined,
    count: usize = 0,
    frames: usize = 0,

    fn sink(self: *Recorder) Sink {
        return .{ .handler = mainloop.erase(handle), .user_data = self };
    }

    fn handle(self: *Recorder, ev: Event) void {
        if (ev == .frame) {
            self.frames += 1;
            return;
        }
        if (self.count < self.events.len) {
            self.events[self.count] = ev;
            self.count += 1;
        }
    }
};

test "evdev struct sizes match 64-bit Linux kernel ABI" {
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(InputEvent));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(AbsInfo));
}

test "uevent parser extracts action, subsystem and devname" {
    const pkt = "add@/devices/pci/input/event3\x00ACTION=add\x00SUBSYSTEM=input\x00DEVNAME=input/event3\x00";
    const uev = Uevent.parse(pkt);
    try std.testing.expectEqualStrings("add", uev.action);
    try std.testing.expectEqualStrings("input", uev.subsystem);
    try std.testing.expectEqualStrings("input/event3", uev.devname);
}

test "keyboard events ignore kernel auto-repeat and emit press/release" {
    var dev: Device = .{ .fd = -1, .is_keyboard = true };
    var rec: Recorder = .{};
    send(&dev, &rec, 1, 500_000, EV_KEY, 30, 1);
    send(&dev, &rec, 1, 600_000, EV_KEY, 30, 2);
    send(&dev, &rec, 1, 700_000, EV_KEY, 30, 0);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    try std.testing.expectEqual(@as(u32, 30), rec.events[0].key.code);
    try std.testing.expect(rec.events[0].key.pressed);
    try std.testing.expectEqual(@as(u32, 1500), rec.events[0].key.time);
    try std.testing.expect(!rec.events[1].key.pressed);
}

test "relative mouse accumulates motion and translates wheel direction" {
    var dev: Device = .{ .fd = -1, .is_relative = true, .has_hi_res_wheel = true };
    var rec: Recorder = .{};
    send(&dev, &rec, 2, 0, EV_REL, REL_X, 2);
    send(&dev, &rec, 2, 0, EV_REL, REL_Y, -1);
    send(&dev, &rec, 2, 0, EV_REL, REL_WHEEL_HI_RES, -120);
    send(&dev, &rec, 2, 0, EV_SYN, SYN_REPORT, 0);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), rec.events[0].motion.dx, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, -1.0), rec.events[0].motion.dy, 0.001);
    try std.testing.expectEqual(@as(?i32, 120), rec.events[1].scroll.value120);
    try std.testing.expectApproxEqAbs(@as(f64, 15.0), rec.events[1].scroll.value, 0.001);
}

test "relative mouse pointer acceleration matches libinput linear curve" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), PointerAccel.profile(0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), PointerAccel.profile(0.07), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), PointerAccel.profile(0.4), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), PointerAccel.profile(1.5), 0.001);

    var accel: PointerAccel = .{};
    _ = accel.apply(1, 0, 1_000_000);
    const slow = accel.apply(1, 0, 1_050_000);
    try std.testing.expect(slow[0] > 0.4 and slow[0] < 0.9);

    _ = accel.apply(20, 0, 3_000_000);
    const fast = accel.apply(20, 0, 3_008_000);
    try std.testing.expectApproxEqAbs(@as(f64, 40.0), fast[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), fast[1], 0.001);

    const rev = accel.apply(-20, 0, 3_016_000);
    try std.testing.expectApproxEqAbs(@as(f64, -40.0), rev[0], 0.001);
}

test "absolute pointer normalizes to unit square" {
    var dev: Device = .{
        .fd = -1,
        .is_absolute = true,
        .abs_x = .{ .minimum = 0, .maximum = 1000 },
        .abs_y = .{ .minimum = 100, .maximum = 500 },
    };
    var rec: Recorder = .{};
    send(&dev, &rec, 0, 0, EV_ABS, ABS_X, 250);
    send(&dev, &rec, 0, 0, EV_ABS, ABS_Y, 300);
    send(&dev, &rec, 0, 0, EV_SYN, SYN_REPORT, 0);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), rec.events[0].motion_absolute.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), rec.events[0].motion_absolute.y, 0.001);
}

test "multitouch touchpad emits single-finger motion, two-finger natural scroll and clickpad right-click" {
    var dev = testTouchpad();
    var rec: Recorder = .{};

    touch(&dev, &rec, 1, 0, 0, 1, 400, 400);
    try std.testing.expectEqual(@as(usize, 0), rec.count);

    moveSlot(&dev, &rec, 1, 10_000, 0, 440, null);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0].motion.dx > 0);

    touch(&dev, &rec, 1, 20_000, 1, 2, 600, 400);
    try std.testing.expectEqual(@as(usize, 1), rec.count);

    send(&dev, &rec, 1, 25_000, EV_KEY, BTN_LEFT, 1);
    send(&dev, &rec, 1, 26_000, EV_KEY, BTN_LEFT, 0);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
    try std.testing.expectEqual(@as(u32, BTN_RIGHT), rec.events[1].button.button);
    try std.testing.expect(rec.events[1].button.pressed);
    try std.testing.expectEqual(@as(u32, BTN_RIGHT), rec.events[2].button.button);
    try std.testing.expect(!rec.events[2].button.pressed);

    send(&dev, &rec, 1, 30_000, EV_ABS, ABS_MT_SLOT, 0);
    send(&dev, &rec, 1, 30_000, EV_ABS, ABS_MT_POSITION_Y, 320);
    send(&dev, &rec, 1, 30_000, EV_ABS, ABS_MT_SLOT, 1);
    send(&dev, &rec, 1, 30_000, EV_ABS, ABS_MT_POSITION_Y, 320);
    sendSyn(&dev, &rec, 1, 30_000);
    try std.testing.expectEqual(@as(usize, 4), rec.count);
    try std.testing.expectEqual(axis_vertical, rec.events[3].scroll.axis);
    try std.testing.expect(rec.events[3].scroll.value > 0);
    try std.testing.expect(rec.events[3].scroll.inverted);
    try std.testing.expect(!rec.events[3].scroll.stop);

    touch(&dev, &rec, 1, 40_000, 1, -1, 0, 0);
    try std.testing.expectEqual(@as(usize, 5), rec.count);
    try std.testing.expect(rec.events[4].scroll.stop);

    try std.testing.expectEqual(@as(usize, 5), rec.frames);
}

test "touchpad pointer acceleration matches libinput linear curve" {
    const mm_to_units_ms = 1.0 / 25.4;
    const slowdown = 0.2968;
    try std.testing.expectApproxEqAbs(@as(f64, 0.3 * slowdown), PointerAccel.touchpadProfile(0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9 * slowdown), PointerAccel.touchpadProfile(7.0 * mm_to_units_ms), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9 * slowdown), PointerAccel.touchpadProfile(129.0 * mm_to_units_ms), 0.001);
    const at_300 = 0.0025 * (300.0 / 130.0) * (300.0 - 130.0) + 0.9;
    try std.testing.expectApproxEqAbs(at_300 * slowdown, PointerAccel.touchpadProfile(300.0 * mm_to_units_ms), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 4.8 * slowdown), PointerAccel.touchpadProfile(520.0 * mm_to_units_ms), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 4.8 * slowdown), PointerAccel.touchpadProfile(2000.0 * mm_to_units_ms), 0.001);

    var accel: PointerAccel = .{ .kind = .touchpad };
    const slow_u = 0.04 * PointerAccel.dpi_per_mm;
    _ = accel.apply(slow_u, 0, 1_000_000);
    const slow = accel.apply(slow_u, 0, 1_020_000);
    try std.testing.expectApproxEqAbs(slow_u * 0.402 * slowdown, slow[0], 0.002);

    accel.reset();
    accel.restart(2_000_000);
    const mid_u = 0.2 * PointerAccel.dpi_per_mm;
    _ = accel.apply(mid_u, 0, 2_010_000);
    const mid = accel.apply(mid_u, 0, 2_020_000);
    try std.testing.expectApproxEqAbs(mid_u * 0.9 * slowdown, mid[0], 0.01);

    accel.reset();
    accel.restart(3_000_000);
    const fast_u = 6.0 * PointerAccel.dpi_per_mm;
    _ = accel.apply(fast_u, 0, 3_010_000);
    const fast = accel.apply(fast_u, 0, 3_020_000);
    try std.testing.expectApproxEqAbs(fast_u * 4.8 * slowdown, fast[0], 0.1);
}

test "touchpad velocity is the newest delta alone, as in libinput's two trackers" {
    var accel: PointerAccel = .{ .kind = .touchpad };
    accel.restart(1_000_000);
    const mid_u = 0.2 * PointerAccel.dpi_per_mm;
    var t: i64 = 1_000_000;
    for (0..10) |_| {
        t += 10_000;
        _ = accel.apply(mid_u, 0, t);
    }
    const fast_u = 6.0 * PointerAccel.dpi_per_mm;
    const v_prev = mid_u / 10.001;
    const v = fast_u / 10.001;
    const want = (PointerAccel.touchpadProfile(v_prev) + 4.0 * PointerAccel.touchpadProfile((v_prev + v) / 2.0) + PointerAccel.touchpadProfile(v)) / 6.0;
    const fast = accel.apply(fast_u, 0, t + 10_000);
    try std.testing.expectApproxEqAbs(fast_u * want, fast[0], 0.001);

    accel.restart(t + 500_000);
    const after = accel.apply(mid_u, 0, t + 510_000);
    const v_mid = mid_u / 10.001;
    const want_after = (PointerAccel.touchpadProfile(v) + 4.0 * PointerAccel.touchpadProfile((v + v_mid) / 2.0) + PointerAccel.touchpadProfile(v_mid)) / 6.0;
    try std.testing.expectApproxEqAbs(mid_u * want_after, after[0], 0.001);
}

fn testTouchpad() Device {
    var dev: Device = .{
        .fd = -1,
        .is_touchpad = true,
        .is_mt = true,
        .is_buttonpad = true,
        .abs_x = .{ .minimum = 0, .maximum = 4000, .resolution = 40 },
        .abs_y = .{ .minimum = 0, .maximum = 3000, .resolution = 40 },
    };
    dev.palm_edges = dev.palmEdges();
    return dev;
}

fn send(dev: *Device, rec: *Recorder, sec: isize, usec: isize, @"type": u16, code: u16, value: i32) void {
    dev.processEvent(.{ .sec = sec, .usec = usec, .type = @"type", .code = code, .value = value }, rec.sink());
}

fn sendSyn(dev: *Device, rec: *Recorder, sec: isize, usec: isize) void {
    send(dev, rec, sec, usec, EV_SYN, SYN_REPORT, 0);
}

fn sendMtTouch(dev: *Device, rec: *Recorder, sec: isize, usec: isize, slot: i32, id: i32, x: i32, y: i32) void {
    send(dev, rec, sec, usec, EV_ABS, ABS_MT_SLOT, slot);
    send(dev, rec, sec, usec, EV_ABS, ABS_MT_TRACKING_ID, id);
    if (id >= 0) {
        send(dev, rec, sec, usec, EV_ABS, ABS_MT_POSITION_X, x);
        send(dev, rec, sec, usec, EV_ABS, ABS_MT_POSITION_Y, y);
    }
}

fn touch(dev: *Device, rec: *Recorder, sec: isize, usec: isize, slot: i32, id: i32, x: i32, y: i32) void {
    sendMtTouch(dev, rec, sec, usec, slot, id, x, y);
    sendSyn(dev, rec, sec, usec);
}

fn moveSlot(dev: *Device, rec: *Recorder, sec: isize, usec: isize, slot: i32, x: i32, y: ?i32) void {
    send(dev, rec, sec, usec, EV_ABS, ABS_MT_SLOT, slot);
    send(dev, rec, sec, usec, EV_ABS, ABS_MT_POSITION_X, x);
    if (y) |value| send(dev, rec, sec, usec, EV_ABS, ABS_MT_POSITION_Y, value);
    sendSyn(dev, rec, sec, usec);
}

test "palm rejection ignores MT_TOOL_PALM and excludes it from multi-finger count" {
    var dev = testTouchpad();
    var rec: Recorder = .{};

    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 2000, 1500);
    send(&dev, &rec, 1, 0, EV_ABS, ABS_MT_TOOL_TYPE, MT_TOOL_PALM);
    sendSyn(&dev, &rec, 1, 0);

    moveSlot(&dev, &rec, 1, 10_000, 0, 2080, null);
    try std.testing.expectEqual(@as(usize, 0), rec.count);

    touch(&dev, &rec, 1, 20_000, 1, 2, 1000, 1000);

    moveSlot(&dev, &rec, 1, 30_000, 1, 1080, null);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0] == .motion);
    try std.testing.expect(rec.events[0].motion.dx > 0);

    send(&dev, &rec, 1, 35_000, EV_KEY, BTN_LEFT, 1);
    send(&dev, &rec, 1, 36_000, EV_KEY, BTN_LEFT, 0);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
    try std.testing.expectEqual(@as(u32, BTN_LEFT), rec.events[1].button.button);
}

test "palm rejection edge zones ignore resting palms and allow fast edge escape" {
    var dev = testTouchpad();
    var rec: Recorder = .{};

    touch(&dev, &rec, 1, 0, 0, 1, 80, 1500);
    moveSlot(&dev, &rec, 1, 100_000, 0, 120, null);
    moveSlot(&dev, &rec, 1, 250_000, 0, 500, null);
    moveSlot(&dev, &rec, 1, 260_000, 0, 580, null);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    touch(&dev, &rec, 1, 270_000, 0, -1, 0, 0);

    touch(&dev, &rec, 2, 0, 0, 2, 3920, 1500);
    moveSlot(&dev, &rec, 2, 50_000, 0, 3500, null);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    moveSlot(&dev, &rec, 2, 60_000, 0, 3420, null);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0].motion.dx < 0);
}

test "palm rejection filters high pressure contacts and releases MT_TOOL_PALM when it turns back into a finger" {
    var dev = testTouchpad();
    dev.has_mt_pressure = true;
    var rec: Recorder = .{};

    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 1000, 1000);
    send(&dev, &rec, 1, 0, EV_ABS, ABS_MT_PRESSURE, 150);
    sendSyn(&dev, &rec, 1, 0);
    send(&dev, &rec, 1, 10_000, EV_ABS, ABS_MT_PRESSURE, 40);
    moveSlot(&dev, &rec, 1, 10_000, 0, 1100, null);
    moveSlot(&dev, &rec, 1, 20_000, 0, 1200, null);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    touch(&dev, &rec, 1, 30_000, 0, -1, 0, 0);

    sendMtTouch(&dev, &rec, 2, 0, 0, 2, 1000, 1000);
    send(&dev, &rec, 2, 0, EV_ABS, ABS_MT_TOOL_TYPE, MT_TOOL_PALM);
    sendSyn(&dev, &rec, 2, 0);
    moveSlot(&dev, &rec, 2, 10_000, 0, 1100, null);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    send(&dev, &rec, 2, 20_000, EV_ABS, ABS_MT_TOOL_TYPE, MT_TOOL_FINGER);
    moveSlot(&dev, &rec, 2, 20_000, 0, 1200, null);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    moveSlot(&dev, &rec, 2, 30_000, 0, 1300, null);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
}

test "disable-while-typing follows libinput timeouts and ignores modifier combos and non-typing keys" {
    var dwt: KeyboardDwt = .{};

    try std.testing.expect(!dwt.processKey(KEY_LEFTCTRL, 1, 1_000_000));
    try std.testing.expect(!dwt.processKey(46, 1, 1_010_000));
    try std.testing.expect(!dwt.processKey(46, 0, 1_020_000));
    try std.testing.expect(!dwt.processKey(KEY_LEFTCTRL, 0, 1_030_000));
    try std.testing.expect(!dwt.processKey(103, 1, 1_040_000));
    try std.testing.expect(!dwt.processKey(KEY_F1, 1, 1_050_000));
    try std.testing.expect(!dwt.processKey(KEY_ESC, 1, 1_060_000));
    try std.testing.expect(!dwt.isActive(1_070_000));

    try std.testing.expect(!dwt.processKey(KEY_LEFTSHIFT, 1, 2_000_000));
    try std.testing.expect(dwt.processKey(30, 1, 2_010_000));
    try std.testing.expect(dwt.processKey(30, 0, 2_050_000));
    try std.testing.expect(!dwt.processKey(KEY_LEFTSHIFT, 0, 2_060_000));
    try std.testing.expectEqual(@as(i64, 2_210_000), dwt.active_until_us);

    try std.testing.expect(dwt.processKey(48, 1, 2_100_000));
    try std.testing.expect(dwt.processKey(48, 0, 2_150_000));
    try std.testing.expectEqual(@as(i64, 2_600_000), dwt.active_until_us);

    try std.testing.expect(dwt.processKey(30, 1, 3_000_000));
    try std.testing.expect(dwt.isActive(4_000_000));
    try std.testing.expect(dwt.processKey(30, 0, 4_000_000));
    try std.testing.expectEqual(@as(i64, 3_700_000), dwt.last_press_us);
    try std.testing.expectEqual(@as(i64, 4_200_000), dwt.active_until_us);
}

test "disable-while-typing treats Tab as a modifier and forgets keys after SYN_DROPPED" {
    var dwt: KeyboardDwt = .{};

    try std.testing.expect(!dwt.processKey(KEY_TAB, 1, 1_000_000));
    try std.testing.expect(!dwt.processKey(30, 1, 1_010_000));
    try std.testing.expect(!dwt.processKey(30, 0, 1_020_000));
    try std.testing.expect(!dwt.processKey(KEY_TAB, 0, 1_030_000));
    try std.testing.expect(!dwt.isActive(1_040_000));

    try std.testing.expect(dwt.processKey(30, 1, 2_000_000));
    try std.testing.expect(dwt.isActive(10_000_000));
    dwt.releaseKeys();
    try std.testing.expect(dwt.isActive(2_100_000));
    try std.testing.expect(!dwt.isActive(2_300_000));

    try std.testing.expect(!dwt.processKey(KEY_LEFTCTRL, 1, 3_000_000));
    dwt.releaseKeys();
    try std.testing.expect(dwt.processKey(30, 1, 3_010_000));
}

test "a new touch keeps the slot's axis values the kernel doesn't repeat" {
    var dev = testTouchpad();
    var rec: Recorder = .{};

    touch(&dev, &rec, 1, 0, 0, 1, 1500, 1500);
    touch(&dev, &rec, 1, 10_000, 0, -1, 0, 0);

    send(&dev, &rec, 1, 100_000, EV_ABS, ABS_MT_TRACKING_ID, 2);
    send(&dev, &rec, 1, 100_000, EV_ABS, ABS_MT_POSITION_Y, 1600);
    sendSyn(&dev, &rec, 1, 100_000);
    try std.testing.expectEqual(PalmState.none, dev.slots[0].palm.state);
    moveSlot(&dev, &rec, 1, 110_000, 0, 1540, null);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0].motion.dx > 0 and rec.events[0].motion.dx < 20);
    touch(&dev, &rec, 1, 120_000, 0, -1, 0, 0);

    sendMtTouch(&dev, &rec, 2, 0, 0, 3, 2000, 1500);
    send(&dev, &rec, 2, 0, EV_ABS, ABS_MT_TOOL_TYPE, MT_TOOL_PALM);
    sendSyn(&dev, &rec, 2, 0);
    touch(&dev, &rec, 2, 10_000, 0, -1, 0, 0);
    touch(&dev, &rec, 2, 50_000, 0, 4, 2100, 1500);
    moveSlot(&dev, &rec, 2, 60_000, 0, 2200, null);
    moveSlot(&dev, &rec, 2, 70_000, 0, 2300, null);
    try std.testing.expectEqual(@as(usize, 1), rec.count);

    send(&dev, &rec, 2, 80_000, EV_SYN, SYN_DROPPED, 0);
    try std.testing.expectEqual(@as(i32, -1), dev.slots[0].tracking_id);
    try std.testing.expectEqual(@as(i32, 2300), dev.slots[0].x);
    try std.testing.expectEqual(@as(i32, MT_TOOL_PALM), dev.slots[0].tool_type);
}

fn typeKey(activity: *Activity, tp: *Device, rec: *Recorder, code: u16, value: i32, now_us: i64) void {
    if (activity.dwt.processKey(code, value, now_us)) tp.stopActions(@intCast(@divTrunc(now_us, 1000)), rec.sink());
}

test "disable-while-typing releases touches started after the last key and only pauses existing ones" {
    var activity: Activity = .{};
    var tp = testTouchpad();
    tp.activity = &activity;
    var rec: Recorder = .{};

    touch(&tp, &rec, 1, 0, 0, 1, 1500, 1500);
    moveSlot(&tp, &rec, 1, 10_000, 0, 1580, null);
    try std.testing.expectEqual(@as(usize, 1), rec.count);

    typeKey(&activity, &tp, &rec, 30, 1, 1_020_000);
    typeKey(&activity, &tp, &rec, 30, 0, 1_050_000);

    moveSlot(&tp, &rec, 1, 100_000, 0, 1660, null);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    moveSlot(&tp, &rec, 1, 300_000, 0, 1740, null);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    try std.testing.expect(rec.events[1].motion.dx > 0);
    touch(&tp, &rec, 1, 310_000, 0, -1, 0, 0);

    typeKey(&activity, &tp, &rec, 48, 1, 2_000_000);
    typeKey(&activity, &tp, &rec, 48, 0, 2_030_000);
    touch(&tp, &rec, 2, 100_000, 0, 2, 1500, 1500);
    moveSlot(&tp, &rec, 2, 150_000, 0, 1600, null);
    moveSlot(&tp, &rec, 2, 250_000, 0, 1700, null);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    moveSlot(&tp, &rec, 2, 260_000, 0, 1780, null);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
    touch(&tp, &rec, 2, 270_000, 0, -1, 0, 0);

    typeKey(&activity, &tp, &rec, 30, 1, 3_000_000);
    touch(&tp, &rec, 3, 50_000, 0, 3, 1500, 1500);
    typeKey(&activity, &tp, &rec, 30, 0, 3_060_000);
    typeKey(&activity, &tp, &rec, 48, 1, 3_100_000);
    typeKey(&activity, &tp, &rec, 48, 0, 3_150_000);
    moveSlot(&tp, &rec, 3, 700_000, 0, 1600, null);
    moveSlot(&tp, &rec, 3, 710_000, 0, 1700, null);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
}

fn stickEv(usec: isize, @"type": u16, code: u16, value: i32) InputEvent {
    return .{ .sec = 1, .usec = usec, .type = @"type", .code = code, .value = value };
}

test "trackpoint activity needs three motion frames, ignores buttons and only pauses existing touches" {
    var stick: TrackpointActivity = .{};
    try std.testing.expect(!stick.processEvent(stickEv(0, EV_KEY, BTN_LEFT, 1)));
    try std.testing.expect(!stick.processEvent(stickEv(0, EV_SYN, SYN_REPORT, 0)));
    try std.testing.expect(!stick.processEvent(stickEv(10_000, EV_REL, REL_X, 1)));
    try std.testing.expect(!stick.processEvent(stickEv(10_000, EV_REL, REL_Y, 1)));
    try std.testing.expect(!stick.processEvent(stickEv(10_000, EV_SYN, SYN_REPORT, 0)));
    try std.testing.expect(!stick.processEvent(stickEv(20_000, EV_REL, REL_X, 1)));
    try std.testing.expect(!stick.processEvent(stickEv(20_000, EV_SYN, SYN_REPORT, 0)));
    try std.testing.expect(!stick.processEvent(stickEv(30_000, EV_REL, REL_X, 0)));
    try std.testing.expect(!stick.processEvent(stickEv(30_000, EV_SYN, SYN_REPORT, 0)));
    try std.testing.expect(!stick.processEvent(stickEv(600_000, EV_REL, REL_X, 1)));
    try std.testing.expect(!stick.processEvent(stickEv(600_000, EV_SYN, SYN_REPORT, 0)));
    _ = stick.processEvent(stickEv(610_000, EV_REL, REL_X, 1));
    try std.testing.expect(!stick.processEvent(stickEv(610_000, EV_SYN, SYN_REPORT, 0)));
    _ = stick.processEvent(stickEv(620_000, EV_REL, REL_X, 1));
    try std.testing.expect(stick.processEvent(stickEv(620_000, EV_SYN, SYN_REPORT, 0)));

    var activity: Activity = .{};
    var tp = testTouchpad();
    tp.activity = &activity;
    var rec: Recorder = .{};

    touch(&tp, &rec, 2, 0, 0, 1, 1500, 1500);
    activity.trackpointMoved(2_010_000);
    tp.stopActions(2010, rec.sink());
    moveSlot(&tp, &rec, 2, 100_000, 0, 1600, null);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    moveSlot(&tp, &rec, 2, 400_000, 0, 1680, null);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    touch(&tp, &rec, 2, 410_000, 0, -1, 0, 0);

    activity.trackpointMoved(3_000_000);
    tp.stopActions(3000, rec.sink());
    touch(&tp, &rec, 3, 100_000, 0, 2, 1500, 1500);
    moveSlot(&tp, &rec, 3, 200_000, 0, 1600, null);
    moveSlot(&tp, &rec, 3, 350_000, 0, 1700, null);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    moveSlot(&tp, &rec, 3, 360_000, 0, 1780, null);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
}

test "palm rejection edge escape requires horizontal motion and honours multifinger and top edge" {
    var dev = testTouchpad();
    var rec: Recorder = .{};

    touch(&dev, &rec, 1, 0, 0, 1, 80, 1000);
    moveSlot(&dev, &rec, 1, 50_000, 0, 400, 1600);
    moveSlot(&dev, &rec, 1, 60_000, 0, 480, null);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    touch(&dev, &rec, 1, 70_000, 0, -1, 0, 0);

    touch(&dev, &rec, 2, 0, 0, 2, 1500, 1500);
    touch(&dev, &rec, 2, 10_000, 1, 3, 3950, 1500);
    try std.testing.expectEqual(PalmState.none, dev.slots[1].palm.state);
    sendMtTouch(&dev, &rec, 2, 20_000, 0, -1, 0, 0);
    touch(&dev, &rec, 2, 20_000, 1, -1, 0, 0);

    touch(&dev, &rec, 3, 0, 0, 4, 2000, 50);
    try std.testing.expectEqual(PalmState.edge, dev.slots[0].palm.state);
    moveSlot(&dev, &rec, 3, 50_000, 0, 2000, 300);
    try std.testing.expectEqual(PalmState.none, dev.slots[0].palm.state);
    touch(&dev, &rec, 3, 60_000, 0, -1, 0, 0);

    dev.has_topbuttons = true;
    dev.palm_edges = dev.palmEdges();
    touch(&dev, &rec, 4, 0, 0, 5, 2000, 50);
    try std.testing.expectEqual(PalmState.none, dev.slots[0].palm.state);
}

test "palm edge direction matches libinput xy_get_direction" {
    const D = Device;
    try std.testing.expectEqual(D.dir_e | D.dir_ne | D.dir_se, D.xyDirection(1.0, 0.0));
    try std.testing.expectEqual(D.dir_e, D.xyDirection(5.0, 0.0));
    try std.testing.expectEqual(D.dir_s, D.xyDirection(0.0, 5.0));
    try std.testing.expectEqual(D.dir_n, D.xyDirection(0.0, -5.0));
    try std.testing.expectEqual(D.dir_w, D.xyDirection(-5.0, 0.0));
    try std.testing.expectEqual(D.dir_se, D.xyDirection(5.0, 5.0));
    try std.testing.expectEqual(D.dir_e | D.dir_se, D.xyDirection(5.0, 2.5));
}

test "two-finger scrolling locks to the axis it moves along" {
    var lock: ScrollLock = .{};
    var t: i64 = 1_000_000;
    for (0..20) |_| {
        _ = lock.apply(0.15, -1.0, t);
        t += 7_000;
    }
    try std.testing.expect(lock.active_v and !lock.active_h);
    const out = lock.apply(0.4, -0.5, t);
    try std.testing.expectEqual(@as(f64, 0), out[0]);
    try std.testing.expectEqual(@as(f64, -0.5), out[1]);

    lock = .{};
    for (0..20) |_| {
        _ = lock.apply(1.0, 0.1, t);
        t += 7_000;
    }
    try std.testing.expect(lock.active_h and !lock.active_v);
    try std.testing.expectEqual(@as(f64, 0), lock.apply(1.0, 0.3, t)[1]);

    lock = .{};
    for (0..20) |_| {
        _ = lock.apply(1.0, 1.0, t);
        t += 7_000;
    }
    try std.testing.expect(lock.active_h and lock.active_v);
}
