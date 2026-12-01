//! Native Linux input (evdev) and hotplug (NETLINK_KOBJECT_UEVENT) backend for
//! the compositor, replacing libinput and libudev. Reads keyboards, relative
//! mice, absolute pointers (e.g. VM tablets) and multitouch touchpads directly
//! from /dev/input/event* through kernel ioctls and structs.
const std = @import("std");
const linux = std.os.linux;
const Loop = @import("wayland-server-wire").Loop;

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
pub const ABS_MT_POSITION_X: u16 = 0x35;
pub const ABS_MT_POSITION_Y: u16 = 0x36;
pub const ABS_MT_TOOL_TYPE: u16 = 0x37;
pub const ABS_MT_TRACKING_ID: u16 = 0x39;
pub const ABS_MT_PRESSURE: u16 = 0x3a;

pub const MT_TOOL_FINGER: i32 = 0;
pub const MT_TOOL_PALM: i32 = 2;

pub const KEY_ESC: u16 = 1;
pub const KEY_TAB: u16 = 15;
pub const KEY_LEFTCTRL: u16 = 29;
pub const KEY_LEFTSHIFT: u16 = 42;
pub const KEY_RIGHTSHIFT: u16 = 54;
pub const KEY_KPASTERISK: u16 = 55;
pub const KEY_LEFTALT: u16 = 56;
pub const KEY_CAPSLOCK: u16 = 58;
pub const KEY_F1: u16 = 59;
pub const KEY_RIGHTCTRL: u16 = 97;
pub const KEY_RIGHTALT: u16 = 100;
pub const KEY_LEFTMETA: u16 = 125;
pub const KEY_RIGHTMETA: u16 = 126;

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
pub const INPUT_PROP_MAX: usize = 0x1f;

pub const INPUT_PROP_DIRECT: u16 = 0x01;
pub const INPUT_PROP_BUTTONPAD: u16 = 0x02;
pub const INPUT_PROP_TOPBUTTONPAD: u16 = 0x04;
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
    /// End of one evdev report (SYN_REPORT): the events since the last one
    /// belong together, like a libinput event, and make one wl_pointer.frame.
    frame: struct { time: u32 },
};

pub const EventHandler = *const fn (user_data: ?*anyopaque, event: Event) void;

pub const Interface = struct {
    open_restricted: *const fn (path: [*:0]const u8, user_data: ?*anyopaque) ?linux.fd_t,
    close_restricted: *const fn (fd: linux.fd_t, user_data: ?*anyopaque) void,
    /// Each decoded event, then `frame` once a batch read from a device is done.
    event: EventHandler,
    frame: *const fn (user_data: ?*anyopaque) void,
};

// ------------------------------------------------------------------ Device state

const max_slots = 10;

/// Two-finger scrolling's axis lock, as libinput's
/// tp_gesture_apply_scroll_constraints: a scroll sticks to the axis it moves
/// along most of the time and frees both only for deliberate diagonal motion.
/// Without it a vertical swipe's sideways wobble reaches clients as horizontal
/// scrolling, and GTK gives a frame with both to whichever scroll controller
/// claims it first (Ghostty's horizontal one takes touchpad scrolls for tabs).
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
    // Slopes |dy/dx| of 75, 60, 30 and 15 degrees.
    const degree_75 = 3.73;
    const degree_60 = 1.73;
    const degree_30 = 0.57;
    const degree_15 = 0.27;
    /// mm per event_timeout before the direction counts.
    const min_vector = 0.15;

    /// The motion in mm with any locked-out axis zeroed.
    fn apply(self: *ScrollLock, dx_mm: f64, dy_mm: f64, now_us: i64) [2]f64 {
        if (self.active_h and self.active_v) return .{ dx_mm, dy_mm };

        var tdelta: i64 = if (self.time_prev != 0) now_us - self.time_prev else 0;
        if (tdelta > event_timeout or tdelta < 0) tdelta = 0;
        self.time_prev = now_us;

        // Older motion fades: a two-part linear stand-in for 0.97^tdelta.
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

        // Time spent moving mostly along each axis; moving clearly along one
        // takes time off the other, so a scroll can switch axes.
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
        // A long enough diagonal frees both axes for the rest of the scroll.
        if (length > 5.0 and slope < degree_60 and slope >= degree_30) {
            self.active_h = true;
            self.active_v = true;
        }

        var out: [2]f64 = .{ dx_mm, dy_mm };
        if (self.active_v and !self.active_h) out[0] = 0;
        if (self.active_h and !self.active_v) out[1] = 0;
        // No axis settled yet: go by the slope meanwhile.
        if (!self.active_h and !self.active_v) {
            if (slope >= degree_60) out[0] = 0;
            if (slope < degree_30) out[1] = 0;
        }
        return out;
    }
};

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

    // libinput 1.31 touchpad profile constants (filter-touchpad.c, speed = 0.0, 1000 DPI).
    pub const dpi_per_mm: f64 = 1000.0 / 25.4;
    const tp_magic_slowdown: f64 = 0.2968;
    const tp_baseline: f64 = 0.9;
    const tp_threshold_mm_s: f64 = 130.0; // mm/s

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
    /// Touchpad only: time of the previous delta or filter restart, null before either.
    last_us: ?i64 = null,

    pub fn reset(self: *PointerAccel) void {
        self.* = .{ .kind = self.kind };
    }

    /// libinput's touchpad_accelerator_restart: forget earlier motion so the next delta is
    /// timed from `now_us`, but keep the last velocity for Simpson smoothing.
    pub fn restart(self: *PointerAccel, now_us: i64) void {
        self.last_us = now_us;
    }

    /// Maps mouse input velocity (units/ms at 1000 DPI) to a unitless acceleration factor.
    pub fn profile(speed_ms: f64) f64 {
        const s1 = @min(1.0, 0.3 + speed_ms * 10.0);
        const s2 = 1.0 + (speed_ms - threshold) * incline;
        return @min(max_accel, if (s2 > 1.0) s2 else s1);
    }

    /// Maps touchpad input velocity (units/ms at 1000 DPI) to a unitless acceleration factor,
    /// following libinput's touchpad_accel_profile_linear including TP_MAGIC_SLOWDOWN.
    /// GNOME's default speed (0.0) gives libinput's speed_factor of exactly 1.0.
    pub fn touchpadProfile(speed_ms: f64) f64 {
        const speed_mm_s = speed_ms * 25.4;
        const factor = if (speed_mm_s < 7.0)
            @min(tp_baseline, 0.3 + speed_mm_s * 0.1)
        else if (speed_mm_s < tp_threshold_mm_s)
            tp_baseline
        else blk: {
            // Curve up to four times the threshold, then a plateau (max 4.8x).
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
        if (self.kind == .touchpad) return self.applyInstant(dx, dy, now_us);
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

    /// libinput's touchpad filter without the velocity-averaging quirk keeps two trackers,
    /// so its velocity is just the newest delta over the time since the previous delta or
    /// restart (trackers_velocity). Past MOTION_TIMEOUT, or before any motion, the delta
    /// is timed over the timeout itself (trackers_velocity_after_timeout).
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

pub const PalmState = enum {
    none,
    edge,
    typing,
    trackpoint,
    tool_palm,
    pressure,
};

/// Libinput-style disable-while-typing (DWT) tracker across keyboard events.
/// Mirrors libinput's tp_keyboard_event/tp_keyboard_timeout: the timer is armed
/// on key press only (200ms for the first key, 500ms while already active) and
/// keeps re-arming in 500ms steps while any typing key is held.
pub const KeyboardDwt = struct {
    pub const timeout_short_us: i64 = 200_000;
    pub const timeout_long_us: i64 = 500_000;

    mod_mask: u8 = 0,
    /// Held typing keys, by key code: shouldIgnoreKey leaves only codes below KEY_F1.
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
            // Libinput's tp_key_is_modifier also counts Tab, for Alt+Tab and the like.
            KEY_TAB => 1 << 6,
            else => null,
        };
    }

    /// Libinput's tp_key_ignore_for_dwt: only the "typewriter" block counts as typing.
    /// F-keys, arrows, navigation, numpad and multimedia keys (>= KEY_F1) never trigger DWT.
    fn shouldIgnoreKey(code: u16) bool {
        return switch (code) {
            0, KEY_ESC, KEY_KPASTERISK, KEY_LEFTSHIFT, KEY_RIGHTSHIFT, KEY_CAPSLOCK => true,
            else => code >= KEY_F1,
        };
    }

    /// Forgets held keys and modifiers whose releases may have been lost (SYN_DROPPED),
    /// so a missing release can't keep the touchpad disabled or DWT off. The timeout
    /// already running is kept.
    pub fn releaseKeys(self: *KeyboardDwt) void {
        self.mod_mask = 0;
        self.typing_keys = 0;
    }

    pub fn keysDown(self: *const KeyboardDwt) bool {
        return self.typing_keys != 0;
    }

    pub fn isActive(self: *const KeyboardDwt, now_us: i64) bool {
        return self.keysDown() or now_us < self.active_until_us;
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

        const bit_mask = @as(u64, 1) << @intCast(code);

        if (pressed) {
            // Non-Shift modifier combos (Ctrl+C, Alt+drag, Super+drag) do not trigger DWT.
            if (self.mod_mask != 0) return false;
            const timeout = if (self.isActive(now_us)) timeout_long_us else timeout_short_us;
            self.typing_keys |= bit_mask;
            self.active_until_us = now_us + timeout;
            self.last_press_us = now_us;
            return true;
        } else {
            if ((self.typing_keys & bit_mask) == 0) return false;
            if (now_us >= self.active_until_us) {
                // Libinput's timer kept re-arming every 500ms while the key was held,
                // bumping last_press each time; reproduce where that sequence stands now.
                const steps = @divFloor(now_us - self.active_until_us, timeout_long_us);
                self.last_press_us = self.active_until_us + steps * timeout_long_us;
                self.active_until_us = self.last_press_us + timeout_long_us;
            }
            self.typing_keys &= ~bit_mask;
            return true;
        }
    }
};

