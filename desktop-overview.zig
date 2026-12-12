//! Activities: live window previews, workspace navigation, search and app grid.
const wire = @import("desktop-surface.zig");
const std = @import("std");
const decode = @import("desktop-decode.zig");
const Image = decode.Image;
const apps = @import("desktop-apps.zig");
const appinfo = @import("desktop-appinfo.zig");
const icons = @import("desktop-icons.zig");
const native_dash = @import("desktop-dash-view.zig");
const raster = @import("desktop-raster.zig");
const text = @import("desktop-text.zig");
const view = @import("desktop-overview-view.zig");
const keyboard = @import("desktop-keyboard.zig");
const mainloop = @import("desktop-loop");
const Resources = @import("desktop-resources.zig").Resources;
const Desk = @import("desktop-compositor.zig").Desk;
const Rect = struct { x: f64 = 0, y: f64 = 0, w: f64 = 1, h: f64 = 1 };
const Part = enum { search, grid, stage, strip, dash, tooltip };
const Pointer = struct { x: f64, y: f64, button: u32 = 1 };
const WindowPaint = struct {
    window: *Window,
    rect: Rect,
    hovered: bool,

    fn below(_: void, left: WindowPaint, right: WindowPaint) bool {
        if (left.hovered != right.hovered) return !left.hovered;
        return left.window.stacking < right.window.stacking;
    }
};
const Overview = struct {
    allocator: std.mem.Allocator,
    resources: *Resources,
    launcher: apps.Launcher,
    client: ?*Windows = null,
    native: *wire.Client,
    listener: wire.Listener = undefined,
    surface: ?*wire.Surface,
    background: ?*wire.Surface = null,
    painting_background: bool = false,
    strip: apps.Region = .{ .y = 100, .width = 1728, .height = 64 },
    stage: apps.Region = .{ .y = 172, .width = 1728, .height = 775 },
    search: apps.Region = .{ .y = 44, .width = 370, .height = 37 },
    grid: apps.Region = .{ .y = 286, .width = 1728, .height = 661 },
    dash: apps.Region = .{ .width = 0, .height = 0 },
    tooltip: apps.Region = .{ .width = 0, .height = 0 },
    tooltip_visible: bool = false,
    focus_part: Part = .stage,
    pointer_part: ?Part = null,
    pressed_part: ?Part = null,
    modifiers: u32 = 0,
    painting: bool = false,
    animating: bool = false,
    repaint_source: u32 = 0,
    dash_view: native_dash.View,
    tooltip_timer: u32 = 0,
    wallpaper: ?Image,
    timer: u32 = 0,
    tick_count: u32 = 0,
    apps_mode: bool = false,
    selected: usize = 0,
    window_paints: std.ArrayList(WindowPaint) = .empty,
    /// The compositor in this process, which draws the live window previews.
    desk: *Desk,
    /// Previews for the frame being painted, handed to the desk with it.
    previews: std.ArrayList(@import("desktop-compositor.zig").Preview) = .empty,
    picker_layout: picker.Layout = .{},
    caption_mask: ?text.Mask = null,
    caption_title: ?[]u8 = null,
    caption_width: u32 = 0,
    caption_scale: u32 = 0,
    hover: ?usize = null,
    close_hover: bool = false,
    close_pressed: bool = false,
    drag: ?*Window = null,
    drag_x: f64 = 0,
    drag_y: f64 = 0,
    dragging: bool = false,
    transition: animation.Transition = .{},
    activation_time: i64 = 0,
    progress: f64 = 0,
    dash_hash: u64 = 0,
    workspace_from: f64 = 0,
    workspace_target: u32 = 0,
    workspace_started: i64 = 0,
    workspace_rect: Rect = .{},
    monitor: raster.IntRect = .{ .x = 0, .y = 0, .width = 1728, .height = 1080 },

    fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, path: []const u8) *Overview {
        const self = allocator.create(Overview) catch @panic("out of memory");
        const native = wire.Client.acquire(allocator, io, environ, loop) catch @panic("native overview connection");
        if (native.outputs.items.len == 0) @panic("overview needs an output");
        const wallpaper = decode.file(allocator, io, path, null);
        self.* = .{ .allocator = allocator, .resources = resources, .dash_view = .{ .allocator = allocator, .resources = resources, .renderer = .{ .resources = resources } }, .launcher = apps.Launcher.init(allocator, io, environ, loop, resources), .native = native, .surface = null, .wallpaper = wallpaper, .desk = loop.getShared(Desk, Desk.key).? };
        self.surface = self.createSurface(native.outputs.items[0]) catch @panic("native overview surface");
        self.background = self.createBackground(native.outputs.items[0]) catch @panic("overview background");
        self.launcher.bind();
        self.launcher.search_input.?.client = native;
        self.launcher.owner = self;
        self.launcher.redraw_fn = &redraw;
        self.launcher.hidden_fn = &hidden;
        self.launcher.hide_requested_fn = &hideRequested;
        self.launcher.on_search = &searchChanged;
        self.launcher.activate_running_fn = &activateRunning;
        self.launcher.search_context = self;
        self.launcher.overview_search = true;
        self.client = Windows.create(allocator, environ, self.desk, resources, self, &changed) catch @panic("out of memory");
        self.listener = .{ .callbacks = .{ .added = &outputAdded, .removed = &outputRemoved }, .data = self };
        native.subscribe(&self.listener) catch @panic("overview outputs");
        return self;
    }
    fn destroy(self: *Overview) void {
        if (self.repaint_source != 0) _ = self.native.loop.remove(self.repaint_source);
        self.repaint_source = 0;
        if (self.timer != 0) _ = self.native.loop.remove(self.timer);
        self.timer = 0;
        if (self.client) |client| client.destroy();
        self.client = null;
        self.hideTooltip();
        self.native.unsubscribe(&self.listener);
        self.launcher.deinit();
        if (self.surface) |surface| surface.destroy();
        if (self.background) |surface| surface.destroy();
        self.native.release();
        self.dash_view.deinit();
        self.window_paints.deinit(self.allocator);
        self.previews.deinit(self.allocator);
        self.picker_layout.deinit(self.allocator);
        self.clearCaption();
        if (self.wallpaper) |image| image.deinit(self.allocator);
        self.allocator.destroy(self);
    }
    fn clearCaption(self: *Overview) void {
        if (self.caption_mask) |mask| mask.deinit(self.allocator);
        self.caption_mask = null;
        if (self.caption_title) |title| self.allocator.free(title);
        self.caption_title = null;
        self.caption_width = 0;
        self.caption_scale = 0;
    }
    fn prepareCaption(self: *Overview, value: []const u8, max_width: u32, scale: u32) ?view.Caption {
        if (value.len == 0) return null;
        if (self.caption_mask != null and self.caption_width == max_width and self.caption_scale == scale and std.mem.eql(u8, self.caption_title orelse "", value)) {
            return .{ .mask = self.caption_mask.?, .scale = scale };
        }
        self.clearCaption();
        const copy = self.allocator.dupe(u8, value) catch return null;
        const factor: f64 = @floatFromInt(@max(1, scale));
        var mask = self.launcher.renderer.renderLayout(self.allocator, copy, .{
            .font = "Adwaita Sans Bold",
            .size = 14.6666666667 * factor,
            .dpi = 96 * factor,
            .line_height = 19 * scale,
            .origin = .top,
        }) catch {
            self.allocator.free(copy);
            return null;
        };
        if (mask.logical_width > max_width * scale) {
            mask.deinit(self.allocator);
            mask = self.launcher.renderer.renderLayout(self.allocator, copy, .{
                .font = "Adwaita Sans Bold",
                .size = 14.6666666667 * factor,
                .dpi = 96 * factor,
                .line_height = 19 * scale,
                .width = max_width * scale,
                .lines = 1,
                .ellipsize = true,
                .origin = .top,
            }) catch {
                self.allocator.free(copy);
                return null;
            };
        }
        self.caption_title = copy;
        self.caption_mask = mask;
        self.caption_width = max_width;
        self.caption_scale = scale;
        return .{ .mask = mask, .scale = scale };
    }
    fn present(self: *Overview) void {
        if (self.surface == null) return;
        if (self.launcher.visible_window) {
            if (!self.transition.shown) {
                self.transition.setShown(true, std.Io.Clock.awake.now(self.native.io).toMicroseconds());
                self.focusPart(.stage);
                self.redrawSelf();
            }
            return;
        }
        if (self.timer == 0) self.timer = self.native.loop.timeout(33, self, tick);
        const output = self.surface.?.output;
        self.monitor = .{ .x = output.x, .y = output.y, .width = output.width(), .height = output.height() };
        self.apps_mode = false;
        self.selected = 0;
        self.hover = null;
        self.close_hover = false;
        self.close_pressed = false;
        self.launcher.reload() catch |err| std.log.err("loading applications: {s}", .{@errorName(err)});
        self.launcher.setSearch("") catch {};
        if (self.client) |client| {
            client.refresh();
            var top: ?usize = null;
            for (client.windows.items, 0..) |window, index| {
                if (window.workspace != client.current) continue;
                if (top == null or window.stacking > client.windows.items[top.?].stacking) top = index;
            }
            self.selected = top orelse 0;
        }
        self.transition.setShown(true, std.Io.Clock.awake.now(self.native.io).toMicroseconds());
        self.activation_time = std.Io.Clock.awake.now(self.native.io).toMicroseconds();
        self.rebuildDash();
        self.launcher.visible_window = true;
        self.updateMode();
        self.focusPart(.stage);
        if (self.background) |background| {
            background.output = self.surface.?.output;
            background.show() catch |err| std.log.err("overview background: {s}", .{@errorName(err)});
        }
        self.surface.?.show() catch |err| std.log.err("overview: {s}", .{@errorName(err)});
    }
    fn updateMode(self: *Overview) void {
        self.dash_view.apps_mode = self.apps_mode;
        if (self.surface) |surface| self.layoutRegions(surface.width, surface.height);
        self.redrawSelf();
    }
    fn rebuildDash(self: *Overview) void {
        self.hideTooltip();
        self.dash_view.clear();
        // The dash lists running applications, one entry per app id.
        if (self.client) |client| for (client.windows.items, 0..) |window, i| {
            const duplicate = for (client.windows.items[0..i]) |previous| {
                if (std.mem.eql(u8, previous.app_id, window.app_id)) break true;
            } else false;
            if (!duplicate) self.appendDash(window);
        };
        self.dash_view.add("Show Applications", null, null, null) catch @panic("out of memory");
        self.dash_view.items.items[self.dash_view.items.items.len - 1].show_apps = true;
        self.dash_view.relayout(@intCast(@max(1, self.monitor.width)), @intCast(@max(1, self.monitor.height)));
        self.redrawSelf();
    }
    fn appendDash(self: *Overview, window: *Window) void {
        var app: ?*appinfo.App = null;
        for (self.launcher.entries.items) |candidate| if (candidate.info.id.len > 0 and matchesApp(window.app_id, candidate.info.id)) {
            app = candidate.info;
            break;
        };
        const title: []const u8 = if (app) |application| application.display_name else window.title;
        self.dash_view.add(title, app, window.id, window.icon) catch @panic("out of memory");
    }
    fn hideTooltip(self: *Overview) void {
        if (self.tooltip_timer != 0) _ = self.native.loop.remove(self.tooltip_timer);
        self.tooltip_timer = 0;
        self.tooltip_visible = false;
    }
    fn showTooltip(self: *Overview) bool {
        self.tooltip_timer = 0;
        const index = self.dash_view.hover orelse if (self.dash_view.keyboard_focus) self.dash_view.focus else return false;
        if (index >= self.dash_view.items.items.len) return false;
        const scale = self.surface.?.output.scale;
        self.dash_view.prepareTooltip(index, scale) catch return false;
        const mask = self.dash_view.tooltip_mask.?;
        const width = @divTrunc(mask.logical_width, scale) + 26;
        const height = @divTrunc(mask.logical_height, scale) + 14;
        const rect = self.dash_view.layout.item(index);
        const stage_width: f64 = @floatFromInt(self.surface.?.width);
        const left = (stage_width - @as(f64, @floatFromInt(self.dash_view.layout.width))) / 2 + rect.x + rect.width / 2 - @as(f64, @floatFromInt(width)) / 2;
        self.tooltip = .{ .x = std.math.clamp(left, 8, @max(8, stage_width - @as(f64, @floatFromInt(width)) - 8)), .y = @as(f64, @floatFromInt(self.surface.?.height)) - @as(f64, @floatFromInt(self.dash_view.layout.height + 8 + height)), .width = width, .height = height };
        self.tooltip_visible = true;
        self.redrawSelf();
        return false;
    }
    fn dashPress(self: *Overview, event: Pointer) void {
        if (event.button != 1) return;
        self.hideTooltip();
        self.focusPart(.dash);
        self.dash_view.keyboard_focus = false;
        self.dash_view.pressed = self.dash_view.layout.hit(event.x, event.y);
        self.redrawSelf();
    }
    fn dashRelease(self: *Overview, event: Pointer) void {
        if (event.button != 1) return;
        const pressed = self.dash_view.pressed;
        self.dash_view.pressed = null;
        if (pressed) |index| if (self.dash_view.layout.hit(event.x, event.y) == index) self.activateDash(index);
        self.redrawSelf();
    }

    fn hoverDash(self: *Overview, x: f64, y: f64) void {
        const index = self.dash_view.layout.hit(x, y);
        if (index != self.dash_view.hover) {
            self.hideTooltip();
            self.dash_view.hover = index;
            if (index != null) self.tooltip_timer = self.native.loop.timeout(300, self, showTooltip);
            self.redrawSelf();
        }
    }
    fn dashLeave(self: *Overview) void {
        self.hideTooltip();
        self.dash_view.hover = null;
        if (self.dash_view.keyboard_focus) self.tooltip_timer = self.native.loop.timeout(300, self, showTooltip);
        self.redrawSelf();
    }

    fn changed(data: ?*anyopaque) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        defer self.redrawSelf();
        if (self.client) |client| {
            if (client.current != self.workspace_target) {
                self.workspace_from = self.workspacePosition();
                self.workspace_target = client.current;
                self.workspace_started = std.Io.Clock.awake.now(self.native.io).toMicroseconds();
            }
            if (self.drag) |drag| {
                var found = false;
                for (client.windows.items) |window| if (window == drag) {
                    found = true;
                    break;
                };
                if (!found) {
                    self.drag = null;
                    self.dragging = false;
                }
            }
            if (self.selected >= client.windows.items.len or (client.windows.items[self.selected].workspace != client.current)) {
                self.selected = 0;
                for (client.windows.items, 0..) |window, i| if (window.workspace == client.current) {
                    self.selected = i;
                    break;
                };
            }
            var hash = std.hash.Wyhash.init(0);
            for (client.windows.items) |window| {
                hash.update(window.id);
                hash.update(window.app_id);
            }
            const value = hash.final();
            if (value != self.dash_hash) {
                self.dash_hash = value;
                self.rebuildDash();
            }
        }
    }
    fn tick(self: *Overview) bool {
        if (!self.launcher.visible_window) return true;
        if (self.previewsPaused(std.Io.Clock.awake.now(self.native.io).toMicroseconds())) return true;
        self.tick_count +%= 1;
        if (self.tick_count % 8 == 0) if (self.client) |client| client.refresh();
        return true;
    }
    fn previewsPaused(self: *Overview, now: i64) bool {
        return self.transition.active(now) or !self.transition.shown or now - self.workspace_started < 250000;
    }
    fn hideRequested(data: ?*anyopaque) bool {
        const self: *Overview = @ptrCast(@alignCast(data));
        // App-grid/search transitions are separate from the window picker.
        if (self.apps_mode or self.launcher.searchText().len != 0 or self.surface == null or self.surface.?.role == null) return false;
        const now = std.Io.Clock.awake.now(self.native.io).toMicroseconds();
        if (!self.transition.shown) return self.transition.active(now);
        if (self.transition.value(now) == 0) return false;
        self.transition.setShown(false, now);
        self.hideTooltip();
        self.hover = null;
        self.close_hover = false;
        self.close_pressed = false;
        self.drag = null;
        self.dragging = false;
        self.launcher.search_input.?.focus(false);
        self.redrawSelf();
        return true;
    }
    fn hidden(data: ?*anyopaque) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        self.transition.setShown(false, std.Io.Clock.awake.now(self.native.io).toMicroseconds());
        self.transition.finish();
        self.hideTooltip();
        self.dash_view.hover = null;
        self.dash_view.pressed = null;
        self.dash_view.keyboard_focus = false;
        if (self.timer != 0) _ = self.native.loop.remove(self.timer);
        self.timer = 0;
        if (self.repaint_source != 0) _ = self.native.loop.remove(self.repaint_source);
        self.repaint_source = 0;
        self.desk.clearPreviews(.overview);
        if (self.surface) |surface| surface.hide();
        if (self.background) |background| background.hide();
    }
    fn searchChanged(data: ?*anyopaque) void {
        @as(*Overview, @ptrCast(@alignCast(data))).updateMode();
    }
    fn escape(self: *Overview) void {
        if (self.launcher.searchText().len != 0) self.launcher.setSearch("") catch {} else if (self.apps_mode) {
            self.apps_mode = false;
            self.updateMode();
        } else self.launcher.hide();
        if (!self.apps_mode and self.launcher.visible_window) self.focusPart(.stage);
    }
    fn toggleApps(self: *Overview) void {
        self.apps_mode = !self.apps_mode;
        self.launcher.setSearch("") catch {};
        self.updateMode();
        if (self.apps_mode) {
            self.focusPart(.grid);
        } else self.focusPart(.stage);
    }
    /// Raise the most recently used window of a running app, if any.
    fn activateRunning(data: ?*anyopaque, app: *appinfo.App) bool {
        const self: *Overview = @ptrCast(@alignCast(data));
        const client = self.client orelse return false;
        if (app.id.len == 0) return false;
        var best: ?*Window = null;
        for (client.windows.items) |window| if (matchesApp(window.app_id, app.id)) {
            if (best == null or window.stacking > best.?.stacking) best = window;
        };
        client.activate(best orelse return false);
        return true;
    }
    fn activateDash(self: *Overview, index: usize) void {
        if (index >= self.dash_view.items.items.len) return;
        self.hideTooltip();
        const item = self.dash_view.items.items[index];
        if (item.show_apps) {
            self.toggleApps();
            return;
        }
        if (item.window_id) |id| if (self.client) |client| for (client.windows.items) |window| if (std.mem.eql(u8, window.id, id)) {
            client.activate(window);
            self.launcher.hide();
            return;
        };
        if (item.app) |app| _ = self.launcher.launch(app);
    }
    fn key(self: *Overview, event: *apps.KeyEvent) bool {
        if (event.keyval == keyboard.keys.Escape) {
            self.escape();
            return true;
        }
        const dash_focused = self.focus_part == .dash;
        const window_mode = !self.apps_mode and self.launcher.searchText().len == 0;
        if (event.keyval == 0xff09 or event.keyval == 0xfe20) {
            const backwards = event.keyval == 0xfe20 or event.state & keyboard.shift != 0;
            const search_focused = self.focus_part == .search;
            if ((search_focused and backwards) or (!search_focused and !dash_focused and !backwards)) {
                self.hideTooltip();
                self.focusPart(.dash);
                self.dash_view.keyboard_focus = true;
            } else if ((dash_focused and backwards) or (search_focused and !backwards)) {
                if (window_mode) self.focusPart(.stage) else self.focusPart(.grid);
            } else self.focusPart(.search);
            if (self.focus_part == .dash) {
                self.hideTooltip();
                self.tooltip_timer = self.native.loop.timeout(300, self, showTooltip);
            }
            self.redrawSelf();
            return true;
        }
        if (dash_focused) {
            switch (event.keyval) {
                keyboard.keys.Left, keyboard.keys.Right => self.dash_view.navigate(if (event.keyval == keyboard.keys.Left) -1 else 1),
                0xff50 => {
                    self.dash_view.focus = 0;
                    self.dash_view.keyboard_focus = true;
                },
                0xff57 => {
                    self.dash_view.focus = self.dash_view.items.items.len -| 1;
                    self.dash_view.keyboard_focus = true;
                },
                keyboard.keys.Return, keyboard.keys.KP_Enter, 0x20 => self.activateDash(self.dash_view.focus),
                keyboard.keys.Up => {
                    if (window_mode) self.focusPart(.stage) else self.focusPart(.grid);
                },
                else => return apps.keyPress(&self.launcher, event),
            }
            self.hideTooltip();
            if (self.dash_view.keyboard_focus and self.focus_part == .dash)
                self.tooltip_timer = self.native.loop.timeout(300, self, showTooltip);
            self.redrawSelf();
            return true;
        }
        if ((window_mode and (event.keyval == keyboard.keys.Page_Up or event.keyval == keyboard.keys.Page_Down)) or (event.state & keyboard.control != 0 and (event.keyval == keyboard.keys.Left or event.keyval == keyboard.keys.Right))) {
            const direction: i32 = if (event.keyval == keyboard.keys.Page_Up or event.keyval == keyboard.keys.Left) -1 else 1;
            if (event.state & keyboard.shift != 0) {
                if (self.client) |client| {
                    const target = @as(i64, client.current) + direction;
                    if (self.selected < client.windows.items.len and target >= 0 and target < client.count) client.move(client.windows.items[self.selected], @intCast(target));
                }
            } else self.stepWorkspace(direction);
            return true;
        }
        if (!self.apps_mode and self.launcher.searchText().len == 0) {
            if (event.keyval == keyboard.keys.Return or event.keyval == keyboard.keys.KP_Enter) {
                if (self.client) |client| if (self.selected < client.windows.items.len and (client.windows.items[self.selected].workspace == client.current)) {
                    client.activate(client.windows.items[self.selected]);
                    self.launcher.hide();
                };
                return true;
            }
            const direction: i32 = if (event.keyval == keyboard.keys.Left or event.keyval == keyboard.keys.Up) -1 else if (event.keyval == keyboard.keys.Right or event.keyval == keyboard.keys.Down) 1 else 0;
            if (direction != 0) {
                self.selectNext(direction);
                return true;
            }
        }
        return self.launcherKey(event);
    }
    fn keyRelease(self: *Overview, event: *apps.KeyEvent) bool {
        if (event.keyval == keyboard.keys.Super_L or event.keyval == keyboard.keys.Super_R) {
            if (self.transition.shown) self.launcher.hide() else self.present();
            return true;
        }
        return false;
    }
    fn selectNext(self: *Overview, direction: i32) void {
        const client = self.client orelse return;
        const count = client.windows.items.len;
        if (count == 0) return;
        var index = @min(self.selected, count - 1);
        for (0..count) |_| {
            index = if (direction > 0) (index + 1) % count else (index + count - 1) % count;
            const window = client.windows.items[index];
            if (window.workspace == client.current) {
                self.selected = index;
                self.hover = index;
                self.close_hover = false;
                self.close_pressed = false;
                break;
            }
        }
        self.redrawSelf();
    }
    fn stepWorkspace(self: *Overview, direction: i32) void {
        const client = self.client orelse return;
        const index = @as(i64, client.current) + direction;
        if (index >= 0 and index < client.count) {
            client.switchWorkspace(@intCast(index));
            self.transition.finish();
            self.hover = null;
            self.close_hover = false;
            self.close_pressed = false;
        }
    }
    fn stripGeometry(self: *const Overview, width: f64, count: usize) struct { thumb_w: f64, thumb_h: f64, spacing: f64, step: f64, left: f64 } {
        const work_h: f64 = @floatFromInt(@max(1, self.monitor.height - 32));
        // ControlsManager caps the entire padded strip at 5% of the workarea.
        const geometry = picker.Geometry.init(width, work_h, 0, count);
        const thumb_h = geometry.thumbnail_height;
        const thumb_w = geometry.thumbnail_width;
        const spacing: f64 = 6;
        const step = thumb_w + spacing;
        const total = if (count > 0) @as(f64, @floatFromInt(count)) * thumb_w + @as(f64, @floatFromInt(count - 1)) * spacing else 0;
        return .{ .thumb_w = thumb_w, .thumb_h = thumb_h, .spacing = spacing, .step = step, .left = (width - total) / 2 };
    }
    fn workspaceAt(self: *Overview, x: f64) ?u32 {
        const client = self.client orelse return null;
        if (client.count == 0) return null;
        const geom = self.stripGeometry(@floatFromInt(self.strip.width), client.count);
        const total_w = @as(f64, @floatFromInt(client.count)) * geom.thumb_w + @as(f64, @floatFromInt(client.count - 1)) * geom.spacing;
        if (x < geom.left - 3 or x >= geom.left + total_w + 3) return null;
        const index = @floor((x - geom.left + geom.spacing / 2) / geom.step);
        if (index < 0 or index >= @as(f64, @floatFromInt(client.count))) return null;
        return @intFromFloat(index);
    }
    fn smallWorkspaceAt(self: *const Overview, x: f64, y: f64) ?u32 {
        const client = self.client orelse return null;
        if (client.count == 0 or !self.apps_mode) return null;
        const layout = self.fitAllLayout(client.count, @floatFromInt(self.stage.width), @floatFromInt(self.stage.height));
        for (0..client.count) |i| {
            const bg = layout.cardRect(i, self.workspacePosition());
            if (x >= bg.x and x <= bg.x + bg.w and y >= bg.y and y <= bg.y + bg.h) return @intCast(i);
        }
        return null;
    }
    fn workspaceClick(self: *Overview, event: Pointer) void {
        if (self.workspaceAt(event.x)) |index| if (self.client) |client| client.switchWorkspace(index);
    }
    fn closeHit(target: Rect, expanded: bool, x: f64, y: f64) bool {
        const preview = view.previewRect(.{ .x = target.x, .y = target.y, .width = target.w, .height = target.h }, expanded, 1);
        const close_r = view.closeButtonRect(preview);
        const cx = close_r.x + view.close_button_radius;
        const cy = close_r.y + view.close_button_radius;
        const dx = x - cx;
        const dy = y - cy;
        return dx * dx + dy * dy <= view.close_button_radius * view.close_button_radius;
    }
    fn hit(self: *Overview, x: f64, y: f64) ?usize {
        if (self.apps_mode) return null;
        const client = self.client orelse return null;
        if (self.hover) |current| if (current < client.windows.items.len) {
            const w = client.windows.items[current];
            if (w.workspace == client.current) {
                const preview = view.previewRect(.{ .x = w.target.x, .y = w.target.y, .width = w.target.w, .height = w.target.h }, true, 1);
                if (closeHit(w.target, true, x, y) or preview.contains(x, y)) return current;
            }
        };
        var best: ?usize = null;
        for (client.windows.items, 0..) |w, i| {
            if (w.workspace != client.current) continue;
            const r = w.target;
            if (x >= r.x and x <= r.x + r.w and y >= r.y and y <= r.y + r.h) {
                if (best == null or w.stacking >= client.windows.items[best.?].stacking) best = i;
            }
        }
        return best;
    }
    fn motion(self: *Overview, event: Pointer) void {
        self.hover = self.hit(event.x, event.y);
        self.close_hover = if (self.hover) |i| closeHit(self.client.?.windows.items[i].target, true, event.x, event.y) else false;
        if (self.drag != null and !self.close_pressed and (@abs(event.x - self.drag_x) > 8 or @abs(event.y - self.drag_y) > 8)) self.dragging = true;
        self.redrawSelf();
    }

    fn press(self: *Overview, event: Pointer) void {
        self.hover = self.hit(event.x, event.y);
        self.close_hover = if (self.hover) |i| closeHit(self.client.?.windows.items[i].target, true, event.x, event.y) else false;
        self.drag = if (self.hover) |i| self.client.?.windows.items[i] else null;
        self.close_pressed = event.button == 1 and self.close_hover;
        self.drag_x = event.x;
        self.drag_y = event.y;
        self.dragging = false;
    }
    fn release(self: *Overview, event: Pointer) void {
        const client = self.client orelse return;
        const was_close_pressed = self.close_pressed;
        defer {
            self.drag = null;
            self.dragging = false;
            self.close_pressed = false;
        }
        if (self.apps_mode) {
            if (event.button == 1 and !self.dragging) {
                if (self.smallWorkspaceAt(event.x, event.y)) |index| {
                    client.switchWorkspace(index);
                    self.transition.finish();
                    self.apps_mode = false;
                    self.hover = null;
                    self.close_hover = false;
                    self.updateMode();
                    self.focusPart(.stage);
                }
            }
            return;
        }
        if (self.drag) |window| {
            const r = window.target;
            if (was_close_pressed) {
                if (closeHit(r, true, event.x, event.y)) {
                    self.hover = null;
                    self.close_hover = false;
                    client.close(window);
                }
            } else if (self.dragging) {
                if (event.y < 0 and self.strip.height > 0) if (self.workspaceAt(self.stage.x + event.x)) |index| client.move(window, index);
            } else if (event.button == 2 or closeHit(r, true, event.x, event.y)) {
                self.hover = null;
                self.close_hover = false;
                client.close(window);
            } else if (event.button == 1) {
                client.activate(window);
                self.launcher.hide();
            }
        } else if (event.button == 1) {
            if (event.x > self.workspace_rect.x + self.workspace_rect.w + 12) self.stepWorkspace(1) else if (event.x < self.workspace_rect.x - 12) self.stepWorkspace(-1) else self.launcher.hide();
        }
    }
    fn createSurface(self: *Overview, output: *wire.Output) !*wire.Surface {
        const surface = try wire.Surface.createPixels(output, .{ .namespace = "desktop-overview", .layer = 2, .anchors = wire.top | wire.bottom | wire.left | wire.right, .keyboard = .exclusive, .exclusive_zone = -1, .interactive = true, .cursor = .arrow, .clear_buffer = false }, &paint, self);
        surface.close = &closed;
        surface.next_frame = &nextFrame;
        surface.render_scale = &renderScale;
        surface.ready = &surfaceReady;
        surface.input = .{ .symbol = &symbol, .text = &inputText, .motion = &inputMotion, .button = &inputButton, .scroll = &inputScroll, .leave = &inputLeave, .focus = &inputFocus };
        return surface;
    }
    fn createBackground(self: *Overview, output: *wire.Output) !*wire.Surface {
        const surface = try wire.Surface.createPixels(output, .{ .namespace = "desktop-overview-background", .layer = 2, .anchors = wire.top | wire.bottom | wire.left | wire.right, .exclusive_zone = -1, .clear_buffer = false, .fully_opaque = true, .defer_flush = true }, &paintBackground, self);
        surface.render_scale = &renderScale;
        surface.ready = &backgroundReady;
        return surface;
    }
    /// GPU previews belong to the overview surface's commits, so the opaque
    /// background must never reach the screen without them: a lone background
    /// frame covers every window with wallpaper or a stale stage layout. The
    /// background only renders inside the overview paint and defers its flush,
    /// so its commit travels in the same write as the overview's commit.
    fn surfaceReady(data: ?*anyopaque, _: *wire.Surface) bool {
        const self: *Overview = @ptrCast(@alignCast(data));
        const background = self.background orelse return true;
        // A background that failed to show must not hold the overview back.
        return background.configured or background.role == null;
    }
    fn backgroundReady(data: ?*anyopaque, _: *wire.Surface) bool {
        const self: *Overview = @ptrCast(@alignCast(data));
        if (self.painting) return true;
        // Configure or a buffer release: repaint both surfaces together.
        self.redrawSelf();
        return false;
    }
    fn nextFrame(data: ?*anyopaque, surface: *wire.Surface, _: u32) bool {
        const self: *Overview = @ptrCast(@alignCast(data));
        if (self.launcher.visible_window and !self.transition.shown and self.progress == 0) {
            self.launcher.hide();
            return false;
        }
        // The last animated paint requests one more frame, which finishes the
        // transition and restores full-quality filtering before going idle.
        return self.launcher.visible_window and (self.animating or surface.buffer_scale != renderScale(data, surface));
    }
    fn renderScale(data: ?*anyopaque, surface: *wire.Surface) u32 {
        const self: *Overview = @ptrCast(@alignCast(data));
        const now = std.Io.Clock.awake.now(self.native.io).toMicroseconds();
        // Fractional outputs otherwise render at the next integer scale (for
        // example 2x buffers on a 1.625x display). Keep motion inexpensive, then
        // restore native text/icon detail on the final compositor-paced frame.
        // Workspace switches keep full scale: the search entry stays still, so
        // a low-resolution frame would visibly change its text rendering.
        if (!self.apps_mode and self.launcher.searchText().len == 0 and (self.transition.active(now) or !self.transition.shown)) return 1;
        return surface.output.scale;
    }
    fn outputAdded(data: ?*anyopaque, output: *wire.Output) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        if (self.surface == null) self.surface = self.createSurface(output) catch null;
        if (self.background == null) self.background = self.createBackground(output) catch null;
    }
    fn outputRemoved(data: ?*anyopaque, output: *wire.Output) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        const surface = self.surface orelse return;
        if (surface.output != output) return;
        self.transition.setShown(false, std.Io.Clock.awake.now(self.native.io).toMicroseconds());
        self.transition.finish();
        self.launcher.hide();
        for (self.native.outputs.items) |candidate| if (candidate != output) {
            surface.output = candidate;
            if (self.background) |background| background.output = candidate;
            return;
        };
        self.surface = null;
        self.background = null;
    }
    fn closed(data: ?*anyopaque) void {
        @as(*Overview, @ptrCast(@alignCast(data))).launcher.hide();
    }
    fn redraw(data: ?*anyopaque) void {
        @as(*Overview, @ptrCast(@alignCast(data))).redrawSelf();
    }
    fn redrawSelf(self: *Overview) void {
        if (!self.painting and self.launcher.visible_window and self.repaint_source == 0) self.repaint_source = self.native.loop.idle(self, repaint);
    }
    fn repaint(self: *Overview) bool {
        self.repaint_source = 0;
        if (self.launcher.visible_window) if (self.surface) |surface| surface.redraw();
        return false;
    }
    fn focusPart(self: *Overview, part: Part) void {
        self.focus_part = part;
        self.dash_view.keyboard_focus = part == .dash;
        self.launcher.search_focus = part == .search;
        self.launcher.search_input.?.focus(part == .search);
        self.redrawSelf();
    }
    fn launcherKey(self: *Overview, event: *apps.KeyEvent) bool {
        const handled = apps.keyPress(&self.launcher, event);
        if (handled) {
            if (self.launcher.search_focus) self.focusPart(.search) else if (self.apps_mode or self.launcher.searchText().len != 0) self.focusPart(.grid);
        }
        return handled;
    }
    fn symbol(data: ?*anyopaque, _: *wire.Surface, value: u32, modifiers: u32, pressed: bool) bool {
        const self: *Overview = @ptrCast(@alignCast(data));
        if (!self.transition.shown) {
            if (!pressed and (value == keyboard.keys.Super_L or value == keyboard.keys.Super_R)) self.present();
            return true;
        }
        self.modifiers = modifiers;
        var event: apps.KeyEvent = .{ .keyval = value, .state = modifiers };
        return if (pressed) self.key(&event) else self.keyRelease(&event);
    }
    fn inputText(data: ?*anyopaque, _: *wire.Surface, value: []const u8) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        if (!self.transition.shown) return;
        self.focusPart(.search);
        self.launcher.text(value);
    }
    fn inputFocus(data: ?*anyopaque, _: *wire.Surface, focused: bool) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        self.launcher.search_input.?.focus(focused and self.transition.shown and self.focus_part == .search);
    }
    fn partRegion(self: *Overview, part: Part) apps.Region {
        return switch (part) {
            .search => self.search,
            .grid => self.grid,
            .strip => self.strip,
            .stage => self.stage,
            .dash => self.dash,
            .tooltip => self.tooltip,
        };
    }
    fn partAt(self: *Overview, x: f64, y: f64) Part {
        if (self.search.contains(x, y)) return .search;
        if (self.strip.contains(x, y)) return .strip;
        if (self.dash.contains(x, y)) return .dash;
        if (self.stage.contains(x, y)) return .stage;
        return if (self.apps_mode or self.launcher.searchText().len != 0) .grid else .stage;
    }
    fn inputLeave(data: ?*anyopaque, _: *wire.Surface) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        self.pointer_part = null;
        self.hover = null;
        self.close_hover = false;
        self.close_pressed = false;
        self.launcher.hover = null;
        self.launcher.search_hover = false;
        self.dashLeave();
        self.redrawSelf();
    }
    fn inputMotion(data: ?*anyopaque, _: *wire.Surface, x: f64, y: f64) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        if (!self.transition.shown) return;
        const current = if (self.pressed_part) |part| part else self.partAt(x, y);
        if (self.pointer_part != current) {
            if (self.pointer_part == .dash) self.dashLeave();
            self.launcher.hover = null;
            self.launcher.search_hover = false;
            self.hover = null;
            self.close_hover = false;
        }
        self.pointer_part = current;
        const region = self.partRegion(current);
        const event: Pointer = .{ .x = x - region.x, .y = y - region.y };
        switch (current) {
            .stage => self.motion(event),
            .dash => self.hoverDash(event.x, event.y),
            .search => apps.motion(&self.launcher, .search, event.x, event.y),
            .grid => apps.motion(&self.launcher, .grid, event.x, event.y),
            else => {},
        }
        self.redrawSelf();
    }
    fn inputButton(data: ?*anyopaque, _: *wire.Surface, code: u32, down: bool, x: f64, y: f64) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        if (!self.transition.shown) return;
        const current = self.pressed_part orelse self.partAt(x, y);
        if (down) self.pressed_part = current else self.pressed_part = null;
        const region = self.partRegion(current);
        const event: Pointer = .{ .x = x - region.x, .y = y - region.y, .button = switch (code) {
            272 => 1,
            273 => 3,
            274 => 2,
            else => return,
        } };
        switch (current) {
            .stage => {
                self.focusPart(.stage);
                if (down) self.press(event) else self.release(event);
            },
            .dash => if (down) self.dashPress(event) else self.dashRelease(event),
            .strip => if (down) self.workspaceClick(event),
            .search, .grid => if (event.button == 1) {
                self.focusPart(current);
                const part: apps.Part = if (current == .search) .search else .grid;
                if (down) apps.press(&self.launcher, part, event.x, event.y, self.modifiers) else apps.release(&self.launcher, part, event.x, event.y);
            },
            else => {},
        }
        self.redrawSelf();
    }
    fn inputScroll(data: ?*anyopaque, _: *wire.Surface, _: u32, amount: f64) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        if (!self.transition.shown) return;
        if (self.apps_mode or self.launcher.searchText().len != 0) apps.scroll(&self.launcher, amount) else if (@abs(amount) >= 1) self.stepWorkspace(if (amount > 0) 1 else -1);
    }
    fn layoutRegions(self: *Overview, width: u32, height: u32) void {
        // Search callbacks can arrive before the first layer-surface configure.
        if (width == 0 or height <= 32) return;
        const start_y: u32 = 32;
        const work_h: f64 = @floatFromInt(@max(1, height -| start_y));
        const spacing: u32 = @intFromFloat(@round(work_h * 0.02));
        const search_h: u32 = 55;
        self.search = .{ .x = (@as(f64, @floatFromInt(width)) - 370) / 2, .y = @floatFromInt(start_y + 12), .width = 370, .height = 37 };
        const footer = self.dash_view.layout.height;
        self.dash = .{ .x = (@as(f64, @floatFromInt(width)) - @as(f64, @floatFromInt(self.dash_view.layout.width))) / 2, .y = @floatFromInt(height -| footer), .width = self.dash_view.layout.width, .height = footer };
        const status: u32 = if (self.launcher.status.len > 0) 64 else 0;
        const bottom_y: u32 = height -| (footer + spacing + status);
        const search_active = self.launcher.searchText().len != 0;
        const count: usize = if (self.client) |client| client.count else 0;
        const strip_y: u32 = start_y + search_h + @as(u32, @intFromFloat(@round(@as(f64, @floatFromInt(spacing)) * 0.6)));
        const geometry = picker.Geometry.init(@floatFromInt(width), work_h, @floatFromInt(footer + status), count);
        const strip_h: u32 = @intFromFloat(@ceil(geometry.strip_height));
        if (search_active) {
            self.strip = .{ .width = 0, .height = 0 };
            self.stage = .{ .width = 0, .height = 0 };
            const grid_y = start_y + search_h + spacing;
            self.grid = .{ .y = @floatFromInt(grid_y), .width = width, .height = bottom_y -| grid_y };
        } else if (self.apps_mode) {
            self.strip = .{ .width = 0, .height = 0 };
            const stage_y = start_y + search_h + spacing;
            const small_h: u32 = @intFromFloat(@round(work_h * 0.15));
            self.stage = .{ .y = @floatFromInt(stage_y), .width = width, .height = small_h };
            const grid_y = stage_y + small_h + spacing;
            self.grid = .{ .y = @floatFromInt(grid_y), .width = width, .height = bottom_y -| grid_y };
        } else {
            self.strip = .{ .y = @floatFromInt(strip_y), .width = width, .height = strip_h };
            self.stage = .{ .y = @as(f64, @floatFromInt(start_y)) + geometry.stage_y, .width = width, .height = @intFromFloat(geometry.stage_height) };
            self.grid = .{ .y = @floatFromInt(start_y + search_h + spacing), .width = width, .height = bottom_y -| (start_y + search_h + spacing) };
        }
        self.launcher.geometry = @import("desktop-apps-view.zig").Grid.init(width, @max(1, self.grid.height));
        if (self.launcher.visible.items.len <= self.launcher.geometry.capacity()) self.launcher.geometry = @import("desktop-apps-view.zig").Grid.initWithIndicators(width, @max(1, self.grid.height), false);
        self.launcher.page = self.launcher.selected / self.launcher.geometry.capacity();
    }
    fn paint(data: ?*anyopaque, target: wire.Pixels) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        self.painting = true;
        self.progress = self.transition.value(std.Io.Clock.awake.now(self.native.io).toMicroseconds());
        self.animating = self.progress != (if (self.transition.shown) @as(f64, 1) else 0);
        defer self.painting = false;
        const scale = self.surface.?.buffer_scale;
        const width = target.width / scale;
        const height = target.height / scale;
        const footer = self.dash_view.layout.height;
        const status: u32 = if (self.launcher.status.len > 0) 64 else 0;
        self.layoutRegions(width, height);
        // The previews apply with the buffer this paint commits.
        self.previews.clearRetainingCapacity();
        defer self.desk.setPreviews(.overview, self.previews.items);
        if (self.background) |background| background.redraw();
        @memset(target.pixels, 0);
        if (self.launcher.searchText().len == 0) {
            self.paintStage(.{ .target = target, .scale = @floatFromInt(scale), .origin = .{ .x = 0, .y = self.stage.y } }, @floatFromInt(width), @floatFromInt(self.stage.height));
        }
        const opacity = animation.controlsOpacity(self.progress);
        apps.paintRegionOpacity(self.allocator, target, scale, self.search, .{ &self.launcher, apps.Part.search }, apps.paintPart, opacity);
        if (self.strip.width > 0 and self.strip.height > 0) {
            apps.paintRegionInPlace(self.allocator, target, scale, self.strip, .{ self, Part.strip }, paintPart);
        }
        apps.paintRegionOpacity(self.allocator, target, scale, self.dash, .{ self, Part.dash }, paintPart, opacity);
        if (self.apps_mode or self.launcher.searchText().len != 0) {
            apps.paintRegionOpacity(self.allocator, target, scale, self.grid, .{ &self.launcher, apps.Part.grid }, apps.paintPart, opacity);
        }
        if (self.tooltip_visible) apps.paintRegionOpacity(self.allocator, target, scale, self.tooltip, .{ self, Part.tooltip }, paintPart, opacity);
        if (status > 0) apps.paintRegionOpacity(self.allocator, target, scale, .{ .y = @floatFromInt(height -| (footer + status)), .width = width, .height = status }, .{ &self.launcher, apps.Part.message }, apps.paintPart, opacity);
    }
    fn paintBackground(data: ?*anyopaque, target: wire.Pixels) void {
        const self: *Overview = @ptrCast(@alignCast(data));
        self.painting_background = true;
        defer self.painting_background = false;
        const scale = self.background.?.buffer_scale;
        const width = target.width / scale;
        const height = target.height / scale;
        self.layoutRegions(width, height);
        @memset(target.pixels, 0xff222226);
        if (self.launcher.searchText().len == 0) self.paintStage(.{ .target = target, .scale = @floatFromInt(scale), .origin = .{ .x = 0, .y = self.stage.y } }, @floatFromInt(width), @floatFromInt(self.stage.height));
        apps.paintRegionOpacity(self.allocator, target, scale, self.strip, .{ self, Part.strip }, paintPart, animation.controlsOpacity(self.progress));
    }
    fn emitPreview(self: *Overview, window: *Window, rect: Rect, clip: Rect, origin_x: f64, origin_y: f64, opacity: f64) void {
        const values = [_]f64{ rect.x + origin_x, rect.y + origin_y, rect.w, rect.h, clip.x + origin_x, clip.y + origin_y, clip.w, clip.h, opacity };
        const preview = @import("desktop-compositor.zig").Preview.init(window.id, values) orelse return;
        self.previews.append(self.allocator, preview) catch {};
    }
    /// Emit the windows of one workspace scaled into `card`, in stacking order.
    fn emitWorkspacePreviews(self: *Overview, windows: []const *Window, workspace: usize, card: Rect, origin_x: f64, origin_y: f64) void {
        self.window_paints.clearRetainingCapacity();
        for (windows) |window| {
            if (window.workspace != workspace) continue;
            self.window_paints.append(self.allocator, .{ .window = window, .rect = .{}, .hovered = false }) catch @panic("out of memory");
        }
        std.mem.sort(WindowPaint, self.window_paints.items, {}, WindowPaint.below);
        const sx = card.w / @as(f64, @floatFromInt(self.monitor.width));
        const sy = card.h / @as(f64, @floatFromInt(@max(1, self.monitor.height - 32)));
        for (self.window_paints.items) |item| {
            const g = item.window.geometry;
            const r = Rect{ .x = card.x + (g.x - @as(f64, @floatFromInt(self.monitor.x))) * sx, .y = card.y + (g.y - @as(f64, @floatFromInt(self.monitor.y + 32))) * sy, .w = g.w * sx, .h = g.h * sy };
            self.emitPreview(item.window, r, card, origin_x, origin_y, animation.controlsOpacity(self.progress));
        }
    }
    fn paintPart(context: struct { *Overview, Part }, target: raster.Buffer, scale: u32) void {
        const self = context[0];
        const canvas: raster.Canvas = .{ .target = target, .scale = @floatFromInt(scale) };
        switch (context[1]) {
            .strip => self.paintStrip(canvas, @as(f64, @floatFromInt(target.width)) / canvas.scale),
            .stage => self.paintStage(canvas, @as(f64, @floatFromInt(target.width)) / canvas.scale, @as(f64, @floatFromInt(target.height)) / canvas.scale),
            .dash => self.dash_view.paint(target, scale) catch {},
            .tooltip => self.dash_view.paintTooltip(target, scale),
            else => {},
        }
    }
    fn paintStrip(self: *Overview, canvas: raster.Canvas, width: f64) void {
        const client = self.client orelse return;
        const geom = self.stripGeometry(width, client.count);
        for (0..client.count) |i| {
            const x = geom.left + @as(f64, @floatFromInt(i)) * geom.step;
            const rect = Rect{ .x = x, .y = 6, .w = geom.thumb_w, .h = geom.thumb_h };
            if (self.painting_background) {
                canvas.draw(&.{pixelRect(rect).shape(4)}, raster.Color.rgb(0x46464e, 1));
                continue;
            }
            self.emitWorkspacePreviews(client.windows.items, i, rect, self.strip.x, self.strip.y);
            view.roundedMask(canvas, pixelRect(rect), 4, animation.controlsOpacity(self.progress));
        }
        if (client.count > 0 and !self.painting_background) {
            const ind_x = geom.left + self.workspacePosition() * geom.step;
            view.thumbnailIndicator(canvas, pixelRect(.{ .x = ind_x, .y = 6, .w = geom.thumb_w, .h = geom.thumb_h }), animation.controlsOpacity(self.progress));
        }
    }
    const FitAllLayout = struct {
        card_w: f64,
        card_h: f64,
        start_x: f64,
        base_y: f64,
        spacing: f64,

        fn cardRect(self: FitAllLayout, index: usize, position: f64) Rect {
            const ratio = 1 - 0.06 * @min(1, @abs(@as(f64, @floatFromInt(index)) - position));
            const w = self.card_w * ratio;
            const h = self.card_h * ratio;
            const cx = self.start_x + @as(f64, @floatFromInt(index)) * (self.card_w + self.spacing) + self.card_w / 2;
            const cy = self.base_y + self.card_h / 2;
            return .{ .x = cx - w / 2, .y = cy - h / 2, .w = w, .h = h };
        }
    };
    fn fitAllLayout(self: *const Overview, count: usize, width: f64, height: f64) FitAllLayout {
        const ws_spacing: f64 = 24;
        const work_w: f64 = @floatFromInt(self.monitor.width);
        const work_h: f64 = @floatFromInt(@max(1, self.monitor.height - 32));
        const n = @max(1, count);
        const avail_w = @max(1, width - 2 * ws_spacing);
        const max_w = (avail_w - @as(f64, @floatFromInt(n - 1)) * ws_spacing) / @as(f64, @floatFromInt(n));
        const scale = @min(max_w / work_w, height / work_h);
        const card_w = work_w * scale;
        const card_h = work_h * scale;
        const total_w = @as(f64, @floatFromInt(n)) * card_w + @as(f64, @floatFromInt(n - 1)) * ws_spacing;
        return .{
            .card_w = card_w,
            .card_h = card_h,
            .start_x = (width - total_w) / 2,
            .base_y = (height - card_h) / 2,
            .spacing = ws_spacing,
        };
    }
    fn workspacePosition(self: *const Overview) f64 {
        const t = std.math.clamp(@as(f64, @floatFromInt(std.Io.Clock.awake.now(self.native.io).toMicroseconds() - self.workspace_started)) / 250000, 0, 1);
        const ease = 1 - (1 - t) * (1 - t) * (1 - t);
        return self.workspace_from + (@as(f64, @floatFromInt(self.workspace_target)) - self.workspace_from) * ease;
    }
    fn paintStage(self: *Overview, canvas: raster.Canvas, width: f64, height: f64) void {
        const client = self.client orelse return;
        if (width <= 0 or height <= 24) return;
        const ease = self.progress;
        const position = self.workspacePosition();
        const moving = self.animating or position != @as(f64, @floatFromInt(self.workspace_target));
        const animated = moving or !self.transition.shown;
        self.animating = moving;
        const work_w: f64 = @floatFromInt(self.monitor.width);
        const work_h: f64 = @floatFromInt(@max(1, self.monitor.height - 32));
        if (self.apps_mode) {
            const layout = self.fitAllLayout(client.count, width, height);
            for (0..client.count) |i| {
                const bg = layout.cardRect(i, position);
                if (bg.x > width or bg.x + bg.w < 0) continue;
                const radius = @max(10.0, 30.0 * (bg.h / @max(1.0, work_h * 0.74)));
                if (self.painting_background) view.workspaceCard(canvas, pixelRect(bg), if (self.wallpaper) |image| image.view() else null, radius, true, animated);
                if (self.painting_background) continue;
                self.emitWorkspacePreviews(client.windows.items, i, bg, 0, self.stage.y);
                view.roundedMaskShadow(canvas, pixelRect(bg), radius);
            }
            return;
        }
        const workspace_width = @ceil(height * work_w / work_h);
        const background_width = workspace_width * (height - 24) / height;
        const base = Rect{ .x = (width - background_width) / 2, .y = 12, .w = background_width, .h = height - 24 };
        self.workspace_rect = base;
        const ws_spacing: f64 = 24;
        const start_y = @as(f64, 32) - self.stage.y;
        for (0..client.count) |i| {
            const offset = @as(f64, @floatFromInt(i)) - position;
            const ratio = 1 - 0.06 * @min(1, @abs(offset));
            const start = Rect{ .x = width / 2 + offset * (width + ws_spacing) - width * ratio / 2, .y = start_y + (work_h - work_h * ratio) / 2, .w = width * ratio, .h = work_h * ratio };
            const background = Rect{
                .x = start.x + (width / 2 + offset * (workspace_width + ws_spacing) - base.w * ratio / 2 - start.x) * ease,
                .y = start.y + (base.y + (base.h - base.h * ratio) / 2 - start.y) * ease,
                .w = start.w + (base.w * ratio - start.w) * ease,
                .h = start.h + (base.h * ratio - start.h) * ease,
            };
            if (background.x > width or background.x + background.w < 0) continue;
            if (self.painting_background) view.workspaceProgress(canvas, pixelRect(background), if (self.wallpaper) |image| image.view() else null, ease, animated);
            if (self.painting_background) continue;
            self.drawWindows(canvas, client, @intCast(i), background, height, ratio, if (i == client.current) ease else 1, width);
        }
    }
    fn drawWindows(self: *Overview, canvas: raster.Canvas, client: *Windows, workspace_index: u32, background: Rect, height: f64, ratio: f64, ease: f64, stage_width: f64) void {
        if (background.w <= 168 * ratio or height <= 0) return;
        var count: usize = 0;
        for (client.windows.items) |window| if (window.workspace == workspace_index) {
            count += 1;
        };
        if (count == 0) return;
        const aspect = @as(f64, @floatFromInt(self.monitor.width)) / @as(f64, @floatFromInt(self.monitor.height - 32));
        const container_width = @ceil(height * aspect);
        const container_x = background.x + background.w / 2 - container_width * ratio / 2;
        self.picker_layout.items.clearRetainingCapacity();
        for (client.windows.items, 0..) |window, index| {
            if (window.workspace != workspace_index) continue;
            self.picker_layout.items.append(self.allocator, .{ .geometry = window.geometry, .index = index }) catch @panic("out of memory");
        }
        self.picker_layout.compute(self.allocator, @floatFromInt(self.monitor.height), .{ .w = @floatFromInt(self.monitor.width), .h = @floatFromInt(self.monitor.height - 32) }, .{ .w = container_width, .h = height }) catch @panic("out of memory");
        self.window_paints.clearRetainingCapacity();
        for (self.picker_layout.items.items) |item| {
            const index = item.index;
            const window = client.windows.items[index];
            const w = item.slot.w * ratio;
            const h = item.slot.h * ratio;
            const x = container_x + item.slot.x * ratio;
            const y = (height - height * ratio) / 2 + item.slot.y * ratio;
            if (workspace_index == client.current) window.target = .{ .x = x, .y = y, .w = w, .h = h };
            // GNOME first projects the desktop geometry into the moving
            // workspace, then interpolates that clone into the picker layout.
            // Composing both transforms keeps windows attached to the zoom.
            const sx = background.w / @as(f64, @floatFromInt(self.monitor.width));
            const sy = background.h / @as(f64, @floatFromInt(self.monitor.height - 32));
            const start = Rect{
                .x = background.x + (window.geometry.x - @as(f64, @floatFromInt(self.monitor.x))) * sx,
                .y = background.y + (window.geometry.y - @as(f64, @floatFromInt(self.monitor.y + 32))) * sy,
                .w = window.geometry.w * sx,
                .h = window.geometry.h * sy,
            };
            const r = Rect{ .x = start.x + (x - start.x) * ease, .y = start.y + (y - start.y) * ease, .w = start.w + (w - start.w) * ease, .h = start.h + (h - start.h) * ease };
            self.window_paints.append(self.allocator, .{ .window = window, .rect = r, .hovered = workspace_index == client.current and self.hover == index }) catch @panic("out of memory");
        }
        // Keep picker positions stable while painting overlapping clones in the
        // same order as the desktop, including a newly activated older window.
        std.mem.sort(WindowPaint, self.window_paints.items, {}, WindowPaint.below);
        for (self.window_paints.items) |item| {
            const window = item.window;
            const r = view.previewRect(pixelRect(item.rect), item.hovered, ease);
            self.emitPreview(window, .{ .x = r.x, .y = r.y, .w = r.width, .h = r.height }, .{ .x = 0, .y = @as(f64, 32) - self.stage.y, .w = @floatFromInt(self.monitor.width), .h = @floatFromInt(self.monitor.height -| 32) }, 0, self.stage.y, 1);
            var caption: ?view.Caption = null;
            if (item.hovered and ease > 0.01) {
                const title_str: []const u8 = if (window.title.len > 0) window.title else window.app_id;
                const max_w: u32 = @intFromFloat(@round(@max(140, item.rect.w + 40)));
                caption = self.prepareCaption(title_str, max_w, @intFromFloat(@round(canvas.scale)));
            }
            view.window(canvas, pixelRect(item.rect), window.icon, .{
                .hovered = item.hovered,
                .close_hovered = item.hovered and self.close_hover,
                .close_pressed = item.hovered and self.close_pressed,
                .ease = ease,
                .caption = caption,
                .bounds_width = stage_width,
            });
        }
    }
};
fn matchesApp(app: []const u8, id: []const u8) bool {
    if (app.len == 0) return false;
    return std.mem.eql(u8, app, id) or (std.mem.endsWith(u8, id, ".desktop") and std.mem.eql(u8, app, id[0 .. id.len - 8]));
}
fn pixelRect(rect: Rect) raster.Rect {
    return .{ .x = rect.x, .y = rect.y, .width = rect.w, .height = rect.h };
}

