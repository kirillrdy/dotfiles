//! Shared UI primitives for the display manager greeter and the session lock
//! screen. No credentials ever enter the drawing helpers.
const std = @import("std");
const raster = @import("desktop-raster.zig");
const text = @import("desktop-text.zig");
const mainloop = @import("desktop-loop");
const native = @import("desktop-surface.zig");
pub const SecretBuffer = @import("desktop-password-entry.zig").Buffer;

pub const Status = enum { ready, authenticating, failed };

pub const warning: u32 = 0xf8e45c;
pub const accent: u32 = 0x3584e4;

pub const entry_width: f64 = 280;
pub const entry_height: f64 = 36;
pub const button_size: f64 = 36;
pub const row_spacing: f64 = 12;
const dot_radius: f64 = 3.5;
const dot_spacing: usize = 11;
const max_dots: usize = (@as(usize, @intFromFloat(entry_width)) - 24) / dot_spacing;

pub fn surfaceOptions(namespace: []const u8) native.Options {
    return .{
        .namespace = namespace,
        .layer = 3,
        .anchors = native.top | native.bottom | native.left | native.right,
        .interactive = true,
        .keyboard = .exclusive,
        .cursor = .arrow,
        .clear_buffer = false,
        .fully_opaque = true,
    };
}

pub fn spinPhase(io: std.Io) f64 {
    const period = 800 * std.time.us_per_ms;
    const phase: f64 = @floatFromInt(@mod(std.Io.Clock.awake.now(io).toMicroseconds(), period));
    return phase / period * 2 * std.math.pi;
}

pub fn label(allocator: std.mem.Allocator, renderer: *text.Renderer, value: []const u8, weight: f64, size: f64, scale: u32) ?text.Mask {
    return renderer.renderLayout(allocator, value, .{ .weight = weight, .size = size, .scale = @floatFromInt(scale) }) catch |err| {
        std.log.warn("login label: {s}", .{@errorName(err)});
        return null;
    };
}

pub fn maskExtent(mask: ?text.Mask, scale: u32) [2]f64 {
    const value = mask orelse return .{ 0, 0 };
    const factor: f64 = @floatFromInt(scale);
    const w = if (value.logical_width != 0) value.logical_width else value.width;
    const h = if (value.logical_height != 0) value.logical_height else value.height;
    return .{ @as(f64, @floatFromInt(w)) / factor, @as(f64, @floatFromInt(h)) / factor };
}

pub fn paintCenteredMask(canvas: raster.Canvas, mask: ?text.Mask, scale: u32, width: f64, y: f64, color: raster.Color) f64 {
    const size = maskExtent(mask, scale);
    if (mask) |m| m.paint(canvas, @round((width - size[0]) / 2), @round(y), color);
    return size[1];
}

pub fn paintAvatar(canvas: raster.Canvas, avatar: ?raster.Image, cx: f64, cy: f64, size: f64) void {
    const radius = size / 2;
    if (avatar) |image| {
        const s = canvas.scale;
        const rect: raster.Rect = .{ .x = (cx - radius) * s, .y = (cy - radius) * s, .width = size * s, .height = size * s };
        const clip: raster.Shape = .{ .circle = .{ .center = .{ .x = cx * s, .y = cy * s }, .radius = radius * s } };
        if (raster.blitWithOptions(canvas.target, image, rect, .{ .shape = clip })) return else |_| {}
    }
    const k = size / 128.0;
    canvas.draw(&.{.{ .circle = .{ .center = .{ .x = cx, .y = cy }, .radius = radius } }}, raster.Color.rgb(0xffffff, 0.12));
    var body: [25]raster.Point = undefined;
    for (&body, 0..) |*point, i| {
        const angle = std.math.pi * @as(f64, @floatFromInt(i)) / 24;
        point.* = .{ .x = cx - 34 * k * @cos(angle), .y = cy + 38 * k - 30 * k * @sin(angle) };
    }
    canvas.draw(&.{.{ .polygon = &body }}, raster.Color.rgb(0xffffff, 0.8));
    canvas.draw(&.{.{ .circle = .{ .center = .{ .x = cx, .y = cy - 12 * k }, .radius = 17 * k } }}, raster.Color.rgb(0xffffff, 0.8));
}

pub fn paintBackButton(canvas: raster.Canvas, rect: raster.Rect, busy: bool, hovered: bool) void {
    const cx = rect.x + rect.width / 2;
    const cy = rect.y + rect.height / 2;
    const alpha: f64 = if (busy) 0.05 else if (hovered) 0.18 else 0.10;
    canvas.draw(&.{rect.shape(rect.height / 2)}, raster.Color.rgb(0xffffff, alpha));
    const chevron = [_]raster.Shape{
        .{ .line = .{ .start = .{ .x = cx + 2.5, .y = cy - 5 }, .end = .{ .x = cx - 2.5, .y = cy }, .radius = 1 } },
        .{ .line = .{ .start = .{ .x = cx - 2.5, .y = cy }, .end = .{ .x = cx + 2.5, .y = cy + 5 }, .radius = 1 } },
    };
    canvas.draw(&chevron, raster.Color.rgb(0xffffff, if (busy) 0.4 else 0.9));
}