/// Libinput-style pointing-stick activity tracker (tp_trackpoint_event/tp_trackpoint_timeout).
/// Buttons are ignored (they're used together with the touchpad) and at least three motion
/// frames within the activity timeout are needed before the touchpad is disabled.
pub const TrackpointActivity = struct {
    pub const timeout_us: i64 = 300_000;
    pub const min_events: u32 = 3;

    frame_motion: bool = false,
    event_count: u32 = 0,
    last_event_us: i64 = 0,

    /// Returns true when this event completes a motion frame that should disable the touchpad.
    pub fn processEvent(self: *TrackpointActivity, ev: InputEvent) bool {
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

/// Keyboard and pointing-stick activity, kept once by the Context and read by its touchpads.
pub const Activity = struct {
    dwt: KeyboardDwt = .{},
    // Pointing-stick activity: touchpads are disabled until trackpoint_until_us.
    trackpoint_until_us: i64 = 0,
    trackpoint_last_us: i64 = 0,

    const idle: Activity = .{};

    fn trackpointMoved(self: *Activity, now_us: i64) void {
        self.trackpoint_until_us = now_us + TrackpointActivity.timeout_us;
        self.trackpoint_last_us = now_us;
    }
};

/// Per-touch palm bookkeeping (libinput tp_touch.palm).
const PalmTrack = struct {
    state: PalmState = .none,
    /// Set on touch begin; cleared once the first frame with a position is classified.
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
    pub const palm_edge_timeout_us: i64 = 200_000;

    fd: linux.fd_t,
    path_buf: [64]u8 = @splat(0),
    path_len: usize = 0,
    /// The loop source reading the device, and the context it belongs to.
    source: ?*Loop.Source = null,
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
    /// Touchpads: the palm exclusion zones, fixed once the axes are known.
    palm_edges: PalmEdges = .{},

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
    st_palm: PalmTrack = .{},
    st_fingers: u8 = 0,
    st_x: i32 = 0,
    st_y: i32 = 0,
    st_prev_x: i32 = 0,
    st_prev_y: i32 = 0,
    st_have_prev: bool = false,
    prev_active_fingers: u8 = 0,
    scrolling_v: bool = false,
    scrolling_h: bool = false,
    scroll_lock: ScrollLock = .{},
    touch_accel: PointerAccel = .{ .kind = .touchpad },
    // The context's keyboard and pointing-stick activity (none when standalone).
    activity: *const Activity = &Activity.idle,
    // Activity tracker used when this device is itself a pointing stick.
    stick_activity: TrackpointActivity = .{},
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
                dev.has_mt_pressure = bitSet(&abs_bits, ABS_MT_PRESSURE);
                dev.syncSlots();
            } else {
                _ = linux.ioctl(fd, eviocgabs(ABS_X), @intFromPtr(&dev.abs_x));
                _ = linux.ioctl(fd, eviocgabs(ABS_Y), @intFromPtr(&dev.abs_y));
            }
            dev.palm_edges = dev.palmEdges();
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

    /// Reads the kernel's current slot state (EVIOCGMTSLOTS), as libevdev does after
    /// SYN_DROPPED: the dropped events may have changed any slot, and later events only
    /// carry values that differ from it.
    fn syncSlots(self: *Device) void {
        if (!self.is_mt or self.fd < 0) return;
        // The kernel fills only the device's own slots; past them the request keeps its
        // zeros, which would read as tracking ID 0 (a touch that never lifts).
        var slot_info: AbsInfo = .{};
        if (linux.errno(linux.ioctl(self.fd, eviocgabs(ABS_MT_SLOT), @intFromPtr(&slot_info))) != .SUCCESS) return;
        const num_slots: usize = @intCast(std.math.clamp(slot_info.maximum + 1, 0, max_slots));
        const codes = [_]u16{ ABS_MT_TRACKING_ID, ABS_MT_POSITION_X, ABS_MT_POSITION_Y, ABS_MT_TOOL_TYPE, ABS_MT_PRESSURE };
        for (codes) |code| {
            var request: extern struct { code: u32, values: [max_slots]i32 } = .{ .code = code, .values = @splat(0) };
            const rc = linux.ioctl(self.fd, linux.IOCTL.IOR('E', 0x0a, @TypeOf(request)), @intFromPtr(&request)); // EVIOCGMTSLOTS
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

    fn resetTouch(self: *Device, time: u32, handler: EventHandler, user_data: ?*anyopaque) void {
        for (&self.slots) |*slot| slot.* = .{ .x = slot.x, .y = slot.y, .tool_type = slot.tool_type, .pressure = slot.pressure };
        self.syncSlots();
        self.st_touch = false;
        self.st_palm = .{};
        self.st_fingers = 0;
        self.st_have_prev = false;
        self.prev_active_fingers = 0;
        self.touch_accel.reset();
        self.endScroll(time, handler, user_data);
    }

    fn endScroll(self: *Device, time: u32, handler: EventHandler, user_data: ?*anyopaque) void {
        self.scroll_lock = .{};
        if (self.scrolling_v) {
            self.scrolling_v = false;
            handler(user_data, .{ .scroll = .{ .time = time, .axis = axis_vertical, .value = 0, .value120 = null, .source = .finger, .inverted = true, .stop = true } });
        }
        if (self.scrolling_h) {
            self.scrolling_h = false;
            handler(user_data, .{ .scroll = .{ .time = time, .axis = axis_horizontal, .value = 0, .value120 = null, .source = .finger, .inverted = true, .stop = true } });
        }
    }

    const PalmEdges = struct {
        left: i32 = std.math.minInt(i32),
        right: i32 = std.math.maxInt(i32),
        upper: i32 = std.math.minInt(i32),
    };

    /// Libinput's tp_init_palmdetect_edge.
    fn palmEdges(self: *const Device) PalmEdges {
        const span_x = self.abs_x.maximum - self.abs_x.minimum;
        const span_y = self.abs_y.maximum - self.abs_y.minimum;
        if (span_x <= 0 or span_y <= 0) return .{};
        const res_x = resolution(self.abs_x);
        const res_y = resolution(self.abs_y);
        const width_mm = @as(f64, @floatFromInt(span_x)) / res_x;
        const height_mm = @as(f64, @floatFromInt(span_y)) / res_y;
        // Edge palm detection only for touchpads >= 70mm wide.
        if (width_mm < 70.0) return .{};
        // Palm edges are 8% of the width on each side, capped at 8mm.
        const edge_x: i32 = @intFromFloat(@round(@min(width_mm * 0.08, 8.0) * res_x));
        var edges: PalmEdges = .{
            .left = self.abs_x.minimum + edge_x,
            .right = self.abs_x.maximum - edge_x,
        };
        // Top edge is 5% of the height, unless the top of the pad is a button area.
        if (!self.has_topbuttons and height_mm > 55.0) {
            edges.upper = self.abs_y.minimum + @as(i32, @intFromFloat(@round(height_mm * 0.05 * res_y)));
        }
        return edges;
    }

    fn inPalmSideEdge(edges: PalmEdges, x: i32) bool {
        return x < edges.left or x > edges.right;
    }

    fn inPalmTopEdge(edges: PalmEdges, y: i32) bool {
        return y < edges.upper;
    }

    fn inPalmEdge(edges: PalmEdges, x: i32, y: i32) bool {
        return inPalmSideEdge(edges, x) or inPalmTopEdge(edges, y);
    }

    /// Libinput's compass directions (enum directions in libinput-util.h).
    const dir_n: u8 = 1 << 0;
    const dir_ne: u8 = 1 << 1;
    const dir_e: u8 = 1 << 2;
    const dir_se: u8 = 1 << 3;
    const dir_s: u8 = 1 << 4;
    const dir_sw: u8 = 1 << 5;
    const dir_w: u8 = 1 << 6;
    const dir_nw: u8 = 1 << 7;

    /// Libinput's xy_get_direction for a delta in mm (y grows downwards).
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
        // r in [0, 8) with 0 = North, then mark one or two close enough octants.
        var r = std.math.atan2(y, x);
        r = @mod(r + 2.5 * std.math.pi, 2.0 * std.math.pi);
        r *= 4.0 / std.math.pi;
        const d1: u3 = @intCast(@as(u32, @intFromFloat(r + 0.9)) % 8);
        const d2: u3 = @intCast(@as(u32, @intFromFloat(r + 0.1)) % 8);
        return (@as(u8, 1) << d1) | (@as(u8, 1) << d2);
    }

    /// Libinput's tp_palm_detect_move_out_of_edge: an edge palm is released if it leaves
    /// the zone within 200ms, moving within 45 degrees of horizontal (side edges) or
    /// downwards (top edge).
    fn palmMovedOutOfEdge(self: *const Device, edges: PalmEdges, t: *const PalmTrack, x: i32, y: i32, now_us: i64) bool {
        if (now_us >= t.time_us + palm_edge_timeout_us or inPalmEdge(edges, x, y)) return false;
        const directions: u8 = if (inPalmSideEdge(edges, t.first_x))
            dir_ne | dir_e | dir_se | dir_sw | dir_w | dir_nw
        else if (inPalmTopEdge(edges, t.first_y))
            dir_s | dir_se | dir_sw
        else
            0;
        if (directions == 0) return false;
        const dx_mm = @as(f64, @floatFromInt(x - t.first_x)) / resolution(self.abs_x);
        const dy_mm = @as(f64, @floatFromInt(y - t.first_y)) / resolution(self.abs_y);
        const dirs = xyDirection(dx_mm, dy_mm);
        return (dirs & directions) != 0 and (dirs & ~directions) == 0;
    }

    /// Libinput's default palm pressure threshold (raw units, no quirks applied).
    const palm_pressure_threshold: i32 = 130;

    fn isPalmPressure(self: *const Device, pressure: i32) bool {
        return self.has_mt_pressure and pressure > palm_pressure_threshold;
    }

    fn isDwtActive(self: *const Device, now_us: i64) bool {
        return self.activity.dwt.isActive(now_us);
    }

    fn isTrackpointActive(self: *const Device, now_us: i64) bool {
        return now_us < self.activity.trackpoint_until_us;
    }

    /// Libinput's tp_stop_actions, on typing or pointing-stick activity: cancel scrolling
    /// and acceleration unless a clickpad button is held. Existing touches are not turned
    /// into palms; their motion is only suppressed while the activity lasts, as in libinput.
    fn stopActions(self: *Device, time: u32, handler: EventHandler, user_data: ?*anyopaque) void {
        if (self.clickpad_button != null) return;
        self.touch_accel.reset();
        self.endScroll(time, handler, user_data);
    }

    /// Whether pointer motion/scrolling is currently suppressed (libinput's tp_post_events
    /// bails out while the keyboard or trackpoint is active).
    fn motionSuppressed(self: *const Device, now_us: i64) bool {
        if (self.clickpad_button != null) return false;
        return self.isDwtActive(now_us) or self.isTrackpointActive(now_us);
    }

    /// Per-touch palm classification following libinput's tp_palm_detect ordering.
    /// `other_finger` is whether another active, non-palm touch is down (tp_palm_detect_multifinger).
    /// Returns true if the touch was released from palm state this frame.
    fn classifyPalm(self: *const Device, t: *PalmTrack, x: i32, y: i32, tool_type: i32, pressure: i32, other_finger: bool, now_us: i64) bool {
        const was_palm = t.state != .none;
        const begin = t.is_new;
        if (begin) {
            t.is_new = false;
            t.time_us = now_us;
            t.first_x = x;
            t.first_y = y;
        }

        // Pressure: once a palm, always a palm.
        if ((t.state == .none or t.state == .pressure) and self.isPalmPressure(pressure)) t.state = .pressure;
        if (t.state == .pressure) return false;

        // Disable-while-typing: touches starting while typing are palms; released once
        // typing stops if no key was pressed after the touch began.
        if (begin and self.isDwtActive(now_us)) {
            t.state = .typing;
            return false;
        }
        if (t.state == .typing) {
            if (self.isDwtActive(now_us) or t.time_us <= self.activity.dwt.last_press_us) return false;
            t.state = .none;
        }

        // Trackpoint: same model as DWT.
        if (begin and self.isTrackpointActive(now_us)) {
            t.state = .trackpoint;
            return false;
        }
        if (t.state == .trackpoint) {
            if (self.isTrackpointActive(now_us) or t.time_us <= self.activity.trackpoint_last_us) return false;
            t.state = .none;
        }

        // Hardware palm tool type follows the kernel in both directions.
        if (t.state == .none and tool_type == MT_TOOL_PALM) {
            t.state = .tool_palm;
        } else if (t.state == .tool_palm and tool_type != MT_TOOL_PALM) {
            t.state = .none;
        }
        if (t.state == .tool_palm) return false;

        // Edge (tp_palm_detect_edge): palms must start in the exclusion zone; released when
        // another finger is in use or the touch swipes out of the zone quickly.
        const edges = self.palm_edges;
        if (t.state == .edge) {
            if (other_finger or self.palmMovedOutOfEdge(edges, t, x, y, now_us)) t.state = .none;
        } else if (begin and !other_finger and inPalmEdge(edges, x, y)) {
            t.state = .edge;
        }

        return was_palm and t.state == .none;
    }

    fn updatePalmState(self: *Device, now_us: i64) void {
        if (self.is_mt) {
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
        } else if (self.st_touch) {
            if (self.classifyPalm(&self.st_palm, self.st_x, self.st_y, MT_TOOL_FINGER, 0, false, now_us)) {
                self.st_have_prev = false;
            }
        }
    }

    fn activeFingerCount(self: *const Device) u8 {
        if (self.is_mt) {
            var count: u8 = 0;
            for (self.slots) |slot| if (slot.tracking_id >= 0 and slot.palm.state == .none) {
                count += 1;
            };
            return count;
        }
        if (!self.st_touch or self.st_palm.state != .none) return 0;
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
                            self.st_palm = .{ .is_new = true };
                        } else if (!pressed) {
                            self.st_palm = .{};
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
                                // MT protocol B: the kernel keeps a slot's axis values across
                                // touches and drops any that repeat, so x, y, tool type and
                                // pressure carry over from the slot's previous touch.
                                var slot = &self.slots[self.current_slot];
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
                            },
                            ABS_MT_PRESSURE => {
                                self.slots[self.current_slot].pressure = ev.value;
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
                handler(user_data, .{ .frame = .{ .time = time } });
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

        const suppressed = self.motionSuppressed(now_us);

        if (active != 1 or transition or suppressed) self.touch_accel.restart(now_us);
        if (active != 2 or suppressed) self.endScroll(time, handler, user_data);

        if (self.is_mt) {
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
            self.emitTouchDelta(active, avg_dx, avg_dy, time, now_us, handler, user_data);
        } else {
            if (!self.st_touch or self.st_palm.state != .none) {
                self.st_have_prev = false;
                return;
            }
            defer {
                self.st_prev_x = self.st_x;
                self.st_prev_y = self.st_y;
                self.st_have_prev = true;
            }
            if (!self.st_have_prev or transition or suppressed) return;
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
            // libinput's touchpad_scroll_filter scales finger scrolling like unaccelerated
            // motion on the 0.9x plateau, and mutter passes it to wl_pointer.axis as is.
            const scroll_scale = PointerAccel.dpi_per_mm * PointerAccel.tp_baseline * PointerAccel.tp_magic_slowdown;
            const locked = self.scroll_lock.apply(dx_mm, dy_mm, now_us);
            const sv = -locked[1] * scroll_scale;
            const sh = -locked[0] * scroll_scale;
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
    /// Reads devices and hotplug events, and calls the interface back.
    loop: *Loop,
    uevent: ?UeventMonitor = null,
    uevent_source: ?*Loop.Source = null,
    devices: std.ArrayList(*Device) = .empty,
    leds: u32 = 0,
    suspended: bool = false,
    activity: Activity = .{},

    pub fn create(a: std.mem.Allocator, io: std.Io, loop: *Loop, interface: Interface, user_data: ?*anyopaque) !*Context {
        const self = try a.create(Context);
        errdefer a.destroy(self);
        self.* = .{
            .allocator = a,
            .io = io,
            .interface = interface,
            .user_data = user_data,
            .loop = loop,
        };
        if (UeventMonitor.open()) |mon| {
            self.uevent = mon;
            self.uevent_source = loop.add(mon.fd, self, ueventReady) catch null;
        } else |_| {}
        self.scan();
        return self;
    }

    fn ueventReady(data: ?*anyopaque, _: u32) void {
        const self: *Context = @ptrCast(@alignCast(data));
        self.drainUevents();
    }

    /// A batch read from a device: its events, or its removal once reading fails.
    fn deviceReady(data: ?*anyopaque, events: u32) void {
        const dev: *Device = @ptrCast(@alignCast(data));
        const self = dev.context.?;
        if (events & Loop.IN == 0) {
            if (std.mem.indexOfScalar(*Device, self.devices.items, dev)) |index| self.removeDeviceAt(index);
            return;
        }
        const bytes = dev.source.?.bytes();
        const handler = self.interface.event;
        var offset: usize = 0;
        while (offset + @sizeOf(InputEvent) <= bytes.len) : (offset += @sizeOf(InputEvent)) {
            const ev = std.mem.bytesToValue(InputEvent, bytes[offset..][0..@sizeOf(InputEvent)]);
            dev.processEvent(ev, handler, self.user_data);
            self.notifyPalmArbitration(dev, ev, handler, self.user_data);
        }
        self.interface.frame(self.user_data);
    }

    pub fn destroy(self: *Context) void {
        self.closeAllDevices();
        self.devices.deinit(self.allocator);
        if (self.uevent_source) |source| self.loop.remove(source);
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
        for (self.devices.items) |dev| {
            if (dev.source) |source| self.loop.remove(source);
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
        dev.context = self;
        dev.activity = &self.activity;
        dev.source = self.loop.addReader(fd, 64 * @sizeOf(InputEvent), dev, deviceReady) catch {
            _ = self.devices.pop();
            self.allocator.destroy(dev);
            self.interface.close_restricted(fd, self.user_data);
            return;
        };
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
        if (dev.is_keyboard) self.activity.dwt = .{};
        if (dev.source) |source| self.loop.remove(source);
        self.interface.close_restricted(dev.fd, self.user_data);
        self.allocator.destroy(dev);
    }

    fn notifyPalmArbitration(self: *Context, dev: *Device, ev: InputEvent, handler: EventHandler, user_data: ?*anyopaque) void {
        if (dev.is_keyboard and ev.type == EV_SYN and ev.code == SYN_DROPPED) self.activity.dwt.releaseKeys();
        if (dev.is_keyboard and ev.type == EV_KEY and self.activity.dwt.processKey(ev.code, ev.value, ev.timeUs()))
            self.stopTouchpads(ev.timeMs(), handler, user_data);
        if (dev.is_pointing_stick and dev.stick_activity.processEvent(ev)) {
            self.activity.trackpointMoved(ev.timeUs());
            self.stopTouchpads(ev.timeMs(), handler, user_data);
        }
    }

    fn stopTouchpads(self: *Context, time: u32, handler: EventHandler, user_data: ?*anyopaque) void {
        for (self.devices.items) |other| if (other.is_touchpad) other.stopActions(time, handler, user_data);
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
};

// ------------------------------------------------------------------ Tests

const Recorder = struct {
    events: [32]Event = undefined,
    count: usize = 0,
    frames: usize = 0,

    fn handle(ptr: ?*anyopaque, ev: Event) void {
        const self: *Recorder = @ptrCast(@alignCast(ptr));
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

    // Finger 0 touches down at (400, 400) -> no motion yet.
    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 400, 400);
    sendSyn(&dev, &rec, 1, 0);
    try std.testing.expectEqual(@as(usize, 0), rec.count);

    // Finger 0 moves +40 units (+1mm) in X -> emits positive dx motion.
    moveSlotX(&dev, &rec, 1, 10_000, 0, 440);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0].motion.dx > 0);

    // Second finger lands (transition frame -> no jump).
    sendMtTouch(&dev, &rec, 1, 20_000, 1, 2, 600, 400);
    sendSyn(&dev, &rec, 1, 20_000);
    try std.testing.expectEqual(@as(usize, 1), rec.count);

    // Two-finger clickpad press -> BTN_RIGHT.
    send(&dev, &rec, 1, 25_000, EV_KEY, BTN_LEFT, 1);
    send(&dev, &rec, 1, 26_000, EV_KEY, BTN_LEFT, 0);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
    try std.testing.expectEqual(@as(u32, BTN_RIGHT), rec.events[1].button.button);
    try std.testing.expect(rec.events[1].button.pressed);
    try std.testing.expectEqual(@as(u32, BTN_RIGHT), rec.events[2].button.button);
    try std.testing.expect(!rec.events[2].button.pressed);

    // Both fingers move up (-80 units = -2mm) -> natural scroll down (+value, inverted=true).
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

    // Finger 1 lifts -> scroll stop event.
    sendMtTouch(&dev, &rec, 1, 40_000, 1, -1, 0, 0);
    sendSyn(&dev, &rec, 1, 40_000);
    try std.testing.expectEqual(@as(usize, 5), rec.count);
    try std.testing.expect(rec.events[4].scroll.stop);

    // Every report ends a frame, so the compositor never folds two reports' scrolling
    // into one wl_pointer.frame (GTK keeps only the last axis value of a frame).
    try std.testing.expectEqual(@as(usize, 5), rec.frames);
}

test "touchpad pointer acceleration matches libinput linear curve" {
    const mm_to_units_ms = 1.0 / 25.4;
    const slowdown = 0.2968; // TP_MAGIC_SLOWDOWN
    // Profile checkpoints: 0 mm/s -> 0.3x, 7..130 mm/s -> 0.9x baseline,
    // curve above 130 mm/s, 4.8x plateau from 520 mm/s.
    try std.testing.expectApproxEqAbs(@as(f64, 0.3 * slowdown), PointerAccel.touchpadProfile(0.0), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9 * slowdown), PointerAccel.touchpadProfile(7.0 * mm_to_units_ms), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 0.9 * slowdown), PointerAccel.touchpadProfile(129.0 * mm_to_units_ms), 0.001);
    const at_300 = 0.0025 * (300.0 / 130.0) * (300.0 - 130.0) + 0.9;
    try std.testing.expectApproxEqAbs(at_300 * slowdown, PointerAccel.touchpadProfile(300.0 * mm_to_units_ms), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 4.8 * slowdown), PointerAccel.touchpadProfile(520.0 * mm_to_units_ms), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 4.8 * slowdown), PointerAccel.touchpadProfile(2000.0 * mm_to_units_ms), 0.001);

    var accel: PointerAccel = .{ .kind = .touchpad };
    // Very slow micro-movement (0.04mm every 20ms = 2 mm/s, below the 0.9x baseline). The
    // first event has no history and is timed over the 1s motion timeout (0.04 mm/s ->
    // 0.304x), so Simpson smoothing towards 2 mm/s (0.5x) via 1.02 mm/s (0.402x) gives 0.402x.
    const slow_u = 0.04 * PointerAccel.dpi_per_mm;
    _ = accel.apply(slow_u, 0, 1_000_000);
    const slow = accel.apply(slow_u, 0, 1_020_000);
    try std.testing.expectApproxEqAbs(slow_u * 0.402 * slowdown, slow[0], 0.002);

    // Steady baseline speed (0.2mm every 10ms = 20 mm/s -> 0.9x), timed from a restart.
    accel.reset();
    accel.restart(2_000_000);
    const mid_u = 0.2 * PointerAccel.dpi_per_mm;
    _ = accel.apply(mid_u, 0, 2_010_000);
    const mid = accel.apply(mid_u, 0, 2_020_000);
    try std.testing.expectApproxEqAbs(mid_u * 0.9 * slowdown, mid[0], 0.01);

    // Fast flick (6mm every 10ms = 600 mm/s -> 4.8x plateau).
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
    // Steady 20 mm/s for a while, then one 6mm delta in 10ms (600 mm/s): the flick is
    // accelerated at once rather than averaged with the slower history.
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

    // A restart keeps the last velocity but times the next delta from the restart.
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
        .abs_x = .{ .minimum = 0, .maximum = 4000, .resolution = 40 }, // 100mm wide, 5mm (200u) edge zones
        .abs_y = .{ .minimum = 0, .maximum = 3000, .resolution = 40 },
    };
    dev.palm_edges = dev.palmEdges();
    return dev;
}