pub const State = struct { overview: ?*Overview = null, wallpaper: []const u8 };
pub fn activate(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, state: *State) void {
    if (state.overview == null) state.overview = Overview.create(allocator, io, environ, loop, resources, state.wallpaper);
    const self = state.overview.?;
    if (self.launcher.visible_window and self.transition.shown) self.launcher.hide() else self.present();
}
pub fn deinit(state: *State) void {
    if (state.overview) |self| self.destroy();
    state.overview = null;
}

pub fn activateCorner(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, state: *State) void {
    if (state.overview) |self| {
        const now = std.Io.Clock.awake.now(self.native.io).toMicroseconds();
        // overview.js shouldToggleByCornerOrButton(): don't interrupt an
        // animation or drag, and debounce for 500 ms after opening.
        if (self.transition.active(now) or self.dragging or self.drag != null) return;
        if (self.activation_time != 0 and now - self.activation_time <= 500_000) return;
    }
    activate(allocator, io, environ, loop, resources, state);
}

// ------------------------------------------------------------------ Windows

/// The desktop as the overview shows it: windows, workspaces and window actions,
/// all read from and applied through the compositor's desk in this process,
/// which also draws live window previews itself.
const Window = struct {
    windows: *Windows,
    id: []const u8 = "",
    title: []const u8 = "",
    app_id: []const u8 = "",
    workspace: u32 = 0,
    stacking: usize = 0,
    geometry: Rect = .{},
    target: Rect = .{},
    icon: ?decode.Image = null,

    fn destroy(self: *Window) void {
        const allocator = self.windows.allocator;
        if (self.icon) |icon| icon.deinit(allocator);
        for ([_][]const u8{ self.id, self.title, self.app_id }) |value| freeString(allocator, value);
        allocator.destroy(self);
    }
};

