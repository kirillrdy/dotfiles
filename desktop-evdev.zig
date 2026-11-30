//! Native Linux input (evdev) and hotplug (NETLINK_KOBJECT_UEVENT) backend for
//! the compositor, replacing libinput and libudev. Reads keyboards, relative
//! mice, absolute pointers (e.g. VM tablets) and multitouch touchpads directly
//! from /dev/input/event* through kernel ioctls and structs.
const std = @import("std");
const linux = std.os.linux;

// ------------------------------------------------------------------ Linux evdev ABI

pub const InputEvent = extern struct {
    sec: isize = 0,
    usec: isize = 0,
    type: u16 = 0,
    code: u16 = 0,
    value: i32 = 0,

    pub fn timeMs(self: InputEvent) u32 {
        const ms: i64 = @as(i64, self.sec) * 1000 + @divTrunc(@as(i64, self.usec), 1000);
        return @truncate(@as(u64, @bitCast(ms)));
    }

    pub fn timeUs(self: InputEvent) i64 {
        return @as(i64, self.sec) * 1_000_000 + @as(i64, self.usec);
    }
};

pub const AbsInfo = extern struct {
    value: i32 = 0,
    minimum: i32 = 0,
    maximum: i32 = 0,
    fuzz: i32 = 0,
    flat: i32 = 0,
    resolution: i32 = 0,
};

pub const EV_SYN: u16 = 0x00;
pub const EV_KEY: u16 = 0x01;
pub const EV_REL: u16 = 0x02;
pub const EV_ABS: u16 = 0x03;
pub const EV_LED: u16 = 0x11;

pub const SYN_REPORT: u16 = 0;
pub const SYN_DROPPED: u16 = 3;

pub const REL_X: u16 = 0x00;
pub const REL_Y: u16 = 0x01;
pub const REL_HWHEEL: u16 = 0x06;
pub const REL_WHEEL: u16 = 0x08;
pub const REL_WHEEL_HI_RES: u16 = 0x0b;
pub const REL_HWHEEL_HI_RES: u16 = 0x0c;

pub const ABS_X: u16 = 0x00;
pub const ABS_Y: u16 = 0x01;
pub const ABS_MT_SLOT: u16 = 0x2f;
pub const ABS_MT_TOUCH_MAJOR: u16 = 0x30;
pub const ABS_MT_POSITION_X: u16 = 0x35;
pub const ABS_MT_POSITION_Y: u16 = 0x36;
pub const ABS_MT_TOOL_TYPE: u16 = 0x37;
pub const ABS_MT_TRACKING_ID: u16 = 0x39;
pub const ABS_MT_PRESSURE: u16 = 0x3a;

pub const MT_TOOL_FINGER: i32 = 0;
pub const MT_TOOL_PALM: i32 = 2;

pub const KEY_LEFTCTRL: u16 = 29;
pub const KEY_LEFTSHIFT: u16 = 42;
pub const KEY_RIGHTSHIFT: u16 = 54;
pub const KEY_LEFTALT: u16 = 56;
pub const KEY_CAPSLOCK: u16 = 58;
pub const KEY_NUMLOCK: u16 = 69;
pub const KEY_SCROLLLOCK: u16 = 70;
pub const KEY_RIGHTCTRL: u16 = 97;
pub const KEY_SYSRQ: u16 = 99;
pub const KEY_RIGHTALT: u16 = 100;
pub const KEY_MUTE: u16 = 113;
pub const KEY_VOLUMEDOWN: u16 = 114;
pub const KEY_VOLUMEUP: u16 = 115;
pub const KEY_POWER: u16 = 116;
pub const KEY_PAUSE: u16 = 119;
pub const KEY_LEFTMETA: u16 = 125;
pub const KEY_RIGHTMETA: u16 = 126;
pub const KEY_COMPOSE: u16 = 127;
pub const KEY_SLEEP: u16 = 142;
pub const KEY_WAKEUP: u16 = 143;
pub const KEY_BRIGHTNESSDOWN: u16 = 224;
pub const KEY_BRIGHTNESSUP: u16 = 225;
pub const KEY_FN: u16 = 0x1d0;

pub const BTN_MOUSE: u16 = 0x110;
pub const BTN_LEFT: u16 = 0x110;
pub const BTN_RIGHT: u16 = 0x111;
pub const BTN_MIDDLE: u16 = 0x112;
pub const BTN_TASK: u16 = 0x117;
pub const BTN_TOOL_FINGER: u16 = 0x145;
pub const BTN_TOUCH: u16 = 0x14a;
pub const BTN_TOOL_DOUBLETAP: u16 = 0x14d;
pub const BTN_TOOL_TRIPLETAP: u16 = 0x14e;

pub const KEY_MAX: usize = 0x2ff;
pub const REL_MAX: usize = 0x0f;
pub const ABS_MAX: usize = 0x3f;
pub const LED_MAX: usize = 0x0f;
pub const INPUT_PROP_MAX: usize = 0x1f;

pub const INPUT_PROP_POINTER: u16 = 0x00;
pub const INPUT_PROP_DIRECT: u16 = 0x01;
pub const INPUT_PROP_BUTTONPAD: u16 = 0x02;
pub const INPUT_PROP_POINTING_STICK: u16 = 0x05;

pub const LED_NUML: u16 = 0x00;
pub const LED_CAPSL: u16 = 0x01;
pub const LED_SCROLLL: u16 = 0x02;

pub const led_num_lock: u32 = 1 << 0;
pub const led_caps_lock: u32 = 1 << 1;
pub const led_scroll_lock: u32 = 1 << 2;

pub const axis_vertical: u32 = 0;
pub const axis_horizontal: u32 = 1;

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

// ------------------------------------------------------------------ Netlink uevents

pub const Uevent = struct {
    action: []const u8 = "",
    subsystem: []const u8 = "",
    devname: []const u8 = "",

    pub fn parse(packet: []const u8) Uevent {
        var event: Uevent = .{};
        var it = std.mem.splitScalar(u8, packet, 0);
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "ACTION=")) {
                event.action = line["ACTION=".len..];
            } else if (std.mem.startsWith(u8, line, "SUBSYSTEM=")) {
                event.subsystem = line["SUBSYSTEM=".len..];
            } else if (std.mem.startsWith(u8, line, "DEVNAME=")) {
                event.devname = line["DEVNAME=".len..];
            }
        }
        return event;
    }
};

/// Kernel uevent monitor on NETLINK_KOBJECT_UEVENT (group 1).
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

    /// Reads one pending uevent into `buffer`, or null when the socket is drained.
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

// ------------------------------------------------------------------ Emitted events

pub const ScrollSource = enum { wheel, finger, continuous };

pub const Event = union(enum) {
    key: struct { time: u32, code: u32, pressed: bool },
    motion: struct { time: u32, dx: f64, dy: f64 },
    /// Normalized to [0, 1] across the device's physical range.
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
};

pub const EventHandler = *const fn (user_data: ?*anyopaque, event: Event) void;

pub const Interface = struct {
    open_restricted: *const fn (path: [*:0]const u8, user_data: ?*anyopaque) ?linux.fd_t,
    close_restricted: *const fn (fd: linux.fd_t, user_data: ?*anyopaque) void,
};

// ------------------------------------------------------------------ Device state

const max_slots = 10;