fn send(dev: *Device, rec: *Recorder, sec: isize, usec: isize, @"type": u16, code: u16, value: i32) void {
    dev.processEvent(.{ .sec = sec, .usec = usec, .type = @"type", .code = code, .value = value }, Recorder.handle, rec);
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

fn moveSlotXY(dev: *Device, rec: *Recorder, sec: isize, usec: isize, slot: i32, x: i32, y: i32) void {
    send(dev, rec, sec, usec, EV_ABS, ABS_MT_SLOT, slot);
    send(dev, rec, sec, usec, EV_ABS, ABS_MT_POSITION_X, x);
    send(dev, rec, sec, usec, EV_ABS, ABS_MT_POSITION_Y, y);
    sendSyn(dev, rec, sec, usec);
}

fn moveSlotX(dev: *Device, rec: *Recorder, sec: isize, usec: isize, slot: i32, x: i32) void {
    send(dev, rec, sec, usec, EV_ABS, ABS_MT_SLOT, slot);
    send(dev, rec, sec, usec, EV_ABS, ABS_MT_POSITION_X, x);
    sendSyn(dev, rec, sec, usec);
}

test "palm rejection ignores MT_TOOL_PALM and excludes it from multi-finger count" {
    var dev = testTouchpad();
    var rec: Recorder = .{};

    // Slot 0: hardware palm in the center of the touchpad.
    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 2000, 1500);
    send(&dev, &rec, 1, 0, EV_ABS, ABS_MT_TOOL_TYPE, MT_TOOL_PALM);
    sendSyn(&dev, &rec, 1, 0);

    // Moving the palm produces no motion.
    moveSlotX(&dev, &rec, 1, 10_000, 0, 2080);
    try std.testing.expectEqual(@as(usize, 0), rec.count);

    // Slot 1: real finger touches down while palm is still resting.
    sendMtTouch(&dev, &rec, 1, 20_000, 1, 2, 1000, 1000);
    sendSyn(&dev, &rec, 1, 20_000);

    // Moving slot 1 emits single-finger pointer motion (not two-finger scroll).
    moveSlotX(&dev, &rec, 1, 30_000, 1, 1080);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0] == .motion);
    try std.testing.expect(rec.events[0].motion.dx > 0);

    // Clickpad press with 1 finger + 1 palm emits BTN_LEFT (not BTN_RIGHT).
    send(&dev, &rec, 1, 35_000, EV_KEY, BTN_LEFT, 1);
    send(&dev, &rec, 1, 36_000, EV_KEY, BTN_LEFT, 0);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
    try std.testing.expectEqual(@as(u32, BTN_LEFT), rec.events[1].button.button);
}