const Windows = struct {
    allocator: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    /// Application entries and icons for window icons.
    resources: *Resources,
    desk: *Desk,
    /// Windows in the order the overview first saw them, which keeps picker order stable.
    windows: std.ArrayList(*Window) = .empty,
    /// The last snapshot, reused between refreshes.
    snapshot: Desk.Snapshot = .{},
    count: u32 = Desk.workspaces,
    current: u32 = 0,
    context: ?*anyopaque,
    changed: *const fn (?*anyopaque) void,

    pub fn create(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map, desk: *Desk, resources: *Resources, context: ?*anyopaque, changed: *const fn (?*anyopaque) void) !*Windows {
        const self = try allocator.create(Windows);
        self.* = .{ .allocator = allocator, .environ = environ, .resources = resources, .desk = desk, .context = context, .changed = changed };
        self.refresh();
        return self;
    }
    pub fn destroy(self: *Windows) void {
        for (self.windows.items) |window| window.destroy();
        self.windows.deinit(self.allocator);
        self.snapshot.deinit(self.allocator);
        self.allocator.destroy(self);
    }
    /// Reads windows, names and placement from the compositor, calling `changed` if any differ.
    pub fn refresh(self: *Windows) void {
        const desk = self.desk;
        if (!desk.snapshot(self.allocator, &self.snapshot)) return;
        self.apply(self.snapshot);
    }
    pub fn activate(self: *Windows, window: *Window) void {
        const desk = self.desk;
        desk.activate(window.id);
        // The closing transition must already have the newly raised window
        // above its neighbours, even before the next periodic refresh.
        self.refresh();
    }
    pub fn close(self: *Windows, window: *Window) void {
        const desk = self.desk;
        desk.close(window.id);
    }
    pub fn switchWorkspace(self: *Windows, index: u32) void {
        const desk = self.desk;
        desk.switchWorkspace(index);
        self.refresh();
    }
    pub fn move(self: *Windows, window: *Window, index: u32) void {
        const desk = self.desk;
        desk.move(window.id, index);
        self.refresh();
    }
    fn find(self: *Windows, id: []const u8) ?*Window {
        for (self.windows.items) |window| if (std.mem.eql(u8, window.id, id)) return window;
        return null;
    }
    /// Brings the known windows in line with a snapshot, calling `changed` if anything differs.
    fn apply(self: *Windows, snapshot: Desk.Snapshot) void {
        var dirty = self.current != snapshot.current;
        self.current = snapshot.current;
        // Closed windows leave; the rest keep their order.
        var index: usize = 0;
        while (index < self.windows.items.len) {
            const window = self.windows.items[index];
            const open = for (snapshot.windows.items) |placed| {
                if (std.mem.eql(u8, placed.identifier(), window.id)) break true;
            } else false;
            if (open) {
                index += 1;
            } else {
                _ = self.windows.orderedRemove(index);
                window.destroy();
                dirty = true;
            }
        }
        for (snapshot.windows.items, 0..) |*placed, stacking| {
            const known = self.find(placed.identifier());
            const window = known orelse created: {
                const window = self.allocator.create(Window) catch return;
                window.* = .{ .windows = self };
                window.id = dupeString(self.allocator, placed.identifier()) catch {
                    self.allocator.destroy(window);
                    return;
                };
                self.windows.append(self.allocator, window) catch {
                    window.destroy();
                    return;
                };
                dirty = true;
                break :created window;
            };
            if (!std.mem.eql(u8, window.title, placed.name())) {
                setString(self.allocator, &window.title, placed.name());
                dirty = true;
            }
            if (!std.mem.eql(u8, window.app_id, placed.appId()) or known == null) {
                setString(self.allocator, &window.app_id, placed.appId());
                self.loadIcon(window);
                dirty = true;
            }
            const geom = Rect{ .x = @floatFromInt(placed.x), .y = @floatFromInt(placed.y), .w = @floatFromInt(@max(1, placed.width)), .h = @floatFromInt(@max(1, placed.height)) };
            if (window.stacking != stacking or window.workspace != placed.workspace or !std.meta.eql(window.geometry, geom)) {
                window.stacking = stacking;
                window.workspace = placed.workspace;
                window.geometry = geom;
                dirty = true;
            }
        }
        if (dirty) self.changed(self.context);
    }
    fn loadIcon(self: *Windows, window: *Window) void {
        if (window.icon) |icon| icon.deinit(self.allocator);
        window.icon = null;
        var filename: [1024]u8 = undefined;
        const info = if (std.fmt.bufPrint(&filename, "{s}.desktop", .{window.app_id})) |path|
            appinfo.lookup(self.environ, self.allocator, self.resources, path) orelse appinfo.lookup(self.environ, self.allocator, self.resources, window.app_id)
        else |_|
            null;
        defer if (info) |app| app.unref();
        window.icon = icons.loadApp(self.resources, self.allocator, if (info) |app| app.icon else null, 128, null, "application-x-executable");
    }
};