/// Libinput-style adaptive pointer acceleration (1000 DPI normalized baseline).
pub const PointerAccel = struct {
    pub const Profile = enum { mouse, touchpad };

    const history_len = 16;
    const motion_timeout_us: i64 = 1_000_000;
    const max_velocity_window_us: i64 = 300_000;
    const max_velocity_diff: f64 = 1.0; // units/ms
    const default_dt_us: i64 = 10_000; // 10ms fallback after a pause

    // Default libinput linear mouse profile constants (speed = 0.0, 1000 DPI).
    const threshold: f64 = 0.4; // units/ms (~10 mm/s)
    const max_accel: f64 = 2.0;
    const incline: f64 = 1.1;

    // Default libinput linear touchpad profile constants (speed = 0.0, 1000 DPI).
    pub const dpi_per_mm: f64 = 1000.0 / 25.4;
    const tp_magic_slowdown: f64 = 0.2968;
    const tp_threshold_mm_s: f64 = 40.0; // mm/s
    const tp_max_accel: f64 = 3.0;
    const tp_incline_mm_s: f64 = 0.011; // per mm/s

    const Sample = struct {
        dx: f64 = 0,
        dy: f64 = 0,
        time_us: i64 = 0,
    };

    kind: Profile = .mouse,
    samples: [history_len]Sample = @splat(.{}),
    head: usize = 0,
    count: usize = 0,
    last_velocity: f64 = 0, // units/ms

    pub fn reset(self: *PointerAccel) void {
        self.* = .{ .kind = self.kind };
    }

    /// Maps mouse input velocity (units/ms at 1000 DPI) to a unitless acceleration factor.
    pub fn profile(speed_ms: f64) f64 {
        const s1 = @min(1.0, 0.3 + speed_ms * 10.0);
        const s2 = 1.0 + (speed_ms - threshold) * incline;
        return @min(max_accel, if (s2 > 1.0) s2 else s1);
    }

    /// Maps touchpad input velocity (units/ms at 1000 DPI) to a unitless acceleration factor,
    /// including libinput's TP_MAGIC_SLOWDOWN scaling.
    pub fn touchpadProfile(speed_ms: f64) f64 {
        const speed_mm_s = speed_ms * 25.4;
        const s1 = @min(1.0, 0.3 + speed_mm_s * 0.1);
        const s2 = 1.0 + (speed_mm_s - tp_threshold_mm_s) * tp_incline_mm_s;
        return @min(tp_max_accel, if (s2 > 1.0) s2 else s1) * tp_magic_slowdown;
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

            // Stop averaging across sharp direction changes (> ~45 deg).
            const dot = dx * s.dx + dy * s.dy;
            const mag = std.math.hypot(dx, dy) * std.math.hypot(s.dx, s.dy);
            if (mag > 0 and dot < mag * 0.707) break;

            sum_dx += s.dx;
            sum_dy += s.dy;
        }

        if (!have_initial) {
            return std.math.hypot(sum_dx, sum_dy) / (@as(f64, @floatFromInt(default_dt_us)) / 1000.0);
        }
        return result;
    }

    /// Accelerates raw relative mouse deltas (dx, dy) at monotonic timestamp `now_us`.
    pub fn apply(self: *PointerAccel, dx: f64, dy: f64, now_us: i64) [2]f64 {
        const prev_time = if (self.count > 0) self.samples[(self.head + history_len - 1) % history_len].time_us else 0;
        const timed_out = self.count == 0 or now_us <= prev_time or (now_us - prev_time) > motion_timeout_us;
        const v = self.velocityMs(dx, dy, now_us);
        const v_prev = if (timed_out) v else self.last_velocity;
        const v_mid = (v_prev + v) * 0.5;
        // Simpson's rule smoothing across velocity transitions, matching libinput.
        const factor = (self.evalProfile(v_prev) + 4.0 * self.evalProfile(v_mid) + self.evalProfile(v)) / 6.0;

        self.samples[self.head] = .{ .dx = dx, .dy = dy, .time_us = now_us };
        self.head = (self.head + 1) % history_len;
        if (self.count < history_len) self.count += 1;
        self.last_velocity = v;

        return .{ dx * factor, dy * factor };
    }
};

pub const PalmState = enum {
    none,
    edge,
    typing,
    trackpoint,
    tool_palm,
    pressure,
    size,
};

/// Libinput-style disable-while-typing (DWT) tracker across keyboard events.
pub const KeyboardDwt = struct {
    pub const timeout_short_us: i64 = 200_000;
    pub const timeout_long_us: i64 = 500_000;

    mod_mask: u8 = 0,
    typing_keys: [4]u64 = @splat(0),
    active_until_us: i64 = 0,
    in_typing_burst: bool = false,

    fn nonShiftModBit(code: u16) ?u8 {
        return switch (code) {
            KEY_LEFTCTRL => 1 << 0,
            KEY_RIGHTCTRL => 1 << 1,
            KEY_LEFTALT => 1 << 2,
            KEY_RIGHTALT => 1 << 3,
            KEY_LEFTMETA => 1 << 4,
            KEY_RIGHTMETA => 1 << 5,
            else => null,
        };
    }

    fn shouldIgnoreKey(code: u16) bool {
        if (code == 0 or code >= 256) return true;
        return switch (code) {
            KEY_LEFTSHIFT,
            KEY_RIGHTSHIFT,
            KEY_CAPSLOCK,
            KEY_NUMLOCK,
            KEY_SCROLLLOCK,
            KEY_SYSRQ,
            KEY_PAUSE,
            KEY_POWER,
            KEY_COMPOSE,
            KEY_SLEEP,
            KEY_WAKEUP,
            KEY_MUTE,
            KEY_VOLUMEDOWN,
            KEY_VOLUMEUP,
            KEY_BRIGHTNESSDOWN,
            KEY_BRIGHTNESSUP,
            KEY_FN,
            => true,
            else => false,
        };
    }

    pub fn keysDown(self: *const KeyboardDwt) bool {
        for (self.typing_keys) |word| if (word != 0) return true;
        return false;
    }

    fn keyCount(self: *const KeyboardDwt) u32 {
        var total: u32 = 0;
        for (self.typing_keys) |word| total += @popCount(word);
        return total;
    }

    /// Processes a keyboard EV_KEY event. Returns true if touchpad DWT state should be updated.
    pub fn processKey(self: *KeyboardDwt, code: u16, value: i32, now_us: i64) bool {
        if (value != 0 and value != 1) return false;
        const pressed = value == 1;

        if (nonShiftModBit(code)) |bit| {
            if (pressed) self.mod_mask |= bit else self.mod_mask &= ~bit;
            return false;
        }
        if (shouldIgnoreKey(code)) return false;

        const word_idx = code >> 6;
        const bit_mask: u64 = @as(u64, 1) << @intCast(code & 63);

        if (pressed) {
            // Non-Shift modifier combos (Ctrl+C, Alt+drag, Super+drag) do not trigger DWT.
            if (self.mod_mask != 0) return false;
            self.typing_keys[word_idx] |= bit_mask;
            self.in_typing_burst = (now_us < self.active_until_us) or (self.keyCount() > 1);
            const timeout = if (self.in_typing_burst) timeout_long_us else timeout_short_us;
            self.active_until_us = @max(self.active_until_us, now_us + timeout);
            return true;
        } else {
            if ((self.typing_keys[word_idx] & bit_mask) == 0) return false;
            self.typing_keys[word_idx] &= ~bit_mask;
            const timeout = if (self.in_typing_burst) timeout_long_us else timeout_short_us;
            self.active_until_us = @max(self.active_until_us, now_us + timeout);
            return true;
        }
    }
};

const TouchSlot = struct {
    tracking_id: i32 = -1,
    x: i32 = 0,
    y: i32 = 0,
    prev_x: i32 = 0,
    prev_y: i32 = 0,
    have_pos: bool = false,
    have_prev: bool = false,
    is_new: bool = false,
    palm: PalmState = .none,
    palm_time_us: i64 = 0,
    tool_type: i32 = MT_TOOL_FINGER,
    pressure: i32 = 0,
    touch_major: i32 = 0,
};

