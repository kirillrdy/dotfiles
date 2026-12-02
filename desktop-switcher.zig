//! Native, input-transparent Wayland presentation for the application switcher.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const decode = @import("desktop-decode.zig");
const mainloop = @import("desktop-loop.zig");
const native = @import("desktop-surface.zig");
const capture = @import("desktop-capture.zig");
const raster = @import("desktop-raster.zig");
const fonts = @import("desktop-text.zig");
const Resources = @import("desktop-resources.zig").Resources;
pub const Item = struct {
    id: [256:0]u8 = @splat(0),
    app_id: [256:0]u8 = @splat(0),
    title: [256:0]u8 = @splat(0),
    selected: bool = false,
    count: usize = 1,
};
pub const Snapshot = struct { items: [64]Item = @splat(.{}), len: usize = 0, visible: bool = false, window_selection: bool = false, output_x: c_int = 0, output_y: c_int = 0 };
/// The switcher's surfaces, assets and preview state for one loop, which
/// keeps it under `key` from the compositor's first publish.
const Switcher = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    resources: *Resources,
    connection: ?*native.Client = null,
    monitor: ?*native.Output = null,
    window: ?*native.Surface = null,
    preview_window: ?*native.Surface = null,
    displayed: Snapshot = .{},
    latest: Snapshot = .{},
    previews: Snapshot = .{},
    client: ?*capture.Client = null,
    delay: u32 = 0,
    ticker: u32 = 0,
    showing_previews: bool = false,
    icon_size: i32 = 96,
    asset_scale: u32 = 0,
    icons: [64]?decode.Image = @splat(null),
    labels: [64]?[:0]u8 = @splat(null),
    label_masks: [64]?fonts.Mask = @splat(null),
    preview_masks: [64]?fonts.Mask = @splat(null),
    preview_mask_items: Snapshot = .{},
    preview_mask_width: i32 = 0,
    preview_mask_scale: u32 = 0,
    renderer: ?fonts.Renderer = null,
    preview_width: i32 = 0,
    preview_height: i32 = 0,

    const key = "desktop-switcher";
};

