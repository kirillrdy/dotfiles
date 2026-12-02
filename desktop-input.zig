//! Opt-in Wayland input for native surfaces. Passive clients never bind seats.
const std = @import("std");
const mainloop = @import("desktop-loop.zig");
const wl = @import("wayland-client");
const native = @import("desktop-surface.zig");
const keyboard = @import("desktop-keyboard.zig");

pub const TextState = struct { text: [:0]const u8, cursor: u32, anchor: u32, rect: @import("desktop-raster.zig").IntRect, private: bool = false };

pub const Events = struct {
    leave: ?*const fn (?*anyopaque, *native.Surface) void = null,
    motion: ?*const fn (?*anyopaque, *native.Surface, f64, f64) void = null,
    button: ?*const fn (?*anyopaque, *native.Surface, u32, bool, f64, f64) void = null,
    key: ?*const fn (?*anyopaque, *native.Surface, u32, bool) void = null,
    symbol: ?*const fn (?*anyopaque, *native.Surface, u32, u32, bool) bool = null,
    text: ?*const fn (?*anyopaque, *native.Surface, []const u8) void = null,
    focus: ?*const fn (?*anyopaque, *native.Surface, bool) void = null,
    scroll: ?*const fn (?*anyopaque, *native.Surface, u32, f64) void = null,
    surrounding: ?*const fn (?*anyopaque, *native.Surface) ?TextState = null,
    preedit: ?*const fn (?*anyopaque, *native.Surface, []const u8, i32) void = null,
    commit: ?*const fn (?*anyopaque, *native.Surface, []const u8) void = null,
    delete: ?*const fn (?*anyopaque, *native.Surface, u32, u32) void = null,
};