test "palm rejection edge zones ignore resting palms and allow fast edge escape" {
    var dev = testTouchpad();
    var rec: Recorder = .{};

    // Touch starts in left edge zone (x=80 < 200) and stays >= 200ms -> remains palm even if it drifts out.
    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 80, 1500);
    sendSyn(&dev, &rec, 1, 0);
    moveSlotX(&dev, &rec, 1, 100_000, 0, 120);
    moveSlotX(&dev, &rec, 1, 250_000, 0, 500);
    moveSlotX(&dev, &rec, 1, 260_000, 0, 580);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    sendMtTouch(&dev, &rec, 1, 270_000, 0, -1, 0, 0);
    sendSyn(&dev, &rec, 1, 270_000);

    // Touch starts in right edge zone (x=3920 > 3800) and moves out within 200ms -> un-palms and moves cursor.
    sendMtTouch(&dev, &rec, 2, 0, 0, 2, 3920, 1500);
    sendSyn(&dev, &rec, 2, 0);
    moveSlotX(&dev, &rec, 2, 50_000, 0, 3500);
    // Transition frame sets baseline without jump; next frame emits motion.
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    moveSlotX(&dev, &rec, 2, 60_000, 0, 3420);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0].motion.dx < 0);
}

test "palm rejection filters high pressure contacts and releases MT_TOOL_PALM when it turns back into a finger" {
    var dev = testTouchpad();
    dev.has_mt_pressure = true;
    var rec: Recorder = .{};

    // Pressure above libinput's default threshold (130) marks the touch as palm.
    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 1000, 1000);
    send(&dev, &rec, 1, 0, EV_ABS, ABS_MT_PRESSURE, 150);
    sendSyn(&dev, &rec, 1, 0);
    // Dropping the pressure again doesn't release it.
    send(&dev, &rec, 1, 10_000, EV_ABS, ABS_MT_PRESSURE, 40);
    moveSlotX(&dev, &rec, 1, 10_000, 0, 1100);
    moveSlotX(&dev, &rec, 1, 20_000, 0, 1200);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    sendMtTouch(&dev, &rec, 1, 30_000, 0, -1, 0, 0);
    sendSyn(&dev, &rec, 1, 30_000);

    // MT_TOOL_PALM follows the kernel: switching back to MT_TOOL_FINGER releases the touch.
    sendMtTouch(&dev, &rec, 2, 0, 0, 2, 1000, 1000);
    send(&dev, &rec, 2, 0, EV_ABS, ABS_MT_TOOL_TYPE, MT_TOOL_PALM);
    sendSyn(&dev, &rec, 2, 0);
    moveSlotX(&dev, &rec, 2, 10_000, 0, 1100);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    send(&dev, &rec, 2, 20_000, EV_ABS, ABS_MT_TOOL_TYPE, MT_TOOL_FINGER);
    moveSlotX(&dev, &rec, 2, 20_000, 0, 1200);
    try std.testing.expectEqual(@as(usize, 0), rec.count); // release frame re-baselines
    moveSlotX(&dev, &rec, 2, 30_000, 0, 1300);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
}

