//! The Sound settings page: volume and mute of the default output and input.
const std = @import("std");
const testing = @import("desktop-testing.zig");
const raster = @import("desktop-raster.zig");
const text = @import("desktop-text.zig");
const audio = @import("desktop-audio.zig");
const p = @import("desktop-preferences-view.zig");
const Resources = @import("desktop-resources.zig").Resources;
pub const Rect = raster.Rect;
pub const Control = enum { volume, mute, close, wifi_nav, network_nav, sound_nav, power_nav };
pub const Target = struct {
    row: usize = 0,
    control: Control = .volume,
};
pub const Row = struct {
    target: audio.Target,
    state: ?audio.State = null,
    pending: ?f64 = null,
};
const Label = enum { settings, sound, output, input, volume, unavailable, wifi_nav, network_nav, sound_nav, power_nav };
const captions = [_][]const u8{ "Settings", "Sound", "Output", "Input", "Volume", "Unavailable", "Wi-Fi", "Network", "Sound", "Power" };
const nav = [_]Control{ .wifi_nav, .network_nav, .sound_nav, .power_nav };
pub const View = struct {
    resources: *Resources,
    rows: [2]Row = .{ .{ .target = .output }, .{ .target = .input } },
    width: u32 = 980,
    viewport_height: u32 = 700,
    scale: u32 = 0,
    focus: ?Target = null,
    hover: ?Target = null,
    pressed: ?Target = null,
    keyboard_focus: bool = false,
    renderer: text.Renderer,
    labels: [captions.len]?text.Mask = @splat(null),
    icons: p.Icons = .{},
    message: []const u8 = "",
    message_mask: ?text.Mask = null,
    pub fn invalidate(self: *View, allocator: std.mem.Allocator) void {
        for (&self.labels) |*mask| {
            if (mask.*) |m| m.deinit(allocator);
            mask.* = null;
        }
        if (self.message_mask) |mask| mask.deinit(allocator);
        self.message_mask = null;
        self.scale = 0;
    }
    pub fn deinit(self: *View, allocator: std.mem.Allocator) void {
        self.invalidate(allocator);
        self.icons.deinit(allocator);
        self.renderer.deinit();
    }
    pub fn sidebar(self: *const View) f64 {
        return @min(280, @as(f64, @floatFromInt(self.width)) * 0.3);
    }
    fn contentWidth(self: *const View) f64 {
        return @min(576, @as(f64, @floatFromInt(self.width)) - self.sidebar() - 48);
    }
    fn contentX(self: *const View) f64 {
        return self.sidebar() + (@as(f64, @floatFromInt(self.width)) - self.sidebar() - self.contentWidth()) / 2;
    }
    fn groupRect(self: *const View, row: usize) Rect {
        return .{ .x = self.contentX(), .y = if (row == 0) 110 else 247, .width = self.contentWidth(), .height = 63 };
    }
    pub fn rect(self: *const View, target: Target) Rect {
        const x = self.contentX();
        const w = self.contentWidth();
        const y = self.groupRect(target.row).y;
        return switch (target.control) {
            .volume => .{ .x = x + 174, .y = y + 14, .width = w - 190, .height = 36 },
            .mute => .{ .x = x + 128, .y = y + 14, .width = 36, .height = 36 },
            .wifi_nav, .network_nav, .sound_nav, .power_nav => .{ .x = 6, .y = switch (target.control) {
                .wifi_nav => @as(f64, 52),
                .network_nav => 97,
                .power_nav => 187,
                else => 142,
            }, .width = self.sidebar() - 12, .height = 43 },
            .close => .{ .x = @as(f64, @floatFromInt(self.width)) - 35, .y = 11, .width = 24, .height = 24 },
        };
    }
    pub fn active(self: *const View, target: Target) bool {
        return switch (target.control) {
            .volume, .mute => target.row < self.rows.len and self.rows[target.row].state != null,
            else => true,
        };
    }
    pub fn hit(self: *const View, x: f64, y: f64) ?Target {
        if (self.rect(.{ .control = .close }).contains(x, y)) return .{ .control = .close };
        for (nav) |control| {
            const target: Target = .{ .control = control };
            if (self.rect(target).contains(x, y)) return target;
        }
        for (0..self.rows.len) |i| for ([_]Control{ .volume, .mute }) |control| {
            const t: Target = .{ .row = i, .control = control };
            if (self.active(t) and self.rect(t).contains(x, y)) return t;
        };
        return null;
    }
    pub fn percent(self: *const View, target: Target, x: f64) f64 {
        const r = self.rect(target);
        return @round(std.math.clamp((x - r.x - 8) / (r.width - 16), 0, 1) * 100);
    }
    pub fn moveFocus(self: *View, backwards: bool) void {
        const order = [_]Target{ .{ .row = 0, .control = .mute }, .{ .row = 0, .control = .volume }, .{ .row = 1, .control = .mute }, .{ .row = 1, .control = .volume }, .{ .control = .close }, .{ .control = .wifi_nav }, .{ .control = .network_nav }, .{ .control = .sound_nav }, .{ .control = .power_nav } };
        const start = if (self.focus) |f| for (order, 0..) |t, i| {
            if (std.meta.eql(t, f)) break i;
        } else 0 else if (backwards) @as(usize, 0) else order.len - 1;
        for (1..order.len + 1) |step| {
            const t = order[if (backwards) (start + order.len - step) % order.len else (start + step) % order.len];
            if (self.active(t)) {
                self.focus = t;
                self.keyboard_focus = true;
                return;
            }
        }
        self.focus = null;
    }
    pub fn prepare(self: *View, allocator: std.mem.Allocator, scale: u32) !void {
        if (self.scale != scale) {
            self.invalidate(allocator);
            self.scale = scale;
        }
        const factor: f64 = @floatFromInt(scale);
        for (captions, &self.labels, 0..) |label_text, *mask, i| {
            const bold = i <= 3;
            if (mask.* == null) mask.* = try self.renderer.renderLayout(allocator, label_text, .{ .weight = if (bold) 700 else 400, .size = 14.666, .scale = factor });
        }
        if (self.message.len != 0 and self.message_mask == null) self.message_mask = try self.renderer.renderLayout(allocator, self.message, .{ .size = 13, .scale = factor, .width = @intFromFloat((self.contentWidth() - 32) * factor), .lines = 3, .ellipsize = true });
    }
    fn caption(self: *const View, canvas: raster.Canvas, label: Label, bounds: Rect, centered: bool, tint: u32) void {
        self.labels[@backingInt(label)].?.paintCentered(canvas, bounds, centered, color(tint));
    }
    fn icon(self: *View, allocator: std.mem.Allocator, canvas: raster.Canvas, name: []const u8, bounds: Rect, size: u32) void {
        self.icons.paintCentered(self.resources, allocator, canvas, name, bounds, size);
    }
    fn controlFocus(self: *const View, canvas: raster.Canvas, t: Target) void {
        if (self.keyboard_focus) if (self.focus) |f| if (std.meta.eql(f, t) and self.active(t)) p.focus(canvas, self.rect(t));
    }
    fn slider(self: *View, allocator: std.mem.Allocator, canvas: raster.Canvas, i: usize) void {
        const row = self.rows[i];
        const t: Target = .{ .row = i };
        const r = self.rect(t);
        const value = std.math.clamp(row.pending orelse row.state.?.percent, 0, 100);
        const knob = r.x + 8 + (r.width - 16) * value / 100;
        const muted = row.state.?.muted;
        raster.rounded(canvas, .{ .x = r.x + 8, .y = r.y + 16, .width = r.width - 16, .height = 4 }, 2, 0x626266);
        raster.rounded(canvas, .{ .x = r.x + 8, .y = r.y + 16, .width = @max(0.01, knob - r.x - 8), .height = 4 }, 2, if (muted) 0x929296 else 0x3584e4);
        canvas.draw(&.{.{ .circle = .{ .center = .{ .x = knob, .y = r.y + 18 }, .radius = 10 } }}, color(0xd5d5d7));
        const mute: Target = .{ .row = i, .control = .mute };
        const mr = self.rect(mute);
        if (self.hover) |h| if (std.meta.eql(h, mute)) raster.rounded(canvas, mr, 6, 0x47474b);
        self.icon(allocator, canvas, if (row.target == .input) (if (muted) "microphone-sensitivity-muted-symbolic" else "audio-input-microphone-symbolic") else if (muted) "audio-volume-muted-symbolic" else if (value < 34) "audio-volume-low-symbolic" else if (value < 67) "audio-volume-medium-symbolic" else "audio-volume-high-symbolic", mr, 16);
        self.controlFocus(canvas, t);
        self.controlFocus(canvas, mute);
    }
    pub fn paint(self: *View, allocator: std.mem.Allocator, target: raster.Buffer) void {
        @memset(target.pixels, 0xff222226);
        const canvas: raster.Canvas = .{ .target = target, .scale = @floatFromInt(self.scale) };
        const x = self.contentX();
        const w = self.contentWidth();
        for (self.rows, 0..) |row, i| {
            const r = self.groupRect(i);
            self.caption(canvas, if (row.target == .input) .input else .output, .{ .x = x, .y = r.y - 40, .width = w, .height = 34 }, false, 0xffffff);
            raster.rounded(canvas, r, 12, p.card);
            if (row.state != null) {
                self.caption(canvas, .volume, .{ .x = x + 14, .y = r.y, .width = 114, .height = r.height }, false, 0xffffff);
                self.slider(allocator, canvas, i);
            } else self.caption(canvas, .unavailable, .{ .x = x + 14, .y = r.y, .width = w - 28, .height = r.height }, false, p.secondary);
        }
        raster.rounded(canvas, .{ .x = 0, .y = 0, .width = self.sidebar(), .height = @floatFromInt(self.viewport_height) }, 0, 0x2e2e32);
        raster.rounded(canvas, .{ .x = self.sidebar(), .y = 0, .width = @as(f64, @floatFromInt(self.width)) - self.sidebar(), .height = 46 }, 0, p.background);
        self.caption(canvas, .settings, .{ .x = 0, .y = 0, .width = self.sidebar(), .height = 46 }, true, 0xffffff);
        self.caption(canvas, .sound, .{ .x = self.sidebar(), .y = 0, .width = @as(f64, @floatFromInt(self.width)) - self.sidebar(), .height = 46 }, true, 0xffffff);
        for (nav, [_]Label{ .wifi_nav, .network_nav, .sound_nav, .power_nav }, p.nav_icons) |control, label, icon_name| {
            const t: Target = .{ .control = control };
            const r = self.rect(t);
            const selected = control == .sound_nav;
            if (selected or (self.hover != null and std.meta.eql(self.hover.?, t))) raster.rounded(canvas, r, 9, if (selected) 0x414145 else 0x38383c);
            self.icon(allocator, canvas, icon_name, .{ .x = r.x + 14, .y = r.y, .width = 16, .height = r.height }, 16);
            self.caption(canvas, label, .{ .x = r.x + 42, .y = r.y, .width = r.width - 56, .height = r.height }, false, 0xffffff);
            self.controlFocus(canvas, t);
        }
        const close_target: Target = .{ .control = .close };
        raster.rounded(canvas, self.rect(close_target), 12, 0x38383c);
        self.icon(allocator, canvas, "window-close-symbolic", self.rect(close_target), 12);
        self.controlFocus(canvas, close_target);
        if (self.message_mask) |mask| {
            const h = @as(f64, @floatFromInt(mask.logical_height)) / canvas.scale + 20;
            const r = Rect{ .x = x + 8, .y = @as(f64, @floatFromInt(self.viewport_height)) - h - 16, .width = w - 16, .height = h };
            raster.rounded(canvas, r, 10, 0x45454b);
            mask.paintCentered(canvas, r, true, color(0xffffff));
        }
    }
};
const color = raster.hex;