pub const Seat = struct {
    client: *native.Client,
    name: u32,
    serial: u32 = 0,
    proxy: wl.wl_seat,
    pointer: ?wl.wl_pointer = null,
    keyboard: ?wl.wl_keyboard = null,
    pointer_focus: ?*native.Surface = null,
    keyboard_focus: ?*native.Surface = null,
    cursor: ?wl.wl_surface = null,
    cursor_shape: ?wl.wp_cursor_shape_device_v1 = null,
    x: f64 = 0,
    y: f64 = 0,
    xkb: keyboard.Keyboard = .{},
    repeat_rate: u32 = 0,
    repeat_delay: u32 = 0,
    repeat_code: ?u32 = null,
    repeat_source: u32 = 0,
    clipboard: ?*@import("desktop-clipboard.zig").Device = null,

    pub fn bindClipboard(self: *Seat) void {
        if (self.clipboard != null) return;
        const manager = self.client.clipboard_manager orelse return;
        self.clipboard = @import("desktop-clipboard.zig").Device.create(self, manager) catch null;
    }
    pub fn bindCursorShape(self: *Seat) void {
        if (self.cursor_shape != null) return;
        const manager = self.client.cursor_manager orelse return;
        const pointer = self.pointer orelse return;
        self.cursor_shape = manager.get_pointer(pointer);
    }

    pub fn create(client: *native.Client, registry: wl.wl_registry, name: u32, version: u32) !*Seat {
        const self = try client.allocator.create(Seat);
        errdefer client.allocator.destroy(self);
        self.* = .{ .client = client, .name = name, .proxy = registry.bind(name, wl.wl_seat, @min(version, 5)) };
        self.proxy.listen(Seat, self, seatEvent);
        return self;
    }
    pub fn destroy(self: *Seat) void {
        if (self.clipboard) |value| value.destroy();
        self.leaveFocus();
        self.stopRepeat();
        self.xkb.deinit();
        if (self.cursor_shape) |value| value.destroy();
        if (self.cursor) |value| value.destroy();
        if (self.pointer) |value| releasePointer(value);
        if (self.keyboard) |value| releaseKeyboard(value);
        if (self.proxy.version() >= 5) self.proxy.release() else self.proxy.destroy();
        self.client.allocator.destroy(self);
    }
    fn releasePointer(pointer: wl.wl_pointer) void {
        if (pointer.version() >= 3) pointer.release() else pointer.destroy();
    }
    fn releaseKeyboard(value: wl.wl_keyboard) void {
        if (value.version() >= 3) value.release() else value.destroy();
    }
    pub fn forget(self: *Seat, surface: *native.Surface) void {
        if (self.pointer_focus == surface) self.pointer_focus = null;
        if (self.keyboard_focus == surface) {
            self.keyboard_focus = null;
            self.stopRepeat();
            self.xkb.reset();
        }
    }
    fn find(self: *Seat, proxy: ?wl.wl_surface) ?*native.Surface {
        for (self.client.surfaces.items) |surface| {
            if (native.same(surface.proxy, proxy) and surface.options.interactive) return surface;
        }
        return null;
    }
    fn seatEvent(self: *Seat, seat: wl.wl_seat, event: wl.wl_seat.Event) void {
        const flags = switch (event) {
            .capabilities => |value| value.capabilities,
            .name => return,
        };
        if (flags & wl.wl_seat.Capability.pointer != 0 and self.pointer == null) {
            const pointer = seat.get_pointer();
            self.pointer = pointer;
            pointer.listen(Seat, self, pointerEvent);
            self.bindCursorShape();
        } else if (flags & wl.wl_seat.Capability.pointer == 0) if (self.pointer) |pointer| {
            self.leaveFocus();
            if (self.cursor_shape) |value| value.destroy();
            self.cursor_shape = null;
            releasePointer(pointer);
            self.pointer = null;
            self.pointer_focus = null;
        };
        if (flags & wl.wl_seat.Capability.keyboard != 0 and self.keyboard == null) {
            const value = seat.get_keyboard();
            self.keyboard = value;
            value.listen(Seat, self, keyboardEvent);
        } else if (flags & wl.wl_seat.Capability.keyboard == 0) if (self.keyboard) |value| {
            self.leaveKeyboard();
            self.xkb.deinit();
            releaseKeyboard(value);
            self.keyboard = null;
            self.keyboard_focus = null;
        };
    }

    fn pointerEvent(self: *Seat, pointer: wl.wl_pointer, event: wl.wl_pointer.Event) void {
        switch (event) {
            .enter => |value| self.enter(pointer, value.serial, value.surface, value.surface_x, value.surface_y),
            .leave => self.leaveFocus(),
            .motion => |value| {
                self.x = value.surface_x;
                self.y = value.surface_y;
                if (self.pointer_focus) |surface| if (surface.input.motion) |callback| callback(surface.data, surface, self.x, self.y);
            },
            .button => |value| {
                self.serial = value.serial;
                if (self.pointer_focus) |surface| if (surface.input.button) |callback| callback(surface.data, surface, value.button, value.state == wl.wl_pointer.ButtonState.pressed, self.x, self.y);
            },
            .axis => |value| if (self.pointer_focus) |surface| if (surface.input.scroll) |callback| callback(surface.data, surface, value.axis, value.value),
            else => {},
        }
    }
    fn enter(self: *Seat, pointer: wl.wl_pointer, serial: u32, proxy: wl.wl_surface, x: f64, y: f64) void {
        self.pointer_focus = self.find(proxy);
        self.x = x;
        self.y = y;
        const surface = self.pointer_focus orelse return;
        if (surface.options.cursor == .arrow and self.cursor_shape != null) {
            self.cursor_shape.?.set_shape(serial, wl.wp_cursor_shape_device_v1.Shape.default);
            self.client.flush();
        } else {
            if (self.cursor == null) self.cursor = self.client.compositor.?.create_surface();
            native.setCursor(surface, self.cursor.?, pointer, serial) catch |err| std.log.warn("native cursor: {s}", .{@errorName(err)});
        }
        if (surface.input.motion) |callback| callback(surface.data, surface, self.x, self.y);
    }
    fn leaveFocus(self: *Seat) void {
        const surface = self.pointer_focus orelse return;
        self.pointer_focus = null;
        if (surface.input.leave) |callback| callback(surface.data, surface);
    }

    fn keyboardEvent(self: *Seat, _: wl.wl_keyboard, event: wl.wl_keyboard.Event) void {
        switch (event) {
            .keymap => |value| {
                self.stopRepeat();
                self.xkb.load(self.client.allocator, self.client.io, self.client.environ, value.fd, value.format, value.size);
            },
            .enter => |value| {
                self.leaveKeyboard();
                self.keyboard_focus = self.find(value.surface);
                if (self.keyboard_focus) |surface| if (surface.input.focus) |callback| callback(surface.data, surface, true);
            },
            .leave => self.leaveKeyboard(),
            .key => |value| self.key(value.serial, value.key, value.state == wl.wl_keyboard.KeyState.pressed),
            .modifiers => |value| self.xkb.update(value.mods_depressed, value.mods_latched, value.mods_locked, value.group),
            .repeat_info => |value| {
                self.stopRepeat();
                self.repeat_rate = @intCast(std.math.clamp(value.rate, 0, 200));
                self.repeat_delay = @intCast(std.math.clamp(value.delay, 1, 10000));
            },
        }
    }
    fn leaveKeyboard(self: *Seat) void {
        self.stopRepeat();
        self.xkb.reset();
        const surface = self.keyboard_focus orelse return;
        self.keyboard_focus = null;
        if (surface.input.focus) |callback| callback(surface.data, surface, false);
    }
    fn key(self: *Seat, serial: u32, code: u32, pressed: bool) void {
        self.serial = serial;
        if (pressed) {
            self.stopRepeat();
            if (self.repeat_rate > 0 and self.xkb.repeats(code)) {
                self.repeat_code = code;
                self.repeat_source = self.client.loop.timeout(self.repeat_delay, self, repeatBegin);
            }
        } else if (self.repeat_code == code) self.stopRepeat();
        self.dispatchKey(code, pressed);
    }
    fn dispatchKey(self: *Seat, code: u32, pressed: bool) void {
        const surface = self.keyboard_focus orelse return;
        if (surface.input.symbol) |callback| {
            if (callback(surface.data, surface, self.xkb.symbol(code), self.xkb.modifiers(), pressed)) {
                self.xkb.reset();
                return;
            }
        }
        if (pressed) if (surface.input.text) |callback| {
            var buffer: [128]u8 = @splat(0);
            defer std.crypto.secureZero(u8, &buffer);
            const value = self.xkb.text(code, &buffer);
            if (value.len > 0) callback(surface.data, surface, value);
        };
        if (surface.input.key) |callback| callback(surface.data, surface, code, pressed);
    }
    fn stopRepeat(self: *Seat) void {
        if (self.repeat_source != 0) _ = self.client.loop.remove(self.repeat_source);
        self.repeat_source = 0;
        self.repeat_code = null;
    }
    fn repeatBegin(self: *Seat) bool {
        self.repeat_source = 0;
        const code = self.repeat_code orelse return false;
        self.repeat_source = self.client.loop.timeout(@max(1, 1000 / self.repeat_rate), self, repeatTick);
        self.dispatchKey(code, true);
        return false;
    }
    fn repeatTick(self: *Seat) bool {
        const code = self.repeat_code orelse return false;
        self.dispatchKey(code, true);
        return self.repeat_source != 0;
    }
};