/// Window strings are owned by the client's allocator, except the shared empty string.
fn dupeString(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    return if (value.len == 0) "" else try allocator.dupe(u8, value);
}
fn setString(allocator: std.mem.Allocator, slot: *[]const u8, value: []const u8) void {
    freeString(allocator, slot.*);
    slot.* = dupeString(allocator, value) catch "";
}
fn freeString(allocator: std.mem.Allocator, value: []const u8) void {
    if (value.len > 0) allocator.free(value);
}

test "overview snapshots add, rename and remove windows and track stacking without changing picker order" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const Changes = struct {
        changes: usize = 0,
        fn change(data: ?*anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(data))).changes += 1;
        }
    };
    var state: Changes = .{};
    var resources: Resources = .init(std.testing.allocator, std.testing.io, environ);
    defer resources.deinit();
    // The desk is only needed for refreshing and actions, which this test leaves out.
    var client: Windows = .{ .allocator = std.testing.allocator, .environ = environ, .desk = undefined, .resources = &resources, .context = &state, .changed = &Changes.change };
    defer {
        for (client.windows.items) |window| window.destroy();
        client.windows.deinit(std.testing.allocator);
    }
    const placed = struct {
        fn window(id: []const u8, title: []const u8) Desk.Window {
            var value: Desk.Window = .{ .workspace = 0, .x = 0, .y = 32, .width = 800, .height = 600 };
            value.setText(.id, id);
            value.setText(.title, title);
            return value;
        }
    };
    var snapshot: Desk.Snapshot = .{};
    defer snapshot.deinit(std.testing.allocator);
    try snapshot.windows.appendSlice(std.testing.allocator, &.{ placed.window("older", "Older"), placed.window("newer", "Newer") });
    client.apply(snapshot);
    try std.testing.expectEqual(@as(usize, 2), client.windows.items.len);
    const older = client.windows.items[0];
    const newer = client.windows.items[1];
    try std.testing.expectEqualStrings("Older", older.title);
    try std.testing.expect(older.stacking < newer.stacking);
    state.changes = 0;

    // Reactivate the older window with identical geometry.
    snapshot.windows.clearRetainingCapacity();
    try snapshot.windows.appendSlice(std.testing.allocator, &.{ placed.window("newer", "Newer"), placed.window("older", "Older") });
    client.apply(snapshot);
    try std.testing.expect(older.stacking > newer.stacking);
    try std.testing.expectEqual(@as(usize, 1), state.changes);
    try std.testing.expectEqual(older, client.windows.items[0]);
    try std.testing.expectEqual(newer, client.windows.items[1]);
    client.apply(snapshot);
    try std.testing.expectEqual(@as(usize, 1), state.changes);

    // A retitled window keeps its place; a closed one leaves.
    snapshot.windows.items[1] = placed.window("older", "Renamed");
    client.apply(snapshot);
    try std.testing.expectEqual(@as(usize, 2), state.changes);
    try std.testing.expectEqualStrings("Renamed", older.title);
    try std.testing.expectEqual(older, client.windows.items[0]);
    _ = snapshot.windows.orderedRemove(0);
    client.apply(snapshot);
    try std.testing.expectEqual(@as(usize, 3), state.changes);
    try std.testing.expectEqual(@as(usize, 1), client.windows.items.len);
    try std.testing.expectEqual(older, client.windows.items[0]);
}