// GLib's idle queue is thread safe; presentation stays on the main thread.
pub fn publish(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources, snapshot: Snapshot) void {
    const pending = a.create(Update) catch return;
    pending.* = .{ .allocator = a, .io = io, .environ = environ, .loop = loop, .resources = resources, .snapshot = snapshot };
    _ = loop.idle(pending, update);
}
/// Frees the switcher that `loop` keeps, if the compositor ever published one.
pub fn deinit(loop: *mainloop.MainLoop) void {
    const self = loop.getShared(Switcher, Switcher.key) orelse return;
    loop.setShared(Switcher.key, null) catch unreachable;
    release(self);
    self.allocator.destroy(self);
}
fn release(self: *Switcher) void {
    const a = self.allocator;
    stopPreviews(self, a);
    if (self.client) |value| value.destroy();
    self.client = null;
    if (self.connection) |value| value.destroy();
    self.connection = null;
    self.window = null;
    self.preview_window = null;
    self.monitor = null;
    clearAssets(self, a);
    if (self.renderer) |*value| value.deinit();
    self.renderer = null;
    self.displayed = .{};
    self.latest = .{};
    self.previews = .{};
}
fn clearAssets(self: *Switcher, a: std.mem.Allocator) void {
    for (&self.icons, &self.labels, &self.label_masks) |*icon, *label, *mask| {
        if (icon.*) |value| decode.free(a, value);
        if (label.*) |value| a.free(value);
        if (mask.*) |value| value.deinit(a);
        icon.* = null;
        label.* = null;
        mask.* = null;
    }
    self.asset_scale = 0;
}
fn outputAdded(_: ?*anyopaque, _: *native.Output) void {}
/// The connection's context is the switcher that created it.
fn outputRemoved(context: ?*anyopaque, output: *native.Output) void {
    const self: *Switcher = @ptrCast(@alignCast(context));
    if (self.monitor != output) return;
    stopPreviews(self, output.client.allocator);
    if (self.window) |value| value.destroy();
    if (self.preview_window) |value| value.destroy();
    self.window = null;
    self.preview_window = null;
    self.monitor = null;
}
fn outputChanged(context: ?*anyopaque, output: *native.Output) void {
    const self: *Switcher = @ptrCast(@alignCast(context));
    if (self.monitor == output and self.latest.visible) present(self, &self.latest) catch |err| std.log.warn("switcher layout: {s}", .{@errorName(err)});
}
const Update = struct { allocator: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources, snapshot: Snapshot };
fn update(pending: *Update) bool {
    defer pending.allocator.destroy(pending);
    const self = pending.loop.getShared(Switcher, Switcher.key) orelse created: {
        const created = pending.allocator.create(Switcher) catch return false;
        created.* = .{ .allocator = pending.allocator, .io = pending.io, .environ = pending.environ, .loop = pending.loop, .resources = pending.resources };
        pending.loop.setShared(Switcher.key, created) catch {
            pending.allocator.destroy(created);
            return false;
        };
        break :created created;
    };
    present(self, &pending.snapshot) catch |err| std.log.warn("switcher: {s}", .{@errorName(err)});
    return false;
}
fn present(self: *Switcher, snapshot: *const Snapshot) !void {
    const a = self.allocator;
    if (self.renderer == null) self.renderer = .{ .resources = self.resources };
    if (!snapshot.visible or snapshot.len == 0) {
        stopPreviews(self, a);
        self.latest = .{};
        if (self.window) |value| value.hide();
        return;
    }
    if (self.connection == null) {
        const value = try native.Client.create(a, self.io, self.environ, self.loop, .{ .added = &outputAdded, .removed = &outputRemoved, .changed = &outputChanged }, self);
        errdefer value.destroy();
        try value.start();
        self.connection = value;
    }
    var output: ?*native.Output = null;
    for (self.connection.?.outputs.items) |candidate| {
        if (output == null) output = candidate;
        if (snapshot.output_x >= candidate.x and snapshot.output_y >= candidate.y and @as(i64, snapshot.output_x) < @as(i64, candidate.x) + candidate.width() and @as(i64, snapshot.output_y) < @as(i64, candidate.y) + candidate.height()) {
            output = candidate;
            break;
        }
    }
    const target = output orelse return error.NoOutputs;
    const moved = self.monitor != target;
    if (moved) {
        stopPreviews(self, a);
        if (self.window) |value| value.destroy();
        if (self.preview_window) |value| value.destroy();
        self.window = null;
        self.preview_window = null;
        self.monitor = target;
    }
    const apps = applications(snapshot);
    var next_size: i32 = 22;
    for ([_]i32{ 96, 64, 48, 32, 22 }) |size| {
        next_size = size;
        if (@as(i32, @intCast(apps.len)) * (size + 43) + 14 <= target.width()) break;
    }
    var same_items = self.displayed.len == apps.len and self.icon_size == next_size and self.asset_scale == target.scale;
    if (same_items) for (self.displayed.items[0..self.displayed.len], apps.items[0..apps.len]) |old, new| {
        if (!std.mem.eql(u8, &old.app_id, &new.app_id) or !std.mem.eql(u8, &old.title, &new.title)) {
            same_items = false;
            break;
        }
    };
    self.icon_size = next_size;
    if (!same_items) loadAssets(self, a, &apps, target.scale);
    const old_selected = selected(&self.latest);
    const new_selected = selected(snapshot);
    const changed_app = moved or old_selected == null or new_selected == null or !sameApp(old_selected.?, new_selected.?);
    const leaving_windows = self.latest.window_selection and !snapshot.window_selection;
    self.displayed = apps;
    self.latest = snapshot.*;
    const width: u32 = @intCast(@as(i32, @intCast(apps.len)) * (self.icon_size + 43) + 14);
    const height: u32 = @intCast(self.icon_size + 57);
    if (self.window == null) self.window = try native.Surface.createPixels(target, .{ .namespace = "desktop-switcher", .layer = 3, .anchors = 0, .width = width, .height = height }, &draw, self);
    self.window.?.setLayout(width, height, 0, 0);
    try self.window.?.show();
    if (changed_app or leaving_windows) {
        stopPreviews(self, a);
        if (changed_app) self.delay = self.loop.timeout(500, self, reveal);
    }
    if (snapshot.window_selection) self.showing_previews = true;
    if (self.showing_previews) try showPreviews(self);
}
fn loadAssets(self: *Switcher, a: std.mem.Allocator, snapshot: *const Snapshot, scale: u32) void {
    clearAssets(self, a);
    for (snapshot.items[0..snapshot.len], 0..) |*item, i| {
        const id = std.fmt.allocPrintSentinel(a, "{s}.desktop", .{std.mem.sliceTo(&item.app_id, 0)}, 0) catch @panic("switcher desktop id");
        defer a.free(id);
        const info = @import("desktop-appinfo.zig").lookup(self.environ, a, self.resources, id);
        defer if (info) |value| value.unref();
        const name: [*:0]const u8 = if (info) |value| value.display_name.ptr else &item.title;
        self.labels[i] = a.dupeSentinel(u8, std.mem.span(name), 0) catch @panic("switcher label");
        self.label_masks[i] = makeLabel(self, a, self.labels[i].?, self.icon_size + 19, scale) catch null;
        const icon = if (info) |value| value.icon else null;
        const size = @as(u32, @intCast(self.icon_size)) * scale;
        self.icons[i] = @import("desktop-icons.zig").loadApp(self.resources, a, icon, size, null, "application-x-executable");
    }
    self.asset_scale = scale;
}
fn makeLabel(self: *Switcher, a: std.mem.Allocator, value: [:0]const u8, width: i32, scale: u32) !fonts.Mask {
    return self.renderer.?.renderLayout(a, value, .{
        .size = 11.0 * 96.0 / 72.0 * @as(f64, @floatFromInt(scale)),
        .width = @as(u32, @intCast(@max(1, width))) * scale,
        .alignment = .center,
        .ellipsize = true,
        .origin = .top,
    });
}
fn clearPreviewLabels(self: *Switcher, a: std.mem.Allocator) void {
    for (&self.preview_masks) |*mask| {
        if (mask.*) |value| value.deinit(a);
        mask.* = null;
    }
    self.preview_mask_items = .{};
    self.preview_mask_width = 0;
    self.preview_mask_scale = 0;
}
fn preparePreviewLabels(self: *Switcher, a: std.mem.Allocator, items: *const Snapshot, scale: u32) void {
    var same = self.preview_mask_items.len == items.len and self.preview_mask_width == self.preview_width + 4 and self.preview_mask_scale == scale;
    if (same) for (items.items[0..items.len], self.preview_mask_items.items[0..items.len]) |current, cached| {
        if (!std.mem.eql(u8, &current.title, &cached.title)) {
            same = false;
            break;
        }
    };
    if (same) return;
    clearPreviewLabels(self, a);
    for (items.items[0..items.len], 0..) |*item, i| self.preview_masks[i] = makeLabel(self, a, std.mem.sliceTo(&item.title, 0), self.preview_width + 4, scale) catch null;
    self.preview_mask_items = items.*;
    self.preview_mask_width = self.preview_width + 4;
    self.preview_mask_scale = scale;
}
fn panel(canvas: raster.Canvas) void {
    const width = @as(f64, @floatFromInt(canvas.target.width)) / canvas.scale;
    const height = @as(f64, @floatFromInt(canvas.target.height)) / canvas.scale;
    const rect: raster.Rect = .{ .x = 0.5, .y = 0.5, .width = width - 1, .height = height - 1 };
    canvas.draw(&.{.{ .rounded_rect = .{ .rect = rect, .radius = 28 } }}, .{ .red = 46.0 / 255.0, .green = 46.0 / 255.0, .blue = 51.0 / 255.0 });
    canvas.draw(&.{.{ .rounded_stroke = .{ .rect = rect, .radius = 28 } }}, .{ .red = 1, .green = 1, .blue = 1, .alpha = 0.02 });
}
fn highlight(canvas: raster.Canvas, x: f64, width: f64, height: f64, active: bool, windows: bool) void {
    if (!active) return;
    const color: raster.Color = if (windows) .{ .red = 65.0 / 255.0, .green = 65.0 / 255.0, .blue = 73.0 / 255.0 } else .{ .red = 1, .green = 1, .blue = 1, .alpha = 0.2 };
    canvas.draw(&.{.{ .rounded_rect = .{ .rect = .{ .x = x, .y = 13, .width = width, .height = height }, .radius = 16 } }}, color);
}
fn paintLabel(canvas: raster.Canvas, value: ?fonts.Mask, x: f64, y: f64) void {
    const mask = value orelse return;
    raster.mask(canvas.target, .{ .x = @as(i32, @intFromFloat(x * canvas.scale)) + mask.left, .y = @as(i32, @intFromFloat(y * canvas.scale)) + mask.top, .width = mask.width, .height = mask.height }, mask.pixels, .{ .red = 1, .green = 1, .blue = 1 });
}
fn arrow(canvas: raster.Canvas, x: f64, y: f64, item: Item, window_selection: bool) void {
    if (item.count < 2 and !(item.selected and window_selection)) return;
    const shade: f64 = if (item.selected) 1 else 0.8;
    canvas.draw(&.{.{ .polygon = &.{ .{ .x = x, .y = y }, .{ .x = x + 8, .y = y }, .{ .x = x + 4, .y = y + 4 } } }}, .{ .red = shade, .green = shade, .blue = shade });
}
fn draw(context: ?*anyopaque, buffer: native.Pixels) void {
    const self: *Switcher = @ptrCast(@alignCast(context));
    const scale = if (self.window) |value| value.output.scale else 1;
    const canvas: raster.Canvas = .{ .target = buffer, .scale = @floatFromInt(scale) };
    panel(canvas);
    for (self.displayed.items[0..self.displayed.len], 0..) |item, i| {
        const x: f64 = @floatFromInt(13 + i * @as(usize, @intCast(self.icon_size + 43)));
        const size: f64 = @floatFromInt(self.icon_size);
        const item_width = size + 31;
        highlight(canvas, x, item_width, item_width, item.selected, self.latest.window_selection);
        if (self.icons[i]) |icon| raster.blit(buffer, icon.view(), .{ .x = (x + (item_width - size) / 2) * canvas.scale, .y = 19 * canvas.scale, .width = size * canvas.scale, .height = size * canvas.scale }, null) catch |err| std.log.warn("switcher icon: {s}", .{@errorName(err)});
        paintLabel(canvas, self.label_masks[i], x + 6, 19 + size);
        arrow(canvas, x + (item_width - 8) / 2, 17 + item_width, item, self.latest.window_selection);
    }
}
fn stopPreviews(self: *Switcher, a: std.mem.Allocator) void {
    clearPreviewLabels(self, a);
    if (self.delay != 0) _ = self.loop.remove(self.delay);
    if (self.ticker != 0) _ = self.loop.remove(self.ticker);
    self.delay = 0;
    self.ticker = 0;
    self.showing_previews = false;
    if (self.preview_window) |value| value.hide();
    if (self.client) |value| value.visible(false);
}
fn reveal(self: *Switcher) bool {
    self.delay = 0;
    if (self.latest.visible) {
        self.showing_previews = true;
        showPreviews(self) catch |err| std.log.warn("switcher previews: {s}", .{@errorName(err)});
    }
    return false;
}
fn showPreviews(self: *Switcher) !void {
    const a = if (self.connection) |value| value.allocator else return;
    const items = previewItems(&self.latest);
    if (items.len == 0 or (items.len == 1 and !self.latest.window_selection)) {
        stopPreviews(self, a);
        return;
    }
    const output = self.monitor orelse return;
    const count: i32 = @intCast(items.len);
    const screen_width = output.width();
    const screen_height = output.height();
    self.preview_width = @min(256, @max(48, @divTrunc(screen_width - 26 - (count - 1) * 12, count) - 16));
    const app_height = self.icon_size + 57;
    const panel_y = @divTrunc(screen_height - app_height, 2) + app_height + 24;
    self.preview_height = @min(256, @max(48, screen_height - panel_y - 26 - 16 - 6 - 19));
    preparePreviewLabels(self, a, &items, output.scale);
    self.previews = items;
    var active_index: i32 = 0;
    for (self.displayed.items[0..self.displayed.len], 0..) |item, i| if (item.selected) {
        active_index = @intCast(i);
        break;
    };
    const panel_width = count * (self.preview_width + 16) + (count - 1) * 12 + 26;
    const panel_height = self.preview_height + 26 + 16 + 6 + 19;
    const app_width = @as(i32, @intCast(self.displayed.len)) * (self.icon_size + 43) + 14;
    const x = @divTrunc(screen_width - app_width, 2) + 13 + active_index * (self.icon_size + 43) + @divTrunc(self.icon_size + 31, 2) - @divTrunc(panel_width, 2);
    if (self.preview_window == null) self.preview_window = try native.Surface.createPixels(output, .{ .namespace = "desktop-switcher-windows", .layer = 3, .anchors = native.top | native.left, .width = @intCast(panel_width), .height = @intCast(panel_height) }, &drawPreviews, self);
    self.preview_window.?.setLayout(@intCast(panel_width), @intCast(panel_height), @max(0, @min(panel_y, screen_height - panel_height)), @max(0, @min(x, screen_width - panel_width)));
    try self.preview_window.?.show();
    if (self.client == null) self.client = capture.Client.create(a, self.io, self.environ, self.loop, self.resources, self, &captureChanged) catch null;
    if (self.client) |value| {
        value.refresh();
        value.visible(true);
        value.tick();
        if (self.ticker == 0) self.ticker = self.loop.timeout(100, self, captureTick);
    }
}
fn captureChanged(context: ?*anyopaque) void {
    const self: *Switcher = @ptrCast(@alignCast(context));
    if (self.preview_window) |value| value.redraw();
}
fn captureTick(self: *Switcher) bool {
    if (self.client) |value| value.tick();
    return true;
}
fn drawPreviews(context: ?*anyopaque, buffer: native.Pixels) void {
    const self: *Switcher = @ptrCast(@alignCast(context));
    const scale = if (self.preview_window) |value| value.output.scale else 1;
    const canvas: raster.Canvas = .{ .target = buffer, .scale = @floatFromInt(scale) };
    panel(canvas);
    for (self.previews.items[0..self.previews.len], 0..) |item, i| {
        const x: f64 = @floatFromInt(13 + i * @as(usize, @intCast(self.preview_width + 28)));
        highlight(canvas, x, @floatFromInt(self.preview_width + 16), @floatFromInt(self.preview_height + 41), self.latest.window_selection and item.selected, false);
        paintLabel(canvas, self.preview_masks[i], x + 6, @floatFromInt(23 + self.preview_height));
        const value = self.client orelse continue;
        for (value.windows.items) |view| {
            if (view.id == null or !std.mem.eql(u8, std.mem.span(view.id), std.mem.sliceTo(&item.id, 0))) continue;
            const image = view.image orelse break;
            const iw = image.width;
            const ih = image.height;
            const source = image.view();
            const ratio = @min(@as(f64, @floatFromInt(self.preview_width)) / @as(f64, @floatFromInt(iw)), @as(f64, @floatFromInt(self.preview_height)) / @as(f64, @floatFromInt(ih)));
            const w = @as(f64, @floatFromInt(iw)) * ratio;
            const h = @as(f64, @floatFromInt(ih)) * ratio;
            const pw: f64 = @floatFromInt(self.preview_width + 4);
            const ph: f64 = @floatFromInt(self.preview_height + 4);
            raster.blit(buffer, source, .{ .x = (x + 6 + (pw - w) / 2) * canvas.scale, .y = (19 + (ph - h) / 2) * canvas.scale, .width = w * canvas.scale, .height = h * canvas.scale }, .{ .x = @intFromFloat((x + 6) * canvas.scale), .y = @intFromFloat(19 * canvas.scale), .width = @intFromFloat(pw * canvas.scale), .height = @intFromFloat(ph * canvas.scale) }) catch |err| std.log.warn("switcher preview: {s}", .{@errorName(err)});
            break;
        }
    }
}
fn sameApp(left: *const Item, right: *const Item) bool {
    if (left.app_id[0] != 0) return std.mem.eql(u8, std.mem.sliceTo(&left.app_id, 0), std.mem.sliceTo(&right.app_id, 0));
    return left.id[0] != 0 and std.mem.eql(u8, &left.id, &right.id);
}
fn selected(snapshot: *const Snapshot) ?*const Item {
    for (snapshot.items[0..snapshot.len]) |*item| if (item.selected) return item;
    return null;
}
fn applications(snapshot: *const Snapshot) Snapshot {
    var result: Snapshot = .{ .visible = snapshot.visible, .window_selection = snapshot.window_selection };
    for (snapshot.items[0..snapshot.len]) |item| {
        var found = false;
        for (result.items[0..result.len]) |*app| if (sameApp(app, &item)) {
            app.count += 1;
            app.selected = app.selected or item.selected;
            found = true;
            break;
        };
        if (!found) {
            result.items[result.len] = item;
            result.items[result.len].count = 1;
            result.len += 1;
        }
    }
    return result;
}
fn previewItems(snapshot: *const Snapshot) Snapshot {
    var result: Snapshot = .{ .visible = snapshot.visible, .window_selection = snapshot.window_selection };
    const active = selected(snapshot) orelse return result;
    for (snapshot.items[0..snapshot.len]) |*item| if (item == active or sameApp(item, active)) {
        result.items[result.len] = item.*;
        result.len += 1;
    };
    return result;
}
test "application grouping counts windows without merging missing app IDs" {
    var snapshot: Snapshot = .{ .len = 4, .visible = true };
    @memcpy(snapshot.items[0].app_id[0..7], "Browser");
    @memcpy(snapshot.items[1].app_id[0..7], "Browser");
    snapshot.items[1].selected = true;
    const grouped = applications(&snapshot);
    try std.testing.expectEqual(@as(usize, 3), grouped.len);
    try std.testing.expectEqual(@as(usize, 2), grouped.items[0].count);
    try std.testing.expect(grouped.items[0].selected);
    const windows = previewItems(&snapshot);
    try std.testing.expectEqual(@as(usize, 2), windows.len);
    try std.testing.expect(!windows.items[0].selected and windows.items[1].selected);
}