test "disable-while-typing follows libinput timeouts and ignores modifier combos and non-typing keys" {
    var dwt: KeyboardDwt = .{};

    // Ctrl+C must NOT trigger DWT (allows Ctrl+scroll, Alt+drag, etc.).
    try std.testing.expect(!dwt.processKey(KEY_LEFTCTRL, 1, 1_000_000));
    try std.testing.expect(!dwt.processKey(46, 1, 1_010_000)); // KEY_C
    try std.testing.expect(!dwt.processKey(46, 0, 1_020_000));
    try std.testing.expect(!dwt.processKey(KEY_LEFTCTRL, 0, 1_030_000));
    // Arrows, F-keys and Esc are not typing.
    try std.testing.expect(!dwt.processKey(103, 1, 1_040_000)); // KEY_UP
    try std.testing.expect(!dwt.processKey(KEY_F1, 1, 1_050_000));
    try std.testing.expect(!dwt.processKey(KEY_ESC, 1, 1_060_000));
    try std.testing.expect(!dwt.isActive(1_070_000));

    // Shift+A triggers DWT with the 200ms timeout from the press; release doesn't extend it.
    try std.testing.expect(!dwt.processKey(KEY_LEFTSHIFT, 1, 2_000_000));
    try std.testing.expect(dwt.processKey(30, 1, 2_010_000));
    try std.testing.expect(dwt.processKey(30, 0, 2_050_000));
    try std.testing.expect(!dwt.processKey(KEY_LEFTSHIFT, 0, 2_060_000));
    try std.testing.expectEqual(@as(i64, 2_210_000), dwt.active_until_us);

    // A second key while active uses the 500ms timeout.
    try std.testing.expect(dwt.processKey(48, 1, 2_100_000));
    try std.testing.expect(dwt.processKey(48, 0, 2_150_000));
    try std.testing.expectEqual(@as(i64, 2_600_000), dwt.active_until_us);

    // Holding a key keeps re-arming in 500ms steps from the original timeout.
    try std.testing.expect(dwt.processKey(30, 1, 3_000_000)); // until 3.2s
    try std.testing.expect(dwt.isActive(4_000_000));
    try std.testing.expect(dwt.processKey(30, 0, 4_000_000)); // re-arms at 3.2, 3.7 -> until 4.2s
    try std.testing.expectEqual(@as(i64, 3_700_000), dwt.last_press_us);
    try std.testing.expectEqual(@as(i64, 4_200_000), dwt.active_until_us);
}

