//! Native Adwaita-style drawing primitives shared by settings pages.
const std = @import("std");
const decode = @import("desktop-decode.zig");
const imaging = @import("desktop-image.zig");
const form = @import("desktop-form.zig");
const Resources = @import("desktop-resources.zig").Resources;
const raster = @import("desktop-raster.zig");
pub const Rect = form.Rect;
pub const Canvas = raster.Canvas;
pub const background = 0x222226;
pub const card = 0x323236;
pub const secondary = 0x9a9a9e;
pub const Frame = struct {
    width: f64,
    height: f64,
    sidebar: f64,
    x: f64,
    content_width: f64,
    pub fn init(ui: *form.Form, sidebar: f64) Frame {
        const w: f64 = @floatFromInt(ui.width);
        const h: f64 = @floatFromInt(@max(400, ui.viewport_height));
        const content = @min(576, w - sidebar - 48);
        ui.height = @intFromFloat(h);
        return .{ .width = w, .height = h, .sidebar = sidebar, .x = sidebar + (w - sidebar - content) / 2, .content_width = content };
    }
};
pub fn reset(ui: *form.Form) void {
    for (ui.items.items) |item| {
        item.visible = false;
        item.pinned = false;
        item.clip = null;
    }
}
pub fn place(ui: *form.Form, id: usize, rect: Rect) void {
    const item = ui.get(id);
    item.visible = true;
    item.bounds = rect;
    if (item.entry) |entry| entry.rect = .{ .x = rect.x + 12, .y = rect.y + 24, .width = rect.width - 24, .height = @max(30, rect.height - 28) };
}
pub fn fill(canvas: Canvas, rect: Rect, rgb: u32, radius: f64) void {
    canvas.draw(&.{.{ .rounded_rect = .{ .rect = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height }, .radius = radius } }}, raster.Color.rgb(rgb, 1));
}
pub fn line(canvas: Canvas, x: f64, y: f64, width: f64) void {
    fill(canvas, .{ .x = x, .y = y, .width = width, .height = 1 }, background, 0);
}
pub fn focus(canvas: Canvas, rect: Rect) void {
    canvas.draw(&.{.{ .rounded_stroke = .{ .rect = .{ .x = rect.x + 1, .y = rect.y + 1, .width = rect.width - 2, .height = rect.height - 2 }, .radius = 7, .width = 2 } }}, raster.Color.rgb(0x868688, 1));
}
pub fn text(ui: *form.Form, canvas: Canvas, value: [:0]const u8, rect: Rect, size: f64, bold: bool, centered: bool, tint: u32) !void {
    try textAligned(ui, canvas, value, rect, size, bold, if (centered) .center else .left, tint);
}
pub fn textAligned(ui: *form.Form, canvas: Canvas, value: [:0]const u8, rect: Rect, size: f64, bold: bool, alignment: enum { left, center, right }, tint: u32) !void {
    if (value.len == 0) return;
    const mask = try ui.renderer.renderLayout(ui.allocator, value, .{ .font = if (bold) "Adwaita Sans Bold" else "Adwaita Sans", .size = size * canvas.scale, .dpi = 96 * canvas.scale, .width = @intFromFloat(@max(1, rect.width) * canvas.scale), .ellipsize = true, .lines = 1, .alignment = switch (alignment) {
        .left => .left,
        .center => .center,
        .right => .right,
    }, .origin = .top });
    defer mask.deinit(ui.allocator);
    mask.paint(canvas, rect.x, rect.y + (rect.height - @as(f64, @floatFromInt(mask.logical_height)) / canvas.scale) / 2, raster.Color.rgb(tint, 1));
}
pub fn title(ui: *form.Form, canvas: Canvas, id: usize, rect: Rect, bold: bool, tint: u32) !void {
    const item = ui.get(id);
    if (item.title_mask == null) item.title_mask = try ui.renderer.renderLayout(ui.allocator, item.title, .{ .font = if (bold) "Adwaita Sans Bold" else "Adwaita Sans", .size = 14.666 * canvas.scale, .dpi = 96 * canvas.scale, .width = @intFromFloat(@max(1, rect.width) * canvas.scale), .ellipsize = true, .lines = 1, .origin = .top });
    item.title_mask.?.paintCentered(canvas, rect, false, raster.Color.rgb(tint, 1));
}
pub fn button(ui: *form.Form, canvas: Canvas, id: usize, suggested: bool, destructive: bool) !void {
    const item = ui.get(id);
    if (!item.visible) return;
    const enabled = ui.active(id);
    fill(canvas, item.bounds, if (suggested) (if (enabled) @as(u32, 0x3584e4) else 0x295082) else if (ui.hover == id) @as(u32, 0x47474b) else 0x3d3d41, 7);
    try text(ui, canvas, item.title, item.bounds, 14.666, suggested, true, if (!enabled) secondary else if (destructive) @as(u32, 0xff7b86) else 0xffffff);
    if (ui.focus == id) focus(canvas, item.bounds);
}
pub fn toggle(ui: *form.Form, canvas: Canvas, id: usize) !void {
    const item = ui.get(id);
    const r = item.bounds;
    const enabled = ui.active(id);
    try title(ui, canvas, id, .{ .x = r.x + 14, .y = r.y, .width = r.width - 90, .height = r.height }, false, if (enabled) @as(u32, 0xffffff) else secondary);
    const track = Rect{ .x = r.x + r.width - 60, .y = r.y + (r.height - 26) / 2, .width = 46, .height = 26 };
    fill(canvas, track, if (item.checked) 0x3584e4 else 0x68686c, 13);
    canvas.draw(&.{.{ .circle = .{ .center = .{ .x = track.x + (if (item.checked) @as(f64, 33) else 13), .y = track.y + 13 }, .radius = 10 } }}, raster.Color.rgb(if (enabled) @as(u32, 0xffffff) else 0xc0c0c4, 1));
    if (ui.focus == id) focus(canvas, item.bounds);
}
pub fn field(ui: *form.Form, canvas: Canvas, id: usize) !void {
    const item = ui.get(id);
    if (!item.visible) return;
    if (item.kind == .toggle) return toggle(ui, canvas, id);
    const r = item.bounds;
    if (item.kind == .choice) {
        try title(ui, canvas, id, .{ .x = r.x + 14, .y = r.y, .width = r.width * 0.48, .height = r.height }, false, 0xffffff);
        const selected = if (item.selected) |i| item.options.items[i].label else "Select…";
        try text(ui, canvas, selected, .{ .x = r.x + r.width * 0.5, .y = r.y, .width = r.width * 0.5 - 35, .height = r.height }, 14.666, false, false, secondary);
        canvas.draw(&.{ .{ .line = .{ .start = .{ .x = r.x + r.width - 24, .y = r.y + r.height / 2 - 2 }, .end = .{ .x = r.x + r.width - 20, .y = r.y + r.height / 2 + 2 }, .radius = 1 } }, .{ .line = .{ .start = .{ .x = r.x + r.width - 20, .y = r.y + r.height / 2 + 2 }, .end = .{ .x = r.x + r.width - 16, .y = r.y + r.height / 2 - 2 }, .radius = 1 } } }, raster.Color.rgb(secondary, 1));
        if (ui.focus == id) focus(canvas, r);
        return;
    }
    try text(ui, canvas, item.title, .{ .x = r.x + 14, .y = r.y + 5, .width = r.width - 28, .height = 22 }, 12.666, false, false, secondary);
    if (item.entry) |entry| {
        if (ui.focus == id) {
            try entry.paint(canvas.target, @intFromFloat(canvas.scale));
        } else {
            try text(ui, canvas, if (!entry.echo and entry.buffer.len > 0) "••••••••" else entry.buffer.valueZ(), .{ .x = r.x + 14, .y = r.y + 25, .width = r.width - 28, .height = r.height - 30 }, 14.666, false, false, if (item.enabled) @as(u32, 0xffffff) else secondary);
        }
    }
}
pub fn expanded(ui: *form.Form, canvas: Canvas) !void {
    const id = ui.expanded orelse return;
    const item = ui.get(id);
    const top = ui.optionTop(item);
    fill(canvas, .{ .x = item.bounds.x, .y = top - 6, .width = item.bounds.width, .height = @as(f64, @floatFromInt(item.options.items.len * 36)) + 12 }, 0x38383c, 10);
    for (item.options.items, 0..) |option, i| {
        const r = Rect{ .x = item.bounds.x + 6, .y = top + @as(f64, @floatFromInt(i * 36)), .width = item.bounds.width - 12, .height = 36 };
        if (ui.option_cursor == i) fill(canvas, r, 0x4b4b50, 6);
        try text(ui, canvas, option.label, .{ .x = r.x + 8, .y = r.y, .width = r.width - 16, .height = 36 }, 14.666, false, false, 0xffffff);
    }
}
pub fn toast(ui: *form.Form, canvas: Canvas, id: usize, frame: Frame) !void {
    const message = ui.get(id).title;
    if (message.len == 0) return;
    const r = Rect{ .x = frame.x, .y = frame.height - 62, .width = frame.content_width, .height = 40 };
    fill(canvas, r, 0x414145, 12);
    try text(ui, canvas, message, .{ .x = r.x + 12, .y = r.y, .width = r.width - 24, .height = 40 }, 14.666, false, true, 0xffffff);
}