test "integration: native switcher preserves its role and icons across selection changes" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const probe = @import("tests/desktop-surface-capture.zig");
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    var switcher: Switcher = .{ .allocator = std.testing.allocator, .io = std.testing.io, .environ = environ, .loop = loop, .resources = &resources };
    defer release(&switcher);
    var snapshot: Snapshot = .{ .len = 3, .visible = true };
    @memcpy(snapshot.items[0].title[0..5], "First");
    @memcpy(snapshot.items[1].title[0..6], "Second");
    @memcpy(snapshot.items[1].app_id[0..7], "Browser");
    @memcpy(snapshot.items[2].app_id[0..7], "Browser");
    snapshot.items[0].selected = true;
    try present(&switcher, &snapshot);
    probe.pump(loop);
    const original_window = switcher.window.?;
    const original_role = original_window.role;
    const original_proxy = original_window.proxy;
    const original_icon = if (switcher.icons[0]) |icon| icon.pixels.ptr else null;
    const original_label = switcher.labels[0].?.ptr;
    const original_mask = switcher.label_masks[0].?.pixels.ptr;
    try std.testing.expect(original_icon != null);
    try std.testing.expectEqual(@as(usize, 0), switcher.connection.?.seats.items.len);
    try std.testing.expectEqual(@as(u32, 292), original_window.width);
    try std.testing.expectEqual(@as(u32, 153), original_window.height);
    snapshot.items[0].selected = false;
    snapshot.items[1].selected = true;
    try present(&switcher, &snapshot);
    probe.pump(loop);
    try std.testing.expectEqual(original_window, switcher.window.?);
    try std.testing.expectEqual(original_role, switcher.window.?.role);
    try std.testing.expectEqual(original_proxy, switcher.window.?.proxy);
    try std.testing.expectEqual(original_icon, if (switcher.icons[0]) |icon| icon.pixels.ptr else null);
    try std.testing.expectEqual(original_label, switcher.labels[0].?.ptr);
    try std.testing.expectEqual(original_mask, switcher.label_masks[0].?.pixels.ptr);
    try std.testing.expect(!switcher.displayed.items[0].selected and switcher.displayed.items[1].selected);
    // Confirm the native layer is visible on the composed desktop.
    const frame = try probe.capture(environ);
    defer frame.deinit();
    const x = (frame.width - switcher.window.?.width) / 2;
    const y = (frame.height - switcher.window.?.height) / 2;
    try std.testing.expectEqual(@as(u32, 0x2e2e33), frame.pixel(x + 145, y + 10));

    snapshot.window_selection = true;
    try present(&switcher, &snapshot);
    probe.pump(loop);
    try std.testing.expect(switcher.showing_previews and switcher.preview_window.?.configured);
    try std.testing.expectEqual(@as(usize, 2), switcher.previews.len);
    const preview_role = switcher.preview_window.?.role;
    snapshot.items[1].selected = false;
    snapshot.items[2].selected = true;
    try present(&switcher, &snapshot);
    probe.pump(loop);
    try std.testing.expectEqual(preview_role, switcher.preview_window.?.role);
    try std.testing.expect(!switcher.previews.items[0].selected and switcher.previews.items[1].selected);
    try std.testing.expectEqual(original_proxy, switcher.window.?.proxy);
    const output_name = std.mem.sliceTo(&switcher.monitor.?.label, 0);
    const scale = struct {
        fn set(name: []const u8, value: []const u8) !void {
            var child = try std.process.spawn(std.testing.io, .{ .argv = &.{ "wlr-randr", "--output", name, "--scale", value }, .stdin = .ignore, .stdout = .ignore, .stderr = .inherit });
            if (!(try child.wait(std.testing.io)).success()) return error.OutputScaleFailed;
        }
    }.set;
    defer scale(output_name, "1") catch {};
    try scale(output_name, "2");
    probe.pump(loop);
    try std.testing.expectEqual(@as(u32, 2), switcher.asset_scale);
    try std.testing.expectEqual(original_proxy, switcher.window.?.proxy);
    try std.testing.expect(switcher.window.?.buffers[0].?.width == switcher.window.?.width * 2 or (switcher.window.?.buffers[1] != null and switcher.window.?.buffers[1].?.width == switcher.window.?.width * 2));
    try scale(output_name, "1");
    probe.pump(loop);
    try std.testing.expectEqual(@as(u32, 1), switcher.asset_scale);
    const restored_icon = if (switcher.icons[0]) |icon| icon.pixels.ptr else null;
    try present(&switcher, &.{});
    try std.testing.expect(switcher.window.?.role == null and switcher.preview_window.?.role == null);
    try std.testing.expectEqual(@as(u32, 0), switcher.ticker);
    try present(&switcher, &snapshot);
    probe.pump(loop);
    try std.testing.expectEqual(original_window, switcher.window.?);
    try std.testing.expectEqual(restored_icon, if (switcher.icons[0]) |icon| icon.pixels.ptr else null);
}