/// GNOME Shell 50.4 overviewControls.js: 250 ms, OUT_SINE in, OUT_QUAD out.
const animation = struct {
    const duration_us: i64 = 250_000;

    /// Clear overview controls before the desktop completes its return to full size.
    /// Deriving opacity from position also keeps interrupted transitions continuous.
    fn controlsOpacity(progress: f64) f64 {
        return std.math.clamp((progress - 0.25) / 0.75, 0, 1);
    }

    const Transition = struct {
        from: f64 = 0,
        shown: bool = false,
        started: i64 = 0,

        fn value(self: Transition, now: i64) f64 {
            const target: f64 = if (self.shown) 1 else 0;
            const t = std.math.clamp(@as(f64, @floatFromInt(now - self.started)) / @as(f64, @floatFromInt(duration_us)), 0, 1);
            if (t == 1) return target;
            const ease = if (self.shown) @sin(t * std.math.pi / 2) else 1 - (1 - t) * (1 - t);
            return self.from + (target - self.from) * ease;
        }
        fn active(self: Transition, now: i64) bool {
            return self.value(now) != (if (self.shown) @as(f64, 1) else 0);
        }
        fn setShown(self: *Transition, shown: bool, now: i64) void {
            if (self.shown == shown) return;
            self.from = self.value(now);
            self.shown = shown;
            self.started = now;
        }
        fn finish(self: *Transition) void {
            self.from = if (self.shown) 1 else 0;
            self.started = 0;
        }
    };
};