pub fn paintEntryFrame(canvas: raster.Canvas, rect: raster.Rect, busy: bool) void {
    canvas.draw(&.{rect.shape(rect.height / 2)}, raster.Color.rgb(0xffffff, if (busy) 0.05 else 0.10));
    if (!busy) {
        const ring: raster.Rect = .{ .x = rect.x + 1, .y = rect.y + 1, .width = rect.width - 2, .height = rect.height - 2 };
        canvas.draw(&.{ring.stroke(rect.height / 2 - 1, 2)}, raster.Color.rgb(accent, 0.65));
    }
}

pub fn paintPasswordDots(canvas: raster.Canvas, rect: raster.Rect, typed: usize, busy: bool, placeholder: ?text.Mask, scale: u32) void {
    const center_y = rect.y + rect.height / 2;
    const content = raster.Color.rgb(0xffffff, if (busy) 0.5 else 1.0);
    const dots: usize = @min(typed, max_dots);
    if (dots == 0 and !busy) {
        if (placeholder) |m| m.paint(canvas, rect.x + 16, @round(center_y - maskExtent(placeholder, scale)[1] / 2), raster.Color.rgb(0xffffff, 0.5));
    }
    var shapes: [max_dots + 1]raster.Shape = undefined;
    for (0..dots) |i| shapes[i] = .{ .circle = .{ .center = .{ .x = rect.x + 18 + @as(f64, @floatFromInt(i * dot_spacing)), .y = center_y }, .radius = dot_radius } };
    var count = dots;
    if (!busy) {
        const caret_x = rect.x + 13 + @as(f64, @floatFromInt(dots * dot_spacing));
        shapes[count] = .{ .line = .{ .start = .{ .x = caret_x, .y = center_y - 9 }, .end = .{ .x = caret_x, .y = center_y + 9 }, .radius = 0.5 } };
        count += 1;
    }
    canvas.draw(shapes[0..count], content);
}

pub fn paintSpinner(canvas: raster.Canvas, cx: f64, cy: f64, spin: f64) void {
    const track: raster.Rect = .{ .x = cx - 8, .y = cy - 8, .width = 16, .height = 16 };
    canvas.draw(&.{track.stroke(8, 2)}, raster.Color.rgb(0xffffff, 0.15));
    canvas.draw(&.{.{ .arc = .{ .center = .{ .x = cx, .y = cy }, .radius = 8, .start = spin, .end = spin + std.math.pi * 0.75, .stroke = 2 } }}, raster.Color.rgb(0xffffff, 0.9));
}

pub fn Prompt(comptime App: type) type {
    return struct {
        const Self = @This();
        loop: *mainloop.MainLoop,
        password: *SecretBuffer,
        typed: usize = 0,
        caps_lock: bool = false,
        busy: bool = false,
        failed: bool = false,
        done: bool = false,
        spinner: u32 = 0,
        retry_timer: u32 = 0,

        fn app(self: *Self) *App {
            return @fieldParentPtr("prompt", self);
        }
        pub fn status(self: *const Self) Status {
            return if (self.failed) .failed else if (self.busy) .authenticating else .ready;
        }
        pub fn accepting(self: *const Self) bool {
            return !self.busy and !self.done;
        }
        fn recount(self: *Self) bool {
            const count = self.password.characters(self.password.len);
            if (count == self.typed) return false;
            self.typed = count;
            if (count > 0) self.failed = false;
            return true;
        }
        pub fn insert(self: *Self, value: []const u8) void {
            if (!self.accepting()) return;
            self.password.append(value);
            if (self.recount()) App.render(self.app());
        }
        pub fn backspace(self: *Self) void {
            if (!self.accepting()) return;
            self.password.backspace();
            if (self.recount()) App.render(self.app());
        }
        pub fn setCapsLock(self: *Self, on: bool) void {
            if (on == self.caps_lock) return;
            self.caps_lock = on;
            App.render(self.app());
        }
        pub fn reset(self: *Self) void {
            self.password.clear();
            self.typed = 0;
            self.failed = false;
        }
        pub fn authenticate(self: *Self) void {
            if (self.password.len == 0 or !self.accepting()) return;
            self.busy = true;
            self.failed = false;
            App.render(self.app());
            if (self.spinner == 0) self.spinner = self.loop.timeout(50, self, spin);
            self.loop.background(self, authWork, authDone);
        }
        pub fn deinit(self: *Self) void {
            while (self.busy and self.retry_timer == 0) _ = self.loop.iteration(true);
            self.loop.cancel(&self.retry_timer);
            self.loop.cancel(&self.spinner);
            self.retry_timer = 0;
            self.spinner = 0;
            self.reset();
        }
        fn authWork(self: *Self) bool {
            const success = App.verify(self.app());
            self.password.clear();
            return success;
        }
        fn authDone(self: *Self, success: bool) void {
            self.busy = false;
            self.typed = 0;
            if (success and !self.done and App.acceptAuth(self.app())) {
                self.done = true;
                App.authenticated(self.app());
            } else {
                self.failed = true;
                if (!self.done) {
                    self.busy = true;
                    self.loop.after(&self.retry_timer, App.retry_ms, self, retry);
                    App.render(self.app());
                }
            }
        }
        fn retry(self: *Self) void {
            self.busy = false;
            App.render(self.app());
        }
        fn spin(self: *Self) bool {
            if (!self.busy or self.failed or self.done) {
                self.spinner = 0;
                return false;
            }
            App.render(self.app());
            return true;
        }
    };
}