pub const Device = struct {
    pub const palm_edge_timeout_us: i64 = 200_000;
    pub const trackpoint_activity_timeout_us: i64 = 300_000;

    fd: linux.fd_t,
    path_buf: [64]u8 = @splat(0),
    path_len: usize = 0,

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
    has_mt_pressure: bool = false,
    has_mt_touch_major: bool = false,

    abs_x: AbsInfo = .{},
    abs_y: AbsInfo = .{},
    abs_pressure: AbsInfo = .{},
    abs_touch_major: AbsInfo = .{},

    // Pending relative deltas within one SYN_REPORT frame.
    rel_dx: i32 = 0,
    rel_dy: i32 = 0,
    rel_wheel: i32 = 0,
    rel_hwheel: i32 = 0,
    rel_wheel_hi: i32 = 0,
    rel_hwheel_hi: i32 = 0,
    rel_accel: PointerAccel = .{},

    // Pending absolute pointer position.
    cur_abs_x: i32 = 0,
    cur_abs_y: i32 = 0,
    abs_dirty: bool = false,

    // Touchpad state (MT protocol B + single-touch fallback).
    slots: [max_slots]TouchSlot = @splat(.{}),
    current_slot: usize = 0,
    st_touch: bool = false,
    st_is_new: bool = false,
    st_palm: PalmState = .none,
    st_palm_time_us: i64 = 0,
    st_fingers: u8 = 0,
    st_x: i32 = 0,
    st_y: i32 = 0,
    st_prev_x: i32 = 0,
    st_prev_y: i32 = 0,
    st_have_prev: bool = false,
    prev_active_fingers: u8 = 0,
    scrolling_v: bool = false,
    scrolling_h: bool = false,
    touch_accel: PointerAccel = .{ .kind = .touchpad },
    dwt_until_us: i64 = 0,
    dwt_keys_down: bool = false,
    dwtp_until_us: i64 = 0,
    /// Button code actually emitted when a clickpad's BTN_LEFT is held.
    clickpad_button: ?u16 = null,

    pub fn path(self: *const Device) [:0]const u8 {
        return self.path_buf[0..self.path_len :0];
    }

    /// Queries capabilities of an open evdev file descriptor.
    pub fn probe(fd: linux.fd_t, dev_path: []const u8) Device {
        var dev: Device = .{ .fd = fd };
        const n = @min(dev_path.len, dev.path_buf.len - 1);
        @memcpy(dev.path_buf[0..n], dev_path[0..n]);
        dev.path_buf[n] = 0;
        dev.path_len = n;

        // Request monotonic timestamps so event times match the compositor's clock.
        var clock_id: i32 = @intCast(@intFromEnum(linux.CLOCK.MONOTONIC));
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
        dev.is_pointing_stick = bitSet(&prop_bits, INPUT_PROP_POINTING_STICK);

        // Keyboards advertise standard key codes (KEY_ESC..KEY_MICMUTE, 1..255).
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
                _ = linux.ioctl(fd, eviocgabs(ABS_MT_POSITION_X), @intFromPtr(&dev.abs_x));
                _ = linux.ioctl(fd, eviocgabs(ABS_MT_POSITION_Y), @intFromPtr(&dev.abs_y));
                if (bitSet(&abs_bits, ABS_MT_PRESSURE)) {
                    dev.has_mt_pressure = true;
                    _ = linux.ioctl(fd, eviocgabs(ABS_MT_PRESSURE), @intFromPtr(&dev.abs_pressure));
                }
                if (bitSet(&abs_bits, ABS_MT_TOUCH_MAJOR)) {
                    dev.has_mt_touch_major = true;
                    _ = linux.ioctl(fd, eviocgabs(ABS_MT_TOUCH_MAJOR), @intFromPtr(&dev.abs_touch_major));
                }
            } else {
                _ = linux.ioctl(fd, eviocgabs(ABS_X), @intFromPtr(&dev.abs_x));
                _ = linux.ioctl(fd, eviocgabs(ABS_Y), @intFromPtr(&dev.abs_y));
            }
        } else if (has_st_abs and !has_finger) {
            dev.is_absolute = true;
            _ = linux.ioctl(fd, eviocgabs(ABS_X), @intFromPtr(&dev.abs_x));
            _ = linux.ioctl(fd, eviocgabs(ABS_Y), @intFromPtr(&dev.abs_y));
            dev.cur_abs_x = dev.abs_x.value;
            dev.cur_abs_y = dev.abs_y.value;
        }

        return dev;
    }

    pub fn useful(self: *const Device) bool {
        return self.is_keyboard or self.is_relative or self.is_absolute or self.is_touchpad;
    }

    pub fn setLeds(self: *const Device, leds: u32) void {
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

    fn resetTouch(self: *Device, time: u32, handler: EventHandler, user_data: ?*anyopaque) void {
        self.slots = @splat(.{});
        self.st_touch = false;
        self.st_is_new = false;
        self.st_palm = .none;
        self.st_palm_time_us = 0;
        self.st_fingers = 0;
        self.st_have_prev = false;
        self.prev_active_fingers = 0;
        self.touch_accel.reset();
        self.endScroll(time, handler, user_data);
    }

    fn endScroll(self: *Device, time: u32, handler: EventHandler, user_data: ?*anyopaque) void {
        if (self.scrolling_v) {
            self.scrolling_v = false;
            handler(user_data, .{ .scroll = .{ .time = time, .axis = axis_vertical, .value = 0, .value120 = null, .source = .finger, .inverted = true, .stop = true } });
        }
        if (self.scrolling_h) {
            self.scrolling_h = false;
            handler(user_data, .{ .scroll = .{ .time = time, .axis = axis_horizontal, .value = 0, .value120 = null, .source = .finger, .inverted = true, .stop = true } });
        }
    }

    fn palmEdgeBounds(self: *const Device) ?struct { left: i32, right: i32 } {
        const span = self.abs_x.maximum - self.abs_x.minimum;
        if (span <= 0) return null;
        const res_x = resolution(self.abs_x);
        const width_mm = @as(f64, @floatFromInt(span)) / res_x;
        // Libinput only enables edge palm zones on touchpads >= 70mm wide.
        if (width_mm < 70.0) return null;
        const edge_mm = @min(width_mm * 0.05, 8.0);
        const edge_units: i32 = @intFromFloat(@round(edge_mm * res_x));
        return .{
            .left = self.abs_x.minimum + edge_units,
            .right = self.abs_x.maximum - edge_units,
        };
    }

    fn inPalmEdge(self: *const Device, x: i32) bool {
        const bounds = self.palmEdgeBounds() orelse return false;
        return x < bounds.left or x > bounds.right;
    }

    fn isPalmPressure(self: *const Device, pressure: i32) bool {
        if (!self.has_mt_pressure) return false;
        const span = self.abs_pressure.maximum - self.abs_pressure.minimum;
        if (span < 100) return false;
        const threshold = self.abs_pressure.minimum + @divTrunc(span * 130, 255);
        return pressure >= threshold;
    }

    fn isPalmSize(self: *const Device, major: i32) bool {
        if (!self.has_mt_touch_major or self.abs_touch_major.resolution <= 0) return false;
        return major >= self.abs_touch_major.resolution * 22;
    }

    fn isDwtActive(self: *const Device, now_us: i64) bool {
        return self.dwt_keys_down or now_us < self.dwt_until_us;
    }

    fn isDwtpActive(self: *const Device, now_us: i64) bool {
        return now_us < self.dwtp_until_us;
    }

    fn markActiveTouchesPalm(self: *Device, reason: PalmState, time: u32, handler: EventHandler, user_data: ?*anyopaque) void {
        var marked = false;
        if (self.is_mt) {
            for (&self.slots) |*slot| {
                if (slot.tracking_id >= 0 and slot.palm == .none) {
                    slot.palm = reason;
                    marked = true;
                }
            }
        } else if (self.st_touch and self.st_palm == .none) {
            self.st_palm = reason;
            marked = true;
        }
        if (marked) {
            self.touch_accel.reset();
            self.endScroll(time, handler, user_data);
        }
    }

    /// Notifies a touchpad of typing activity for libinput-style disable-while-typing.
    pub fn onKeyboardActivity(self: *Device, dwt_until_us: i64, keys_down: bool, time: u32, handler: EventHandler, user_data: ?*anyopaque) void {
        if (!self.is_touchpad) return;
        self.dwt_until_us = @max(self.dwt_until_us, dwt_until_us);
        self.dwt_keys_down = keys_down;
        if (self.clickpad_button == null) {
            self.markActiveTouchesPalm(.typing, time, handler, user_data);
        }
    }

    /// Notifies a touchpad of pointing-stick (TrackPoint) activity.
    pub fn onTrackpointActivity(self: *Device, now_us: i64, time: u32, handler: EventHandler, user_data: ?*anyopaque) void {
        if (!self.is_touchpad) return;
        self.dwtp_until_us = @max(self.dwtp_until_us, now_us + trackpoint_activity_timeout_us);
        if (self.clickpad_button == null) {
            self.markActiveTouchesPalm(.trackpoint, time, handler, user_data);
        }
    }

    fn updatePalmState(self: *Device, now_us: i64) void {
        if (self.is_mt) {
            for (&self.slots) |*slot| {
                if (slot.tracking_id < 0 or !slot.have_pos) continue;
                if (slot.is_new) {
                    slot.is_new = false;
                    slot.palm_time_us = now_us;
                    if (self.isDwtActive(now_us)) {
                        slot.palm = .typing;
                    } else if (self.isDwtpActive(now_us)) {
                        slot.palm = .trackpoint;
                    } else if (self.inPalmEdge(slot.x)) {
                        slot.palm = .edge;
                    }
                }
                if (slot.tool_type == MT_TOOL_PALM) {
                    slot.palm = .tool_palm;
                } else if (self.isPalmPressure(slot.pressure)) {
                    slot.palm = .pressure;
                } else if (self.isPalmSize(slot.touch_major)) {
                    slot.palm = .size;
                }
                if (slot.palm == .edge and !self.inPalmEdge(slot.x)) {
                    // Intentional swipe starting near the edge un-palms if it leaves within 200ms.
                    if (now_us >= slot.palm_time_us and (now_us - slot.palm_time_us) < palm_edge_timeout_us) {
                        slot.palm = .none;
                        slot.have_prev = false;
                    }
                }
            }
        } else if (self.st_touch) {
            if (self.st_is_new) {
                self.st_is_new = false;
                self.st_palm_time_us = now_us;
                if (self.isDwtActive(now_us)) {
                    self.st_palm = .typing;
                } else if (self.isDwtpActive(now_us)) {
                    self.st_palm = .trackpoint;
                } else if (self.inPalmEdge(self.st_x)) {
                    self.st_palm = .edge;
                }
            }
            if (self.st_palm == .edge and !self.inPalmEdge(self.st_x)) {
                if (now_us >= self.st_palm_time_us and (now_us - self.st_palm_time_us) < palm_edge_timeout_us) {
                    self.st_palm = .none;
                    self.st_have_prev = false;
                }
            }
        }
    }

    fn activeFingerCount(self: *const Device) u8 {
        if (self.is_mt) {
            var count: u8 = 0;
            for (self.slots) |slot| if (slot.tracking_id >= 0 and slot.palm == .none) {
                count += 1;
            };
            return count;
        }
        if (!self.st_touch or self.st_palm != .none) return 0;
        return if (self.st_fingers > 0) self.st_fingers else 1;
    }

    fn resolution(info: AbsInfo) f64 {
        if (info.resolution > 0) return @floatFromInt(info.resolution);
        const span = info.maximum - info.minimum;
        // Assume ~100mm touchpad width if firmware omits resolution.
        if (span > 0) return @as(f64, @floatFromInt(span)) / 100.0;
        return 40.0;
    }

    /// Feeds one raw evdev InputEvent into the device state machine.
    pub fn processEvent(self: *Device, ev: InputEvent, handler: EventHandler, user_data: ?*anyopaque) void {
        const time = ev.timeMs();
        switch (ev.type) {
            EV_KEY => {
                // Ignore kernel auto-repeat (value == 2); Wayland handles repeat.
                if (ev.value != 0 and ev.value != 1) return;
                const pressed = ev.value == 1;
                if (self.is_touchpad) {
                    if (ev.code == BTN_TOUCH) {
                        if (pressed and !self.st_touch) {
                            self.st_is_new = true;
                            self.st_palm = .none;
                        } else if (!pressed) {
                            self.st_is_new = false;
                            self.st_palm = .none;
                            self.st_have_prev = false;
                        }
                        self.st_touch = pressed;
                        return;
                    }
                    if (ev.code == BTN_TOOL_FINGER) {
                        if (pressed) self.st_fingers = @max(self.st_fingers, 1) else if (self.st_fingers == 1) self.st_fingers = 0;
                        return;
                    }
                    if (ev.code == BTN_TOOL_DOUBLETAP) {
                        if (pressed) self.st_fingers = 2 else if (self.st_fingers == 2) self.st_fingers = 1;
                        return;
                    }
                    if (ev.code == BTN_TOOL_TRIPLETAP) {
                        if (pressed) self.st_fingers = 3 else if (self.st_fingers == 3) self.st_fingers = 2;
                        return;
                    }
                    if (ev.code == BTN_LEFT and self.is_buttonpad) {
                        if (pressed) {
                            self.updatePalmState(ev.timeUs());
                            const fingers = self.activeFingerCount();
                            const mapped: u16 = if (fingers >= 3) BTN_MIDDLE else if (fingers == 2) BTN_RIGHT else BTN_LEFT;
                            self.clickpad_button = mapped;
                            handler(user_data, .{ .button = .{ .time = time, .button = mapped, .pressed = true } });
                        } else {
                            const mapped = self.clickpad_button orelse BTN_LEFT;
                            self.clickpad_button = null;
                            handler(user_data, .{ .button = .{ .time = time, .button = mapped, .pressed = false } });
                        }
                        return;
                    }
                }
                if (ev.code >= BTN_MOUSE and ev.code <= BTN_TASK) {
                    handler(user_data, .{ .button = .{ .time = time, .button = ev.code, .pressed = pressed } });
                } else if (self.is_keyboard and ev.code < BTN_MOUSE) {
                    handler(user_data, .{ .key = .{ .time = time, .code = ev.code, .pressed = pressed } });
                } else if (self.is_keyboard and ev.code >= 0x160) {
                    // Consumer / media keys (KEY_OK and above).
                    handler(user_data, .{ .key = .{ .time = time, .code = ev.code, .pressed = pressed } });
                }
            },
            EV_REL => switch (ev.code) {
                REL_X => self.rel_dx += ev.value,
                REL_Y => self.rel_dy += ev.value,
                REL_WHEEL => self.rel_wheel += ev.value,
                REL_HWHEEL => self.rel_hwheel += ev.value,
                REL_WHEEL_HI_RES => self.rel_wheel_hi += ev.value,
                REL_HWHEEL_HI_RES => self.rel_hwheel_hi += ev.value,
                else => {},
            },
            EV_ABS => {
                if (self.is_touchpad) {
                    if (self.is_mt) {
                        switch (ev.code) {
                            ABS_MT_SLOT => {
                                if (ev.value >= 0 and ev.value < max_slots) self.current_slot = @intCast(ev.value);
                            },
                            ABS_MT_TRACKING_ID => {
                                var slot = &self.slots[self.current_slot];
                                slot.tracking_id = ev.value;
                                if (ev.value < 0) {
                                    slot.* = .{};
                                } else {
                                    slot.have_prev = false;
                                    slot.is_new = true;
                                    slot.palm = .none;
                                    slot.tool_type = MT_TOOL_FINGER;
                                    slot.pressure = 0;
                                    slot.touch_major = 0;
                                }
                            },
                            ABS_MT_POSITION_X => {
                                var slot = &self.slots[self.current_slot];
                                slot.x = ev.value;
                                slot.have_pos = true;
                            },
                            ABS_MT_POSITION_Y => {
                                var slot = &self.slots[self.current_slot];
                                slot.y = ev.value;
                                slot.have_pos = true;
                            },
                            ABS_MT_TOOL_TYPE => {
                                var slot = &self.slots[self.current_slot];
                                slot.tool_type = ev.value;
                                if (ev.value == MT_TOOL_PALM) slot.palm = .tool_palm;
                            },
                            ABS_MT_PRESSURE => {
                                self.slots[self.current_slot].pressure = ev.value;
                            },
                            ABS_MT_TOUCH_MAJOR => {
                                self.slots[self.current_slot].touch_major = ev.value;
                            },
                            else => {},
                        }
                    } else {
                        switch (ev.code) {
                            ABS_X => self.st_x = ev.value,
                            ABS_Y => self.st_y = ev.value,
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
                    self.rel_dx = 0;
                    self.rel_dy = 0;
                    self.rel_wheel = 0;
                    self.rel_hwheel = 0;
                    self.rel_wheel_hi = 0;
                    self.rel_hwheel_hi = 0;
                    self.rel_accel.reset();
                    self.abs_dirty = false;
                    if (self.is_touchpad) self.resetTouch(time, handler, user_data);
                    return;
                }
                if (ev.code != SYN_REPORT) return;
                self.flushFrame(ev, handler, user_data);
            },
            else => {},
        }
    }

    fn flushFrame(self: *Device, syn: InputEvent, handler: EventHandler, user_data: ?*anyopaque) void {
        const time = syn.timeMs();
        const now_us = syn.timeUs();

        // Relative mouse motion & wheel scroll.
        if (self.rel_dx != 0 or self.rel_dy != 0) {
            const raw_dx: f64 = @floatFromInt(self.rel_dx);
            const raw_dy: f64 = @floatFromInt(self.rel_dy);
            self.rel_dx = 0;
            self.rel_dy = 0;
            const accel = self.rel_accel.apply(raw_dx, raw_dy, now_us);
            handler(user_data, .{ .motion = .{ .time = time, .dx = accel[0], .dy = accel[1] } });
        }

        const v120: i32 = if (self.has_hi_res_wheel) -self.rel_wheel_hi else -self.rel_wheel * 120;
        const h120: i32 = if (self.has_hi_res_hwheel) self.rel_hwheel_hi else self.rel_hwheel * 120;
        self.rel_wheel = 0;
        self.rel_hwheel = 0;
        self.rel_wheel_hi = 0;
        self.rel_hwheel_hi = 0;
        if (v120 != 0) {
            handler(user_data, .{ .scroll = .{
                .time = time,
                .axis = axis_vertical,
                .value = @as(f64, @floatFromInt(v120)) * (15.0 / 120.0),
                .value120 = v120,
                .source = .wheel,
                .inverted = false,
                .stop = false,
            } });
        }
        if (h120 != 0) {
            handler(user_data, .{ .scroll = .{
                .time = time,
                .axis = axis_horizontal,
                .value = @as(f64, @floatFromInt(h120)) * (15.0 / 120.0),
                .value120 = h120,
                .source = .wheel,
                .inverted = false,
                .stop = false,
            } });
        }

        // Absolute pointer (VM tablet).
        if (self.abs_dirty) {
            self.abs_dirty = false;
            const span_x = self.abs_x.maximum - self.abs_x.minimum;
            const span_y = self.abs_y.maximum - self.abs_y.minimum;
            if (span_x > 0 and span_y > 0) {
                const nx = std.math.clamp(@as(f64, @floatFromInt(self.cur_abs_x - self.abs_x.minimum)) / @as(f64, @floatFromInt(span_x)), 0.0, 1.0);
                const ny = std.math.clamp(@as(f64, @floatFromInt(self.cur_abs_y - self.abs_y.minimum)) / @as(f64, @floatFromInt(span_y)), 0.0, 1.0);
                handler(user_data, .{ .motion_absolute = .{ .time = time, .x = nx, .y = ny } });
            }
        }

        // Touchpad motion and two-finger natural scrolling.
        if (self.is_touchpad) self.flushTouchpad(time, now_us, handler, user_data);
    }

    fn flushTouchpad(self: *Device, time: u32, now_us: i64, handler: EventHandler, user_data: ?*anyopaque) void {
        self.updatePalmState(now_us);

        const res_x = resolution(self.abs_x);
        const res_y = resolution(self.abs_y);
        const active = self.activeFingerCount();
        const transition = active != self.prev_active_fingers;
        defer self.prev_active_fingers = active;

        if (active != 1 or transition) self.touch_accel.reset();
        if (active != 2) self.endScroll(time, handler, user_data);

        if (self.is_mt) {
            var sum_dx: f64 = 0;
            var sum_dy: f64 = 0;
            var moved_fingers: u8 = 0;
            for (&self.slots) |*slot| {
                if (slot.tracking_id < 0 or !slot.have_pos or slot.palm != .none) continue;
                if (slot.have_prev and !transition) {
                    sum_dx += @as(f64, @floatFromInt(slot.x - slot.prev_x)) / res_x;
                    sum_dy += @as(f64, @floatFromInt(slot.y - slot.prev_y)) / res_y;
                    moved_fingers += 1;
                }
                slot.prev_x = slot.x;
                slot.prev_y = slot.y;
                slot.have_prev = true;
            }
            if (moved_fingers == 0) return;
            const avg_dx = sum_dx / @as(f64, @floatFromInt(moved_fingers));
            const avg_dy = sum_dy / @as(f64, @floatFromInt(moved_fingers));
            self.emitTouchDelta(active, avg_dx, avg_dy, time, now_us, handler, user_data);
        } else {
            if (!self.st_touch or self.st_palm != .none) {
                self.st_have_prev = false;
                return;
            }
            defer {
                self.st_prev_x = self.st_x;
                self.st_prev_y = self.st_y;
                self.st_have_prev = true;
            }
            if (!self.st_have_prev or transition) return;
            const dx_mm = @as(f64, @floatFromInt(self.st_x - self.st_prev_x)) / res_x;
            const dy_mm = @as(f64, @floatFromInt(self.st_y - self.st_prev_y)) / res_y;
            self.emitTouchDelta(active, dx_mm, dy_mm, time, now_us, handler, user_data);
        }
    }

    fn emitTouchDelta(self: *Device, active: u8, dx_mm: f64, dy_mm: f64, time: u32, now_us: i64, handler: EventHandler, user_data: ?*anyopaque) void {
        if (active == 1) {
            if (dx_mm == 0 and dy_mm == 0) return;
            // Normalize mm to libinput's 1000 DPI units and apply touchpad acceleration.
            const accel = self.touch_accel.apply(dx_mm * PointerAccel.dpi_per_mm, dy_mm * PointerAccel.dpi_per_mm, now_us);
            if (@abs(accel[0]) > 0.01 or @abs(accel[1]) > 0.01) {
                handler(user_data, .{ .motion = .{ .time = time, .dx = accel[0], .dy = accel[1] } });
            }
        } else if (active == 2) {
            // Natural scrolling: fingers moving up (-dy) scroll content down (+axis).
            const scroll_scale = 8.0;
            const sv = -dy_mm * scroll_scale;
            const sh = -dx_mm * scroll_scale;
            if (@abs(sv) > 0.05) {
                self.scrolling_v = true;
                handler(user_data, .{ .scroll = .{ .time = time, .axis = axis_vertical, .value = sv, .value120 = null, .source = .finger, .inverted = true, .stop = false } });
            }
            if (@abs(sh) > 0.05) {
                self.scrolling_h = true;
                handler(user_data, .{ .scroll = .{ .time = time, .axis = axis_horizontal, .value = sh, .value120 = null, .source = .finger, .inverted = true, .stop = false } });
            }
        }
    }
};

// ------------------------------------------------------------------ Context

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    interface: Interface,
    user_data: ?*anyopaque,
    epoll_fd: linux.fd_t,
    uevent: ?UeventMonitor = null,
    devices: std.ArrayList(*Device) = .empty,
    leds: u32 = 0,
    suspended: bool = false,
    dwt: KeyboardDwt = .{},

    pub fn create(a: std.mem.Allocator, io: std.Io, interface: Interface, user_data: ?*anyopaque) !*Context {
        const ep = linux.epoll_create1(linux.EPOLL.CLOEXEC);
        if (linux.errno(ep) != .SUCCESS) return error.EpollFailed;
        const self = try a.create(Context);
        errdefer {
            _ = linux.close(@intCast(ep));
            a.destroy(self);
        }
        self.* = .{
            .allocator = a,
            .io = io,
            .interface = interface,
            .user_data = user_data,
            .epoll_fd = @intCast(ep),
        };
        if (UeventMonitor.open()) |mon| {
            self.uevent = mon;
            var ev = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .fd = mon.fd } };
            _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_ADD, mon.fd, &ev);
        } else |_| {}
        self.scan();
        return self;
    }

    pub fn destroy(self: *Context) void {
        self.closeAllDevices();
        self.devices.deinit(self.allocator);
        if (self.uevent) |*mon| mon.close();
        _ = linux.close(self.epoll_fd);
        self.allocator.destroy(self);
    }

    pub fn getFd(self: *const Context) linux.fd_t {
        return self.epoll_fd;
    }

    pub fn suspendDevices(self: *Context) void {
        if (self.suspended) return;
        self.suspended = true;
        self.dwt = .{};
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
        for (self.devices.items) |dev| {
            _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, dev.fd, null);
            self.interface.close_restricted(dev.fd, self.user_data);
            self.allocator.destroy(dev);
        }
        self.devices.clearRetainingCapacity();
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

    fn addDevice(self: *Context, path: [:0]const u8) void {
        if (self.suspended) return;
        for (self.devices.items) |existing| {
            if (std.mem.eql(u8, existing.path(), path)) return;
        }
        const fd = self.interface.open_restricted(path.ptr, self.user_data) orelse return;
        var probed = Device.probe(fd, path);
        if (!probed.useful()) {
            self.interface.close_restricted(fd, self.user_data);
            return;
        }
        const dev = self.allocator.create(Device) catch {
            self.interface.close_restricted(fd, self.user_data);
            return;
        };
        dev.* = probed;
        self.devices.append(self.allocator, dev) catch {
            self.allocator.destroy(dev);
            self.interface.close_restricted(fd, self.user_data);
            return;
        };
        var ev = linux.epoll_event{ .events = linux.EPOLL.IN, .data = .{ .fd = fd } };
        _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_ADD, fd, &ev);
        dev.setLeds(self.leds);
    }

    fn removeDeviceByPath(self: *Context, path: []const u8) void {
        for (self.devices.items, 0..) |dev, index| {
            if (std.mem.eql(u8, dev.path(), path)) {
                self.removeDeviceAt(index);
                return;
            }
        }
    }

    fn removeDeviceAt(self: *Context, index: usize) void {
        const dev = self.devices.swapRemove(index);
        if (dev.is_keyboard) {
            self.dwt = .{};
            for (self.devices.items) |other| {
                if (other.is_touchpad) other.dwt_keys_down = false;
            }
        }
        _ = linux.epoll_ctl(self.epoll_fd, linux.EPOLL.CTL_DEL, dev.fd, null);
        self.interface.close_restricted(dev.fd, self.user_data);
        self.allocator.destroy(dev);
    }

    fn notifyPalmArbitration(self: *Context, dev: *const Device, ev: InputEvent, handler: EventHandler, user_data: ?*anyopaque) void {
        if (dev.is_keyboard and ev.type == EV_KEY) {
            if (self.dwt.processKey(ev.code, ev.value, ev.timeUs())) {
                const keys_down = self.dwt.keysDown();
                const time = ev.timeMs();
                for (self.devices.items) |other| {
                    if (other.is_touchpad) other.onKeyboardActivity(self.dwt.active_until_us, keys_down, time, handler, user_data);
                }
            }
        }
        if (dev.is_pointing_stick) {
            const rel_move = ev.type == EV_REL and (ev.code == REL_X or ev.code == REL_Y) and ev.value != 0;
            const btn_event = ev.type == EV_KEY and ev.code >= BTN_MOUSE and ev.code <= BTN_TASK and (ev.value == 0 or ev.value == 1);
            if (rel_move or btn_event) {
                const now_us = ev.timeUs();
                const time = ev.timeMs();
                for (self.devices.items) |other| {
                    if (other.is_touchpad) other.onTrackpointActivity(now_us, time, handler, user_data);
                }
            }
        }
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
                self.removeDeviceByPath(path);
            }
        }
    }

    /// Reads all pending events from ready input devices and dispatches them.
    pub fn dispatch(self: *Context, handler: EventHandler, user_data: ?*anyopaque) void {
        var ready: [32]linux.epoll_event = undefined;
        const count = linux.epoll_wait(self.epoll_fd, &ready, ready.len, 0);
        if (linux.errno(count) != .SUCCESS) return;
        for (ready[0..@intCast(count)]) |item| {
            const fd = item.data.fd;
            if (self.uevent) |mon| if (fd == mon.fd) {
                self.drainUevents();
                continue;
            };
            const dev_index = for (self.devices.items, 0..) |dev, i| {
                if (dev.fd == fd) break i;
            } else continue;
            const dev = self.devices.items[dev_index];
            var batch: [64]InputEvent = undefined;
            var gone = false;
            while (true) {
                const bytes = std.mem.asBytes(&batch);
                const got = linux.read(fd, bytes.ptr, bytes.len);
                switch (linux.errno(got)) {
                    .SUCCESS => {
                        if (got == 0) {
                            gone = true;
                            break;
                        }
                        const events = @divTrunc(@as(usize, @intCast(got)), @sizeOf(InputEvent));
                        for (batch[0..events]) |ev| {
                            dev.processEvent(ev, handler, user_data);
                            self.notifyPalmArbitration(dev, ev, handler, user_data);
                        }
                    },
                    .AGAIN => break,
                    .INTR => continue,
                    .NODEV => {
                        gone = true;
                        break;
                    },
                    else => break,
                }
            }
            if (gone) self.removeDeviceAt(dev_index);
        }
    }
};