test "Zig switcher panels retain transparent corners and group indicators" {
    var pixels: [292 * 153]u32 = @splat(0);
    const canvas: raster.Canvas = .{ .target = .{ .pixels = &pixels, .width = 292, .height = 153 }, .scale = 1 };
    panel(canvas);
    for ([_]usize{ 0, 291, 152 * 292, 153 * 292 - 1 }) |offset| try std.testing.expectEqual(@as(u32, 0), pixels[offset] >> 24);
    try std.testing.expectEqual(@as(u32, 0xff2e2e33), pixels[76 * 292 + 146]);
    @memset(&pixels, 0);
    arrow(canvas, 0, 0, .{ .count = 1 }, false);
    arrow(canvas, 10, 0, .{ .count = 2 }, false);
    try std.testing.expectEqual(@as(u32, 0), pixels[292 + 4] >> 24);
    try std.testing.expectEqual(@as(u32, 255), pixels[292 + 14] >> 24);
}

test "window preview rendering fits the captured image without stretching" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const green: [64 * 32]u32 = @splat(0xff00ff00);
    const image = try capture.Image.thumbnail(std.testing.allocator, .{ .pixels = std.mem.sliceAsBytes(&green), .width = 64, .height = 32, .stride = 64 * 4, .format = .argb });
    defer image.deinit(std.testing.allocator);
    var source: capture.Window = .{ .client = undefined, .handle = undefined, .id = @constCast("test-window"), .image = image };
    var sources = [_]*capture.Window{&source};
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    var switcher: Switcher = .{ .allocator = std.testing.allocator, .io = std.testing.io, .environ = environ, .loop = loop, .resources = &resources };
    var fake: capture.Client = .{ .allocator = std.testing.allocator, .io = std.testing.io, .environ = environ, .loop = loop, .resources = &resources, .connection = undefined, .registry = undefined, .context = &switcher, .changed = &captureChanged };
    fake.windows.items = &sources;
    fake.windows.capacity = 1;
    switcher.client = &fake;
    switcher.previews = .{ .len = 1 };
    @memcpy(switcher.previews.items[0].id[0..11], "test-window");
    @memcpy(switcher.previews.items[0].title[0..12], "Preview 🌍");
    switcher.preview_width = 128;
    switcher.preview_height = 128;
    var pixels: [170 * 195]u32 = @splat(0);
    switcher.renderer = .{ .resources = &resources };
    defer {
        switcher.renderer.?.deinit();
        switcher.renderer = null;
    }
    preparePreviewLabels(&switcher, std.testing.allocator, &switcher.previews, 1);
    defer clearPreviewLabels(&switcher, std.testing.allocator);
    try std.testing.expect(switcher.preview_masks[0] != null);
    drawPreviews(&switcher, .{ .pixels = &pixels, .width = 170, .height = 195 });
    try std.testing.expectEqual(@as(u32, 0xff00ff00), pixels[85 * 170 + 85]);
    try std.testing.expectEqual(@as(u32, 0xff2e2e33), pixels[25 * 170 + 85]);
    try std.testing.expectEqual(@as(u32, 0xff2e2e33), pixels[135 * 170 + 85]);
}