test "overview controls disappear halfway through the return to desktop" {
    var transition: animation.Transition = .{ .from = 1, .shown = true };
    transition.setShown(false, 1_000_000);
    try std.testing.expectEqual(@as(f64, 1), animation.controlsOpacity(transition.value(1_000_000)));
    try std.testing.expectApproxEqAbs(@as(f64, 5.0 / 12.0), animation.controlsOpacity(transition.value(1_062_500)), 0.000001);
    try std.testing.expectEqual(@as(f64, 0), animation.controlsOpacity(transition.value(1_125_000)));
    try std.testing.expect(transition.active(1_125_000));
    try std.testing.expectEqual(@as(f64, 0), animation.controlsOpacity(transition.value(1_200_000)));
}

test "overview transition reversals preserve position and repeated requests do not restart" {
    var transition: animation.Transition = .{};
    transition.setShown(true, 1_000_000);
    const opening = transition.value(1_100_000);
    transition.setShown(false, 1_100_000);
    try std.testing.expectEqual(opening, transition.value(1_100_000));
    const closing = transition.value(1_150_000);
    transition.setShown(false, 1_150_000);
    try std.testing.expectEqual(@as(i64, 1_100_000), transition.started);
    transition.setShown(true, 1_150_000);
    try std.testing.expectEqual(closing, transition.value(1_150_000));
    try std.testing.expectEqual(@as(f64, 1), transition.value(1_400_000));
}