pub const Icons = struct {
    const Icon = struct { name: [:0]const u8, size: u32, image: decode.Image };
    entries: std.ArrayList(Icon) = .empty,
    pub fn deinit(self: *Icons, a: std.mem.Allocator) void {
        self.clear(a);
        self.entries.deinit(a);
    }
    pub fn clear(self: *Icons, a: std.mem.Allocator) void {
        for (self.entries.items) |entry| decode.free(a, entry.image);
        self.entries.clearRetainingCapacity();
    }
    pub fn paint(self: *Icons, resources: *Resources, a: std.mem.Allocator, canvas: Canvas, name: [:0]const u8, x: f64, y: f64, size: u32) !void {
        const physical: u32 = @intFromFloat(@as(f64, @floatFromInt(size)) * canvas.scale);
        var image: ?decode.Image = null;
        for (self.entries.items) |entry| if (entry.size == physical and std.mem.eql(u8, name, entry.name)) {
            image = entry.image;
            break;
        };
        if (image == null) {
            const asset: ?[]const u8 = if (std.mem.eql(u8, name, "file-chooser-options-symbolic")) @embedFile("desktop-icons/file-chooser-options-symbolic.svg") else if (std.mem.eql(u8, name, "file-chooser-folder-search-symbolic")) @embedFile("desktop-icons/file-chooser-folder-search-symbolic.svg") else null;
            if (asset) |svg| {
                image = @import("desktop-decode.zig").bytes(a, svg, physical);
            } else {
                const symbolic = std.mem.endsWith(u8, name, "-symbolic");
                image = @import("desktop-icons.zig").load(resources, a, name, physical, 1, if (symbolic) @import("desktop-icons.zig").white else null);
            }
            if (image) |decoded| self.entries.append(a, .{ .name = name, .size = physical, .image = decoded }) catch |err| {
                decode.free(a, decoded);
                return err;
            };
        }
        if (image) |decoded| imaging.blit(canvas, decoded, .{ .x = x, .y = y, .width = @floatFromInt(size), .height = @floatFromInt(size) });
    }
    pub fn paintCentered(self: *Icons, resources: *Resources, a: std.mem.Allocator, canvas: Canvas, name: [:0]const u8, bounds: Rect, size: u32) void {
        const s: f64 = @floatFromInt(size);
        self.paint(resources, a, canvas, name, bounds.x + (bounds.width - s) / 2, bounds.y + (bounds.height - s) / 2, size) catch {};
    }
};
pub fn iconButton(icons: *Icons, ui: *form.Form, canvas: Canvas, id: usize, icon: [:0]const u8) !void {
    const item = ui.get(id);
    if (!item.visible) return;
    if (ui.hover == id) fill(canvas, item.bounds, 0x414145, 6);
    try icons.paint(ui.window.resources, ui.allocator, canvas, icon, item.bounds.x + (item.bounds.width - 16) / 2, item.bounds.y + (item.bounds.height - 16) / 2, 16);
    if (ui.focus == id) focus(canvas, item.bounds);
}