test "disable-while-typing treats Tab as a modifier and forgets keys after SYN_DROPPED" {
    var dwt: KeyboardDwt = .{};

    // Tab alone, and Tab+key, don't trigger DWT (libinput's tp_key_is_modifier).
    try std.testing.expect(!dwt.processKey(KEY_TAB, 1, 1_000_000));
    try std.testing.expect(!dwt.processKey(30, 1, 1_010_000));
    try std.testing.expect(!dwt.processKey(30, 0, 1_020_000));
    try std.testing.expect(!dwt.processKey(KEY_TAB, 0, 1_030_000));
    try std.testing.expect(!dwt.isActive(1_040_000));

    // A key whose release was dropped would keep the touchpad off for good.
    try std.testing.expect(dwt.processKey(30, 1, 2_000_000));
    try std.testing.expect(dwt.isActive(10_000_000));
    dwt.releaseKeys();
    try std.testing.expect(dwt.isActive(2_100_000)); // the running timeout is kept
    try std.testing.expect(!dwt.isActive(2_300_000));

    // So would a modifier whose release was dropped, by blocking DWT.
    try std.testing.expect(!dwt.processKey(KEY_LEFTCTRL, 1, 3_000_000));
    dwt.releaseKeys();
    try std.testing.expect(dwt.processKey(30, 1, 3_010_000));
}