// ------------------------------------------------------------------ Tests

const Recorder = struct {
    events: [32]Event = undefined,
    count: usize = 0,

    fn handle(ptr: ?*anyopaque, ev: Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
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
    dev.processEvent(.{ .sec = 1, .usec = 500_000, .type = EV_KEY, .code = 30, .value = 1 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 600_000, .type = EV_KEY, .code = 30, .value = 2 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 700_000, .type = EV_KEY, .code = 30, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    try std.testing.expectEqual(@as(u32, 30), rec.events[0].key.code);
    try std.testing.expect(rec.events[0].key.pressed);
    try std.testing.expectEqual(@as(u32, 1500), rec.events[0].key.time);
    try std.testing.expect(!rec.events[1].key.pressed);
}

test "relative mouse accumulates motion and translates wheel direction" {
    var dev: Device = .{ .fd = -1, .is_relative = true, .has_hi_res_wheel = true };
    var rec: Recorder = .{};
    dev.processEvent(.{ .sec = 2, .usec = 0, .type = EV_REL, .code = REL_X, .value = 2 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 2, .usec = 0, .type = EV_REL, .code = REL_Y, .value = -1 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 2, .usec = 0, .type = EV_REL, .code = REL_WHEEL_HI_RES, .value = -120 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 2, .usec = 0, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    // Low-to-moderate speed (~0.22 units/ms) sits on the 1:1 plateau.
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), rec.events[0].motion.dx, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, -1.0), rec.events[0].motion.dy, 0.001);
    // Kernel -120 (scroll down) -> Wayland +120 (+15.0 px).
    try std.testing.expectEqual(@as(?i32, 120), rec.events[1].scroll.value120);
    try std.testing.expectApproxEqAbs(@as(f64, 15.0), rec.events[1].scroll.value, 0.001);
}

test "relative mouse pointer acceleration matches libinput linear curve" {
    // Profile checkpoints: slow precision, 1:1 plateau, and 2x fast cap.
    try std.testing.expectApproxEqAbs(@as(f64, 0.3), PointerAccel.profile(0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), PointerAccel.profile(0.07), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), PointerAccel.profile(0.4), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 2.0), PointerAccel.profile(1.5), 0.001);

    var accel: PointerAccel = .{};
    // Very slow micro-movement (1 count every 50ms = 0.02 units/ms -> factor ~0.5).
    _ = accel.apply(1, 0, 1_000_000);
    const slow = accel.apply(1, 0, 1_050_000);
    try std.testing.expect(slow[0] > 0.4 and slow[0] < 0.9);

    // Pause > 1s resets velocity tracking, then fast flick (20 counts / 8ms = 2.5 units/ms -> 2.0x).
    _ = accel.apply(20, 0, 3_000_000);
    const fast = accel.apply(20, 0, 3_008_000);
    try std.testing.expectApproxEqAbs(@as(f64, 40.0), fast[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), fast[1], 0.001);

    // Sharp direction reversal keeps accurate instantaneous velocity without cancelling deltas.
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
    dev.processEvent(.{ .type = EV_ABS, .code = ABS_X, .value = 250 }, Recorder.handle, &rec);
    dev.processEvent(.{ .type = EV_ABS, .code = ABS_Y, .value = 300 }, Recorder.handle, &rec);
    dev.processEvent(.{ .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expectApproxEqAbs(@as(f64, 0.25), rec.events[0].motion_absolute.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), rec.events[0].motion_absolute.y, 0.001);
}

test "multitouch touchpad emits single-finger motion, two-finger natural scroll and clickpad right-click" {
    var dev: Device = .{
        .fd = -1,
        .is_touchpad = true,
        .is_mt = true,
        .is_buttonpad = true,
        .abs_x = .{ .minimum = 0, .maximum = 4000, .resolution = 40 },
        .abs_y = .{ .minimum = 0, .maximum = 3000, .resolution = 40 },
    };
    var rec: Recorder = .{};

    // Finger 0 touches down at (400, 400) -> no motion yet.
    dev.processEvent(.{ .sec = 1, .usec = 0, .type = EV_ABS, .code = ABS_MT_SLOT, .value = 0 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 0, .type = EV_ABS, .code = ABS_MT_TRACKING_ID, .value = 1 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 0, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 400 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 0, .type = EV_ABS, .code = ABS_MT_POSITION_Y, .value = 400 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 0, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 0), rec.count);

    // Finger 0 moves +40 units (+1mm) in X -> emits positive dx motion.
    dev.processEvent(.{ .sec = 1, .usec = 10_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 440 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 10_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0].motion.dx > 0);

    // Second finger lands (transition frame -> no jump).
    dev.processEvent(.{ .sec = 1, .usec = 20_000, .type = EV_ABS, .code = ABS_MT_SLOT, .value = 1 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 20_000, .type = EV_ABS, .code = ABS_MT_TRACKING_ID, .value = 2 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 20_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 600 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 20_000, .type = EV_ABS, .code = ABS_MT_POSITION_Y, .value = 400 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 20_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 1), rec.count);

    // Two-finger clickpad press -> BTN_RIGHT.
    dev.processEvent(.{ .sec = 1, .usec = 25_000, .type = EV_KEY, .code = BTN_LEFT, .value = 1 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 26_000, .type = EV_KEY, .code = BTN_LEFT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
    try std.testing.expectEqual(@as(u32, BTN_RIGHT), rec.events[1].button.button);
    try std.testing.expect(rec.events[1].button.pressed);
    try std.testing.expectEqual(@as(u32, BTN_RIGHT), rec.events[2].button.button);
    try std.testing.expect(!rec.events[2].button.pressed);

    // Both fingers move up (-80 units = -2mm) -> natural scroll down (+value, inverted=true).
    dev.processEvent(.{ .sec = 1, .usec = 30_000, .type = EV_ABS, .code = ABS_MT_SLOT, .value = 0 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 30_000, .type = EV_ABS, .code = ABS_MT_POSITION_Y, .value = 320 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 30_000, .type = EV_ABS, .code = ABS_MT_SLOT, .value = 1 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 30_000, .type = EV_ABS, .code = ABS_MT_POSITION_Y, .value = 320 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 30_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 4), rec.count);
    try std.testing.expectEqual(axis_vertical, rec.events[3].scroll.axis);
    try std.testing.expect(rec.events[3].scroll.value > 0);
    try std.testing.expect(rec.events[3].scroll.inverted);
    try std.testing.expect(!rec.events[3].scroll.stop);

    // Finger 1 lifts -> scroll stop event.
    dev.processEvent(.{ .sec = 1, .usec = 40_000, .type = EV_ABS, .code = ABS_MT_TRACKING_ID, .value = -1 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 40_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 5), rec.count);
    try std.testing.expect(rec.events[4].scroll.stop);
}

test "touchpad pointer acceleration matches libinput linear curve" {
    const mm_to_units_ms = 1.0 / 25.4;
    // Profile checkpoints (with TP_MAGIC_SLOWDOWN = 0.2968):
    // 0 mm/s -> 0.3x, 7..40 mm/s -> 1.0x plateau, fast flick -> 3.0x cap.
    try std.testing.expectApproxEqAbs(@as(f64, 0.3 * 0.2968), PointerAccel.touchpadProfile(0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2968), PointerAccel.touchpadProfile(7.0 * mm_to_units_ms), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.2968), PointerAccel.touchpadProfile(40.0 * mm_to_units_ms), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0 * 0.2968), PointerAccel.touchpadProfile(300.0 * mm_to_units_ms), 0.001);

    var accel: PointerAccel = .{ .kind = .touchpad };
    // Very slow micro-movement (0.04mm every 20ms = 2 mm/s -> decelerated < 0.6x plateau).
    const slow_u = 0.04 * PointerAccel.dpi_per_mm;
    _ = accel.apply(slow_u, 0, 1_000_000);
    const slow = accel.apply(slow_u, 0, 1_020_000);
    const plateau_slow = slow_u * 0.2968;
    try std.testing.expect(slow[0] > 0.3 * plateau_slow and slow[0] < 0.7 * plateau_slow);

    // Steady plateau speed (0.2mm every 10ms = 20 mm/s -> 1.0x * TP_MAGIC_SLOWDOWN).
    accel.reset();
    const mid_u = 0.2 * PointerAccel.dpi_per_mm;
    _ = accel.apply(mid_u, 0, 2_000_000);
    const mid = accel.apply(mid_u, 0, 2_010_000);
    try std.testing.expectApproxEqAbs(mid_u * 0.2968, mid[0], 0.05);

    // Fast flick (3mm every 10ms = 300 mm/s -> 3.0x * TP_MAGIC_SLOWDOWN).
    accel.reset();
    const fast_u = 3.0 * PointerAccel.dpi_per_mm;
    _ = accel.apply(fast_u, 0, 3_000_000);
    const fast = accel.apply(fast_u, 0, 3_010_000);
    try std.testing.expectApproxEqAbs(fast_u * 3.0 * 0.2968, fast[0], 0.1);
}

fn testTouchpad() Device {
    return .{
        .fd = -1,
        .is_touchpad = true,
        .is_mt = true,
        .is_buttonpad = true,
        .abs_x = .{ .minimum = 0, .maximum = 4000, .resolution = 40 }, // 100mm wide, 5mm (200u) edge zones
        .abs_y = .{ .minimum = 0, .maximum = 3000, .resolution = 40 },
    };
}

fn sendMtTouch(dev: *Device, rec: *Recorder, sec: isize, usec: isize, slot: i32, id: i32, x: i32, y: i32) void {
    dev.processEvent(.{ .sec = sec, .usec = usec, .type = EV_ABS, .code = ABS_MT_SLOT, .value = slot }, Recorder.handle, rec);
    dev.processEvent(.{ .sec = sec, .usec = usec, .type = EV_ABS, .code = ABS_MT_TRACKING_ID, .value = id }, Recorder.handle, rec);
    if (id >= 0) {
        dev.processEvent(.{ .sec = sec, .usec = usec, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = x }, Recorder.handle, rec);
        dev.processEvent(.{ .sec = sec, .usec = usec, .type = EV_ABS, .code = ABS_MT_POSITION_Y, .value = y }, Recorder.handle, rec);
    }
}

test "palm rejection ignores MT_TOOL_PALM and excludes it from multi-finger count" {
    var dev = testTouchpad();
    var rec: Recorder = .{};

    // Slot 0: hardware palm in the center of the touchpad.
    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 2000, 1500);
    dev.processEvent(.{ .sec = 1, .usec = 0, .type = EV_ABS, .code = ABS_MT_TOOL_TYPE, .value = MT_TOOL_PALM }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 0, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);

    // Moving the palm produces no motion.
    dev.processEvent(.{ .sec = 1, .usec = 10_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 2080 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 10_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 0), rec.count);

    // Slot 1: real finger touches down while palm is still resting.
    sendMtTouch(&dev, &rec, 1, 20_000, 1, 2, 1000, 1000);
    dev.processEvent(.{ .sec = 1, .usec = 20_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);

    // Moving slot 1 emits single-finger pointer motion (not two-finger scroll).
    dev.processEvent(.{ .sec = 1, .usec = 30_000, .type = EV_ABS, .code = ABS_MT_SLOT, .value = 1 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 30_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 1080 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 30_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0] == .motion);
    try std.testing.expect(rec.events[0].motion.dx > 0);

    // Clickpad press with 1 finger + 1 palm emits BTN_LEFT (not BTN_RIGHT).
    dev.processEvent(.{ .sec = 1, .usec = 35_000, .type = EV_KEY, .code = BTN_LEFT, .value = 1 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 36_000, .type = EV_KEY, .code = BTN_LEFT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
    try std.testing.expectEqual(@as(u32, BTN_LEFT), rec.events[1].button.button);
}

test "palm rejection edge zones ignore resting palms and allow fast edge escape" {
    var dev = testTouchpad();
    var rec: Recorder = .{};

    // Touch starts in left edge zone (x=80 < 200) and stays >= 200ms -> remains palm even if it drifts out.
    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 80, 1500);
    dev.processEvent(.{ .sec = 1, .usec = 0, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 100_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 120 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 100_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 250_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 500 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 250_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 260_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 580 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 260_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    sendMtTouch(&dev, &rec, 1, 270_000, 0, -1, 0, 0);
    dev.processEvent(.{ .sec = 1, .usec = 270_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);

    // Touch starts in right edge zone (x=3920 > 3800) and moves out within 200ms -> un-palms and moves cursor.
    sendMtTouch(&dev, &rec, 2, 0, 0, 2, 3920, 1500);
    dev.processEvent(.{ .sec = 2, .usec = 0, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 2, .usec = 50_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 3500 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 2, .usec = 50_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    // Transition frame sets baseline without jump; next frame emits motion.
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    dev.processEvent(.{ .sec = 2, .usec = 60_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 3420 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 2, .usec = 60_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0].motion.dx < 0);
}

test "palm rejection filters high pressure and oversized touch contacts" {
    var dev = testTouchpad();
    dev.has_mt_pressure = true;
    dev.abs_pressure = .{ .minimum = 0, .maximum = 255 };
    dev.has_mt_touch_major = true;
    dev.abs_touch_major = .{ .minimum = 0, .maximum = 2000, .resolution = 40 };
    var rec: Recorder = .{};

    // High pressure (>= 130) marks touch as palm.
    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 1000, 1000);
    dev.processEvent(.{ .sec = 1, .usec = 0, .type = EV_ABS, .code = ABS_MT_PRESSURE, .value = 150 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 0, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 10_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 1100 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 1, .usec = 10_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    sendMtTouch(&dev, &rec, 1, 20_000, 0, -1, 0, 0);
    dev.processEvent(.{ .sec = 1, .usec = 20_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);

    // Oversized contact (>= 22mm = 880 units) marks touch as palm.
    sendMtTouch(&dev, &rec, 2, 0, 0, 2, 1000, 1000);
    dev.processEvent(.{ .sec = 2, .usec = 0, .type = EV_ABS, .code = ABS_MT_PRESSURE, .value = 40 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 2, .usec = 0, .type = EV_ABS, .code = ABS_MT_TOUCH_MAJOR, .value = 920 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 2, .usec = 0, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 2, .usec = 10_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 1100 }, Recorder.handle, &rec);
    dev.processEvent(.{ .sec = 2, .usec = 10_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
}

test "disable-while-typing suppresses touchpad during typing and ignores modifier combos" {
    var dwt: KeyboardDwt = .{};
    var tp = testTouchpad();
    var rec: Recorder = .{};

    // Ctrl+C must NOT trigger DWT (allows Ctrl+scroll, Alt+drag, etc.).
    try std.testing.expect(!dwt.processKey(KEY_LEFTCTRL, 1, 1_000_000));
    try std.testing.expect(!dwt.processKey(46, 1, 1_010_000)); // KEY_C
    try std.testing.expect(!dwt.processKey(46, 0, 1_020_000));
    try std.testing.expect(!dwt.processKey(KEY_LEFTCTRL, 0, 1_030_000));

    // Shift+A DOES trigger DWT (normal typing), with 200ms short timeout on single key.
    try std.testing.expect(!dwt.processKey(KEY_LEFTSHIFT, 1, 2_000_000));
    try std.testing.expect(dwt.processKey(30, 1, 2_010_000)); // KEY_A press
    tp.onKeyboardActivity(dwt.active_until_us, dwt.keysDown(), 2010, Recorder.handle, &rec);
    try std.testing.expect(dwt.processKey(30, 0, 2_050_000)); // KEY_A release -> until 2_250_000
    tp.onKeyboardActivity(dwt.active_until_us, dwt.keysDown(), 2050, Recorder.handle, &rec);
    try std.testing.expect(!dwt.processKey(KEY_LEFTSHIFT, 0, 2_060_000));
    try std.testing.expectEqual(@as(i64, 2_250_000), dwt.active_until_us);

    // Second key within timeout enters typing burst -> 500ms timeout.
    try std.testing.expect(dwt.processKey(48, 1, 2_100_000)); // KEY_B press
    tp.onKeyboardActivity(dwt.active_until_us, dwt.keysDown(), 2100, Recorder.handle, &rec);
    try std.testing.expect(dwt.processKey(48, 0, 2_150_000)); // KEY_B release -> until 2_650_000
    tp.onKeyboardActivity(dwt.active_until_us, dwt.keysDown(), 2150, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(i64, 2_650_000), dwt.active_until_us);

    // Touch starting during DWT (at 2.3s) stays ignored even after DWT expires (at 2.8s) until lifted.
    sendMtTouch(&tp, &rec, 2, 300_000, 0, 1, 1500, 1500);
    tp.processEvent(.{ .sec = 2, .usec = 300_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    tp.processEvent(.{ .sec = 2, .usec = 800_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 1700 }, Recorder.handle, &rec);
    tp.processEvent(.{ .sec = 2, .usec = 800_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    sendMtTouch(&tp, &rec, 2, 810_000, 0, -1, 0, 0);
    tp.processEvent(.{ .sec = 2, .usec = 810_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);

    // New touch after DWT expired (at 2.85s) works normally.
    sendMtTouch(&tp, &rec, 2, 850_000, 0, 2, 1500, 1500);
    tp.processEvent(.{ .sec = 2, .usec = 850_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    tp.processEvent(.{ .sec = 2, .usec = 860_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 1580 }, Recorder.handle, &rec);
    tp.processEvent(.{ .sec = 2, .usec = 860_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0].motion.dx > 0);
}

test "trackpoint activity disables touchpad for 300ms" {
    var tp = testTouchpad();
    var rec: Recorder = .{};

    tp.onTrackpointActivity(1_000_000, 1000, Recorder.handle, &rec);

    // Touch within 300ms is ignored.
    sendMtTouch(&tp, &rec, 1, 100_000, 0, 1, 1500, 1500);
    tp.processEvent(.{ .sec = 1, .usec = 100_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    tp.processEvent(.{ .sec = 1, .usec = 120_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 1600 }, Recorder.handle, &rec);
    tp.processEvent(.{ .sec = 1, .usec = 120_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    sendMtTouch(&tp, &rec, 1, 130_000, 0, -1, 0, 0);
    tp.processEvent(.{ .sec = 1, .usec = 130_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);

    // Touch after 300ms works normally.
    sendMtTouch(&tp, &rec, 1, 350_000, 0, 2, 1500, 1500);
    tp.processEvent(.{ .sec = 1, .usec = 350_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    tp.processEvent(.{ .sec = 1, .usec = 360_000, .type = EV_ABS, .code = ABS_MT_POSITION_X, .value = 1580 }, Recorder.handle, &rec);
    tp.processEvent(.{ .sec = 1, .usec = 360_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }, Recorder.handle, &rec);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0].motion.dx > 0);
}