/// GNOME 51 overview geometry and unaligned window layout (workspace.js).
const picker = struct {
    const Geometry = struct {
        strip_y: f64,
        strip_height: f64,
        thumbnail_width: f64,
        thumbnail_height: f64,
        stage_y: f64,
        stage_height: f64,
        fn init(width: f64, height: f64, footer: f64, count: usize) Geometry {
            const spacing = @round(height * 0.02);
            const strip_height = @min(height * 0.05, @max(0, width - 12 - @as(f64, @floatFromInt(count -| 1)) * 6) / @as(f64, @floatFromInt(@max(1, count))) * height / @max(1, width) + 12);
            const thumbnail_height = @max(1, @round(strip_height - 12));
            const strip_y = 55 + @round(spacing * 0.6);
            const stage_y = strip_y + strip_height + @round(spacing * 0.4);
            return .{ .strip_y = strip_y, .strip_height = strip_height, .thumbnail_width = @round(thumbnail_height * width / @max(1, height)), .thumbnail_height = thumbnail_height, .stage_y = stage_y, .stage_height = @max(1, @round(height - footer - spacing - stage_y)) };
        }
    };

    const Item = struct {
        geometry: Rect,
        index: usize,
        slot: Rect = .{},
        scale: f64 = 1,
        fn vertical(_: void, l: Item, r: Item) bool {
            return l.geometry.y + l.geometry.h / 2 < r.geometry.y + r.geometry.h / 2;
        }
        fn horizontal(_: void, l: Item, r: Item) bool {
            return l.geometry.x + l.geometry.w / 2 < r.geometry.x + r.geometry.w / 2;
        }
    };
    const Row = struct { start: usize, end: usize, width: f64 = 0, height: f64 = 0 };
    const Candidate = struct { scale: f64, space: f64, height: f64 };
    const Layout = struct {
        items: std.ArrayList(Item) = .empty,
        rows: std.ArrayList(Row) = .empty,
        fn deinit(self: *Layout, allocator: std.mem.Allocator) void {
            self.items.deinit(allocator);
            self.rows.deinit(allocator);
        }
        fn candidate(self: *Layout, allocator: std.mem.Allocator, n: usize, area: Rect) !Candidate {
            self.rows.clearRetainingCapacity();
            std.mem.sort(Item, self.items.items, {}, Item.vertical);
            var total: f64 = 0;
            for (self.items.items) |item| total += item.geometry.w * item.scale;
            const ideal = total / @as(f64, @floatFromInt(n));
            var cursor: usize = 0;
            var grid_width: f64 = 0;
            var grid_height: f64 = 0;
            var max_columns: usize = 1;
            for (0..n) |i| {
                var row: Row = .{ .start = cursor, .end = cursor };
                while (cursor < self.items.items.len) : (cursor += 1) {
                    const item = self.items.items[cursor];
                    const w = item.geometry.w * item.scale;
                    row.height = @max(row.height, item.geometry.h * item.scale);
                    if (row.width + w <= ideal or @abs(1 - (row.width + w) / ideal) < @abs(1 - row.width / ideal) or i == n - 1) {
                        row.width += w;
                        row.end = cursor + 1;
                    } else break;
                }
                std.mem.sort(Item, self.items.items[row.start..row.end], {}, Item.horizontal);
                if (row.width > grid_width) {
                    grid_width = row.width;
                    max_columns = row.end - row.start;
                }
                grid_height += row.height;
                try self.rows.append(allocator, row);
            }
            const hs = @as(f64, @floatFromInt(max_columns -| 1)) * 32;
            const vs = @as(f64, @floatFromInt(n - 1)) * 32;
            const scale = @max(0, @min(0.95, @min((area.w - hs) / @max(1, grid_width), (area.h - vs) / @max(1, grid_height))));
            return .{ .scale = scale, .space = (grid_width * scale + hs) * (grid_height * scale + vs) / (area.w * area.h), .height = grid_height * scale };
        }
        fn compute(self: *Layout, allocator: std.mem.Allocator, monitor_height: f64, workarea: Rect, area: Rect) !void {
            if (self.items.items.len == 0) return;
            for (self.items.items) |*item| item.scale = 1.5 - 0.5 * item.geometry.h / monitor_height;
            var best: Candidate = undefined;
            var best_rows: usize = 1;
            var last_columns: usize = 0;
            var n: usize = 1;
            while (n <= self.items.items.len) : (n += 1) {
                const columns = (self.items.items.len + n - 1) / n;
                if (columns == last_columns) break;
                const next = try self.candidate(allocator, n, workarea);
                if (n > 1) {
                    const better = if (next.scale > best.scale and next.space > best.space) true else if (next.scale > best.scale) next.scale - best.scale > (next.space - best.space) * 0.1 else if (next.space > best.space) (next.space - best.space) * 0.1 > next.scale - best.scale else false;
                    if (!better) break;
                }
                best = next;
                best_rows = n;
                last_columns = columns;
            }
            best = try self.candidate(allocator, best_rows, workarea);
            const vs = @as(f64, @floatFromInt(best_rows - 1)) * 32;
            const vertical_scale = @min(1, @max(0, area.h - vs) / @max(1, best.height));
            var compensation: f64 = 0;
            for (self.rows.items) |row| {
                const hs = @as(f64, @floatFromInt((row.end - row.start) -| 1)) * 32;
                const horizontal_scale = @min(1, @max(0, area.w - hs) / @max(1, row.width * best.scale));
                compensation += @max(0, vertical_scale - horizontal_scale) * row.height * best.scale;
            }
            var y: f64 = 0;
            for (self.rows.items) |row| {
                const hs = @as(f64, @floatFromInt((row.end - row.start) -| 1)) * 32;
                const extra = @min(vertical_scale, @min(1, @max(0, area.w - hs) / @max(1, row.width * best.scale)));
                var x = area.x + @max(0, area.w - (row.width * best.scale * extra + hs)) / 2;
                const row_y = area.y + @max(0, area.h - (best.height + vs)) / 2 + y + compensation / 2;
                const row_height = row.height * best.scale * extra;
                for (self.items.items[row.start..row.end]) |*item| {
                    const s = best.scale * item.scale * extra;
                    const cw = item.geometry.w * s;
                    const ch = item.geometry.h * s;
                    const w = item.geometry.w * @min(s, 0.95);
                    const h = item.geometry.h * @min(s, 0.95);
                    item.slot = .{ .x = @floor(x + (cw - w) / 2), .y = @floor(row_y + (if (best_rows == 1) (row_height - h) / 2 else row_height - ch)), .w = w, .h = h };
                    x += cw + 32;
                }
                y += row_height + 32;
            }
        }
    };
};