test "a new touch keeps the slot's axis values the kernel doesn't repeat" {
    var dev = testTouchpad();
    var rec: Recorder = .{};

    // First touch in slot 0 at x=1500, lifted.
    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 1500, 1500);
    sendSyn(&dev, &rec, 1, 0);
    sendMtTouch(&dev, &rec, 1, 10_000, 0, -1, 0, 0);
    sendSyn(&dev, &rec, 1, 10_000);

    // Second touch at the same x: the kernel sends only the new tracking ID and y.
    send(&dev, &rec, 1, 100_000, EV_ABS, ABS_MT_TRACKING_ID, 2);
    send(&dev, &rec, 1, 100_000, EV_ABS, ABS_MT_POSITION_Y, 1600);
    sendSyn(&dev, &rec, 1, 100_000);
    try std.testing.expectEqual(PalmState.none, dev.slots[0].palm.state); // not a left-edge palm at x=0
    moveSlotX(&dev, &rec, 1, 110_000, 0, 1540);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    try std.testing.expect(rec.events[0].motion.dx > 0 and rec.events[0].motion.dx < 20); // 1mm, not a jump from x=0
    sendMtTouch(&dev, &rec, 1, 120_000, 0, -1, 0, 0);
    sendSyn(&dev, &rec, 1, 120_000);

    // A palm followed by another palm in the same slot: MT_TOOL_PALM isn't sent again.
    sendMtTouch(&dev, &rec, 2, 0, 0, 3, 2000, 1500);
    send(&dev, &rec, 2, 0, EV_ABS, ABS_MT_TOOL_TYPE, MT_TOOL_PALM);
    sendSyn(&dev, &rec, 2, 0);
    sendMtTouch(&dev, &rec, 2, 10_000, 0, -1, 0, 0);
    sendSyn(&dev, &rec, 2, 10_000);
    sendMtTouch(&dev, &rec, 2, 50_000, 0, 4, 2100, 1500);
    sendSyn(&dev, &rec, 2, 50_000);
    moveSlotX(&dev, &rec, 2, 60_000, 0, 2200);
    moveSlotX(&dev, &rec, 2, 70_000, 0, 2300);
    try std.testing.expectEqual(@as(usize, 1), rec.count);

    // SYN_DROPPED ends the touches but keeps the axes (no kernel state to read here).
    send(&dev, &rec, 2, 80_000, EV_SYN, SYN_DROPPED, 0);
    try std.testing.expectEqual(@as(i32, -1), dev.slots[0].tracking_id);
    try std.testing.expectEqual(@as(i32, 2300), dev.slots[0].x);
    try std.testing.expectEqual(@as(i32, MT_TOOL_PALM), dev.slots[0].tool_type);
}

/// Feeds a key to the shared activity and stops the touchpad, as Context does.
fn typeKey(activity: *Activity, tp: *Device, rec: *Recorder, code: u16, value: i32, now_us: i64) void {
    if (activity.dwt.processKey(code, value, now_us)) tp.stopActions(@intCast(@divTrunc(now_us, 1000)), Recorder.handle, rec);
}

test "disable-while-typing releases touches started after the last key and only pauses existing ones" {
    var activity: Activity = .{};
    var tp = testTouchpad();
    tp.activity = &activity;
    var rec: Recorder = .{};

    // Finger already resting/moving on the touchpad when a key is pressed.
    sendMtTouch(&tp, &rec, 1, 0, 0, 1, 1500, 1500);
    sendSyn(&tp, &rec, 1, 0);
    moveSlotX(&tp, &rec, 1, 10_000, 0, 1580);
    try std.testing.expectEqual(@as(usize, 1), rec.count);

    typeKey(&activity, &tp, &rec, 30, 1, 1_020_000); // until 1.22s
    typeKey(&activity, &tp, &rec, 30, 0, 1_050_000);

    // Motion is paused while DWT is active...
    moveSlotX(&tp, &rec, 1, 100_000, 0, 1660);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    // ...and resumes for the same touch afterwards, without a jump.
    moveSlotX(&tp, &rec, 1, 300_000, 0, 1740);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    try std.testing.expect(rec.events[1].motion.dx > 0);
    sendMtTouch(&tp, &rec, 1, 310_000, 0, -1, 0, 0);
    sendSyn(&tp, &rec, 1, 310_000);

    // Touch starting during DWT after the last key press: palm until DWT ends, then released.
    typeKey(&activity, &tp, &rec, 48, 1, 2_000_000); // until 2.2s
    typeKey(&activity, &tp, &rec, 48, 0, 2_030_000);
    sendMtTouch(&tp, &rec, 2, 100_000, 0, 2, 1500, 1500);
    sendSyn(&tp, &rec, 2, 100_000);
    moveSlotX(&tp, &rec, 2, 150_000, 0, 1600);
    moveSlotX(&tp, &rec, 2, 250_000, 0, 1700); // released here, re-baselined
    try std.testing.expectEqual(@as(usize, 2), rec.count);
    moveSlotX(&tp, &rec, 2, 260_000, 0, 1780);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
    sendMtTouch(&tp, &rec, 2, 270_000, 0, -1, 0, 0);
    sendSyn(&tp, &rec, 2, 270_000);

    // Touch that started during DWT and then saw another key press (resting palm while typing)
    // stays a palm until lifted.
    typeKey(&activity, &tp, &rec, 30, 1, 3_000_000);
    sendMtTouch(&tp, &rec, 3, 50_000, 0, 3, 1500, 1500);
    sendSyn(&tp, &rec, 3, 50_000);
    typeKey(&activity, &tp, &rec, 30, 0, 3_060_000);
    typeKey(&activity, &tp, &rec, 48, 1, 3_100_000); // until 3.6s
    typeKey(&activity, &tp, &rec, 48, 0, 3_150_000);
    moveSlotX(&tp, &rec, 3, 700_000, 0, 1600);
    moveSlotX(&tp, &rec, 3, 710_000, 0, 1700);
    try std.testing.expectEqual(@as(usize, 3), rec.count);
}