test "integration: sound view renders available and unavailable devices at both scales" {
    var env: testing.Env = undefined;
    try env.init();
    defer env.deinit();
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var view: View = .{ .resources = &env.resources, .renderer = .{ .resources = &env.resources } };
    defer view.deinit(allocator);
    view.message = "Audio service unavailable";
    view.rows[0].state = .{ .percent = 135, .muted = true };
    for ([_]u32{ 1, 2 }) |scale| {
        try view.prepare(allocator, scale);
        const pixels = try allocator.alloc(u32, view.width * view.viewport_height * scale * scale);
        defer allocator.free(pixels);
        view.paint(allocator, .{ .pixels = pixels, .width = view.width * scale, .height = view.viewport_height * scale });
        try std.testing.expect(std.mem.count(u32, pixels, &.{0xff222226}) < pixels.len);
    }
}

test "keyboard focus skips controls of an unavailable device" {
    var view: View = .{ .resources = undefined, .renderer = undefined };
    view.rows[0].state = .{ .percent = 50 };
    view.moveFocus(false);
    try std.testing.expectEqual(Target{ .row = 0, .control = .mute }, view.focus.?);
    view.moveFocus(false);
    view.moveFocus(false);
    try std.testing.expectEqual(Control.close, view.focus.?.control);
}