// Frozen measurements from GNOME Shell 50.4's headless test tool, at scale 1.
test "small windows never enlarge past GNOME's preview cap" {
    const allocator = std.testing.allocator;
    var layout: picker.Layout = .{};
    defer layout.deinit(allocator);
    try layout.items.append(allocator, .{ .geometry = .{ .w = 200, .h = 160 }, .index = 0 });
    try layout.compute(allocator, 1080, .{ .w = 1728, .h = 1048 }, .{ .w = 1298, .h = 787 });
    try std.testing.expectApproxEqAbs(@as(f64, 190), layout.items.items[0].slot.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f64, 152), layout.items.items[0].slot.h, 0.01);
}

// GNOME Shell 51.0, 1728x1080, 32px panel and 112px dash; four maximized clients.
test "overview geometry remains finite for an unconfigured or tiny output" {
    for ([_][2]f64{ .{ 0, 0 }, .{ 1, 1 }, .{ 12, 20 } }) |size| {
        const geometry = picker.Geometry.init(size[0], size[1], 112, 4);
        for ([_]f64{ geometry.strip_y, geometry.strip_height, geometry.thumbnail_width, geometry.thumbnail_height, geometry.stage_y, geometry.stage_height }) |value| try std.testing.expect(std.math.isFinite(value));
        try std.testing.expect(geometry.strip_height >= 0);
        try std.testing.expect(geometry.stage_height >= 1);
    }
}