test "trackpoint activity needs three motion frames, ignores buttons and only pauses existing touches" {
    var stick: TrackpointActivity = .{};
    // Buttons never count (ThinkPad buttons live on the TrackPoint device).
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 0, .type = EV_KEY, .code = BTN_LEFT, .value = 1 }));
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 0, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }));
    // One motion frame with both axes counts once; three frames are needed.
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 10_000, .type = EV_REL, .code = REL_X, .value = 1 }));
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 10_000, .type = EV_REL, .code = REL_Y, .value = 1 }));
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 10_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }));
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 20_000, .type = EV_REL, .code = REL_X, .value = 1 }));
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 20_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }));
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 30_000, .type = EV_REL, .code = REL_X, .value = 0 }));
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 30_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }));
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 600_000, .type = EV_REL, .code = REL_X, .value = 1 }));
    // Quiet for >300ms resets the count.
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 600_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }));
    _ = stick.processEvent(.{ .sec = 1, .usec = 610_000, .type = EV_REL, .code = REL_X, .value = 1 });
    try std.testing.expect(!stick.processEvent(.{ .sec = 1, .usec = 610_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }));
    _ = stick.processEvent(.{ .sec = 1, .usec = 620_000, .type = EV_REL, .code = REL_X, .value = 1 });
    try std.testing.expect(stick.processEvent(.{ .sec = 1, .usec = 620_000, .type = EV_SYN, .code = SYN_REPORT, .value = 0 }));

    var activity: Activity = .{};
    var tp = testTouchpad();
    tp.activity = &activity;
    var rec: Recorder = .{};

    // Existing touch: paused while the trackpoint is active, resumes afterwards.
    sendMtTouch(&tp, &rec, 2, 0, 0, 1, 1500, 1500);
    sendSyn(&tp, &rec, 2, 0);
    activity.trackpointMoved(2_010_000);
    tp.stopActions(2010, Recorder.handle, &rec);
    moveSlotX(&tp, &rec, 2, 100_000, 0, 1600);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    moveSlotX(&tp, &rec, 2, 400_000, 0, 1680);
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    sendMtTouch(&tp, &rec, 2, 410_000, 0, -1, 0, 0);
    sendSyn(&tp, &rec, 2, 410_000);

    // New touch during activity is a palm and gets released once the trackpoint goes quiet.
    activity.trackpointMoved(3_000_000);
    tp.stopActions(3000, Recorder.handle, &rec);
    sendMtTouch(&tp, &rec, 3, 100_000, 0, 2, 1500, 1500);
    sendSyn(&tp, &rec, 3, 100_000);
    moveSlotX(&tp, &rec, 3, 200_000, 0, 1600);
    moveSlotX(&tp, &rec, 3, 350_000, 0, 1700); // released, re-baselined
    try std.testing.expectEqual(@as(usize, 1), rec.count);
    moveSlotX(&tp, &rec, 3, 360_000, 0, 1780);
    try std.testing.expectEqual(@as(usize, 2), rec.count);
}

test "palm rejection edge escape requires horizontal motion and honours multifinger and top edge" {
    var dev = testTouchpad(); // 100x75mm: side zones 8mm (320u), top zone 3.75mm (150u)
    var rec: Recorder = .{};

    // Leaving the left edge mostly downwards within 200ms keeps it a palm.
    sendMtTouch(&dev, &rec, 1, 0, 0, 1, 80, 1000);
    sendSyn(&dev, &rec, 1, 0);
    moveSlotXY(&dev, &rec, 1, 50_000, 0, 400, 1600);
    moveSlotX(&dev, &rec, 1, 60_000, 0, 480);
    try std.testing.expectEqual(@as(usize, 0), rec.count);
    sendMtTouch(&dev, &rec, 1, 70_000, 0, -1, 0, 0);
    sendSyn(&dev, &rec, 1, 70_000);

    // A second finger in use releases an edge palm (two-finger scroll starting at the edge).
    sendMtTouch(&dev, &rec, 2, 0, 0, 2, 1500, 1500);
    sendSyn(&dev, &rec, 2, 0);
    sendMtTouch(&dev, &rec, 2, 10_000, 1, 3, 3950, 1500);
    sendSyn(&dev, &rec, 2, 10_000);
    try std.testing.expectEqual(PalmState.none, dev.slots[1].palm.state);
    sendMtTouch(&dev, &rec, 2, 20_000, 0, -1, 0, 0);
    sendMtTouch(&dev, &rec, 2, 20_000, 1, -1, 0, 0);
    sendSyn(&dev, &rec, 2, 20_000);

    // Top edge: starts as palm, released only when moving downwards out of the zone.
    sendMtTouch(&dev, &rec, 3, 0, 0, 4, 2000, 50);
    sendSyn(&dev, &rec, 3, 0);
    try std.testing.expectEqual(PalmState.edge, dev.slots[0].palm.state);
    moveSlotXY(&dev, &rec, 3, 50_000, 0, 2000, 300);
    try std.testing.expectEqual(PalmState.none, dev.slots[0].palm.state);
    sendMtTouch(&dev, &rec, 3, 60_000, 0, -1, 0, 0);
    sendSyn(&dev, &rec, 3, 60_000);

    // No top zone when the pad has top software buttons (ThinkPad TOPBUTTONPAD).
    dev.has_topbuttons = true;
    dev.palm_edges = dev.palmEdges();
    sendMtTouch(&dev, &rec, 4, 0, 0, 5, 2000, 50);
    sendSyn(&dev, &rec, 4, 0);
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
    // A mostly vertical swipe with sideways wobble, one report every 7ms.
    for (0..20) |_| {
        _ = lock.apply(0.15, -1.0, t);
        t += 7_000;
    }
    try std.testing.expect(lock.active_v and !lock.active_h);
    // Once locked, a sideways wobble no longer reaches clients as horizontal scrolling.
    const out = lock.apply(0.4, -0.5, t);
    try std.testing.expectEqual(@as(f64, 0), out[0]);
    try std.testing.expectEqual(@as(f64, -0.5), out[1]);

    // A steady sideways swipe locks to horizontal.
    lock = .{};
    for (0..20) |_| {
        _ = lock.apply(1.0, 0.1, t);
        t += 7_000;
    }
    try std.testing.expect(lock.active_h and !lock.active_v);
    try std.testing.expectEqual(@as(f64, 0), lock.apply(1.0, 0.3, t)[1]);

    // A long deliberate diagonal frees both axes.
    lock = .{};
    for (0..20) |_| {
        _ = lock.apply(1.0, 1.0, t);
        t += 7_000;
    }
    try std.testing.expect(lock.active_h and lock.active_v);
}
