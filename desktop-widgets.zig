//! Panel data and actions, with shared native popup controllers.
const std = @import("std");
const panel_data = @import("desktop-panel-data.zig");
const power_backend = @import("desktop-power.zig");
const raster = @import("desktop-raster.zig");
const popup = @import("desktop-popup.zig");
const wire = @import("desktop-surface.zig");
const quick = @import("desktop-quick-settings.zig");
const mainloop = @import("desktop-loop");
const DateTime = @import("desktop-datetime.zig").DateTime;
pub const native = @import("desktop-panel-view.zig");
const Resources = @import("desktop-resources.zig").Resources;
const notifications = @import("desktop-notifications.zig");
pub const Options = struct {
    kind: []const u8 = "indicator",
    source: []const u8 = "",
    /// The sysfs and state trees power profiles change; fixtures substitute their own.
    power: power_backend.Backend = .{},
};
pub const Module = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    /// Set by the panel when the session can refresh usage readings.
    refresh: ?Refresh = null,
    resources: *Resources,
    dead: i32 = 0,
    monitors: i32 = 0,
    status: i32 = 0,
    date_controls: ?*date_menu.Controls = null,
    /// The session's notification history, for a clock's calendar.
    notices: ?*notifications.Service = null,
    history_listener: notifications.Listener = undefined,
    history_idle: u32 = 0,
    source: []const u8 = "",
    clock_timer: u32 = 0,
    power_timer: u32 = 0,
    quick: ?*quick.Controls = null,
    power: power_backend.Backend = .{},
    usage_menu: ?*UsagePopup = null,
    view: native.View,
    usage: native.Usage,
    tooltip: ?[]u8 = null,
    on_redraw: ?*const fn (?*anyopaque) void = null,
    redraw_context: ?*anyopaque = null,
};

/// Native popup controller using the module's existing usage view.
pub const UsagePopup = struct {
    module: *Module,
    popup: popup.Host = undefined,

    fn create(module: *Module) !*UsagePopup {
        const self = try module.allocator.create(UsagePopup);
        self.* = .{ .module = module };
        self.popup = .{
            .allocator = module.allocator,
            .io = module.io,
            .environ = module.environ,
            .loop = module.loop,
            .context = self,
            .namespace = "desktop-usage",
            .partial = true, // Draws only through blit.
            .paint = &draw,
            .input = .{ .button = &button, .motion = &motion, .leave = &leave, .symbol = &key },
            .dismiss = &dismiss,
        };
        return self;
    }
    fn destroy(self: *UsagePopup) void {
        self.popup.deinit();
        self.module.allocator.destroy(self);
    }
    pub fn show(self: *UsagePopup, global_x: i32, global_y: i32) !void {
        try self.popup.prepare(global_x, global_y);
        const view = &self.module.usage;
        try view.prepare(self.module.allocator, self.popup.surface.?.output.scale);
        view.pressed = false;
        view.hovered = false;
        view.keyboard_focus = true;
        self.popup.place(view.width, view.height);
        try self.popup.show();
    }
    pub fn hide(self: *UsagePopup) void {
        self.popup.hide();
        self.module.usage.pressed = false;
        self.module.usage.hovered = false;
    }
    fn redraw(self: *UsagePopup) void {
        self.popup.redraw();
    }
    fn dismiss(ptr: ?*anyopaque) void {
        @as(*UsagePopup, @ptrCast(@alignCast(ptr))).hide();
    }
    fn draw(ptr: ?*anyopaque, target: wire.Pixels) void {
        const self: *UsagePopup = @ptrCast(@alignCast(ptr));
        self.paint(target) catch |err| {
            std.log.err("Usage paint: {s}", .{@errorName(err)});
            self.popup.requestHide();
        };
    }
    fn paint(self: *UsagePopup, target: wire.Pixels) !void {
        const view = &self.module.usage;
        try view.prepare(self.module.allocator, self.popup.surface.?.buffer_scale);
        view.paint(try self.popup.canvas(view.width, view.height));
        try self.popup.blit(target);
    }
    fn onRefresh(self: *const UsagePopup, x: f64, y: f64) bool {
        const local = self.popup.point(x, y);
        return self.module.usage.refreshRect().contains(local.x, local.y);
    }
    fn button(ptr: ?*anyopaque, _: *wire.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
        const self: *UsagePopup = @ptrCast(@alignCast(ptr));
        if (!self.popup.visible or self.popup.close_idle != 0 or code != 272) return;
        if (pressed and !self.popup.contains(x, y)) {
            self.popup.requestHide();
            return;
        }
        const view = &self.module.usage;
        const hit = self.onRefresh(x, y);
        if (pressed) {
            view.keyboard_focus = false;
            view.pressed = view.enabled and hit;
        } else {
            const activate = view.pressed and hit;
            view.pressed = false;
            if (activate) usage_refresh(self.module);
        }
        self.redraw();
    }
    fn motion(ptr: ?*anyopaque, _: *wire.Surface, x: f64, y: f64) void {
        const self: *UsagePopup = @ptrCast(@alignCast(ptr));
        if (!self.popup.visible or self.popup.close_idle != 0) return;
        const hovered = self.onRefresh(x, y);
        if (self.module.usage.hovered != hovered) {
            self.module.usage.hovered = hovered;
            self.redraw();
        }
    }
    fn leave(ptr: ?*anyopaque, _: *wire.Surface) void {
        const self: *UsagePopup = @ptrCast(@alignCast(ptr));
        self.module.usage.hovered = false;
        self.redraw();
    }
    fn key(ptr: ?*anyopaque, _: *wire.Surface, symbol: u32, _: u32, pressed: bool) bool {
        return !pressed or @as(*UsagePopup, @ptrCast(@alignCast(ptr))).handleKey(symbol);
    }
    pub fn handleKey(self: *UsagePopup, symbol: u32) bool {
        if (!self.popup.visible or self.popup.close_idle != 0) return true;
        switch (symbol) {
            0xff1b => self.popup.requestHide(),
            0xff09, 0xfe20 => self.module.usage.keyboard_focus = true,
            0xff0d, 0xff8d, 0x20 => usage_refresh(self.module),
            else => return false,
        }
        self.redraw();
        return true;
    }
};

fn destroy(m: *Module) void {
    if (m.tooltip) |text| m.allocator.free(text);
    m.view.deinit(m.allocator);
    m.usage.deinit(m.allocator);
    m.allocator.destroy(m);
}
pub fn apply_power_state(m: *Module, state: power_backend.State) void {
    if (m.quick) |controls| {
        controls.setPowerState(state);
        const available = state.available[0] or state.available[1] or state.available[2];
        if (!available) controls.setMessage("Power profiles unavailable") else if (std.mem.eql(u8, controls.view.model.message.slice(), "Power profiles unavailable")) controls.setMessage("");
    }
}
pub fn update_power(m: *Module) void {
    apply_power_state(m, m.power.inspect(m.allocator, m.io));
}
fn refresh_power(m: *Module) bool {
    if (m.dead != 0) return false;
    update_power(m);
    return true;
}
fn native_profile_selected(data: ?*anyopaque, index: usize) void {
    const profiles = comptime std.meta.tags(power_backend.Profile);
    if (index < profiles.len) select_power(@as(*Module, @ptrCast(@alignCast(data))), profiles[index]);
}
/// The session has write access to the profile controls (see desktop.nix), so a
/// change is a few direct sysfs writes rather than a privileged helper.
fn select_power(m: *Module, profile: power_backend.Profile) void {
    if (m.dead != 0) return;
    const controls = m.quick orelse return;
    if (m.power.set(m.allocator, m.io, profile)) {
        controls.setMessage("");
    } else |err| {
        std.log.err("power profile {s}: {s}", .{ @tagName(profile), @errorName(err) });
        var buffer: [128]u8 = undefined;
        controls.setMessage(std.fmt.bufPrint(&buffer, "Could not change the power profile ({s})", .{@errorName(err)}) catch "Could not change the power profile");
    }
    update_power(m);
}
pub fn update_clock(m: *Module) bool {
    var buffer: [64]u8 = undefined;
    if (DateTime.now(m.io, m.resources.localZone())) |now| if (now.format(&buffer, "%b %-d\u{2002}%H:%M")) |label| {
        if (!std.mem.eql(u8, m.view.clock.value, label)) {
            m.view.clock.set(m.allocator, label);
            resize(m);
        }
    } else |_| {} else |_| {}
    if (m.date_controls) |controls| controls.tick();
    return true;
}
pub fn make_calendar(m: *Module) callconv(.c) void {
    m.date_controls = date_menu.Controls.create(m.allocator, m.io, m.environ, m.loop, m.resources, .{
        .context = m,
        .clear = &history_clear,
        .dismiss = &history_dismiss,
        .activate = &history_activate,
        .closed = &calendar_closed,
    }) catch @panic("cannot create date menu");
}
pub fn historyOpen(m: *Module, open: bool) void {
    if (open) history_reload(m);
    if (m.dead == 0) if (m.notices) |notices| notices.setCalendarOpen(open);
}
fn calendar_closed(data: ?*anyopaque) void {
    const m: *Module = @ptrCast(@alignCast(data));
    if (m.dead == 0) if (m.notices) |notices| notices.setCalendarOpen(false);
}
fn history_clear(data: ?*anyopaque) void {
    const m: *Module = @ptrCast(@alignCast(data));
    if (m.notices) |notices| notices.clear();
}
fn history_dismiss(data: ?*anyopaque, id: u32) void {
    const m: *Module = @ptrCast(@alignCast(data));
    if (m.notices) |notices| notices.dismiss(id);
}
fn history_activate(data: ?*anyopaque, id: u32, key: []const u8) void {
    const m: *Module = @ptrCast(@alignCast(data));
    if (m.notices) |notices| notices.activate(id, key);
}
/// Reloads after the change finishes, as the change may come from this calendar's own click.
fn history_changed(data: ?*anyopaque) void {
    const m: *Module = @ptrCast(@alignCast(data));
    if (m.dead == 0 and m.history_idle == 0) m.history_idle = m.loop.idle(m, history_pending);
}
fn history_pending(m: *Module) bool {
    m.history_idle = 0;
    history_reload(m);
    return false;
}
fn history_reload(m: *Module) void {
    if (m.dead != 0) return;
    const notices = m.notices orelse return;
    const controls = m.date_controls orelse return;
    const items = notices.history(m.allocator) catch return;
    defer m.allocator.free(items);
    controls.load(items, notices.revision());
}
/// Gives a clock its calendar's notification history; the session calls it once after `init`.
pub fn attachNotifications(m: *Module, notices: *notifications.Service) void {
    if (m.date_controls == null) return;
    m.notices = notices;
    m.history_listener = .{ .context = m, .changed = &history_changed };
    notices.subscribe(&m.history_listener);
}
pub fn usage_refresh(m: *Module) void {
    const source = m.source;
    if (m.dead != 0 or !m.usage.enabled or !panel_data.isUsage(source)) return;
    const refresh = m.refresh orelse return;
    m.usage.enabled = false;
    m.usage.checked.set(m.allocator, "Refreshing…");
    if (m.usage_menu) |menu| menu.redraw();
    if (m.on_redraw) |cb| cb(m.redraw_context);
    refresh.call(refresh.context, source);
}
pub fn make_usage_menu(m: *Module) callconv(.c) void {
    m.usage_menu = UsagePopup.create(m) catch @panic("cannot create usage popup");
}
/// The remaining percent of a usage window, if it is a number.
pub fn windowPercent(window: panel_data.Window) ?f64 {
    const percent = window.percent orelse return null;
    return if (std.math.isFinite(percent)) std.math.clamp(percent, 0, 100) else null;
}
/// Shows the 5-hour and weekly windows as the view's pace bars.
pub fn setWindows(view: *native.View, windows: []const panel_data.Window) void {
    for (0..2) |i| {
        const window: panel_data.Window = if (i < windows.len) windows[i] else .{};
        view.window_percent[i] = windowPercent(window);
        view.window_pace[i] = if (view.window_percent[i] != null) window.pace else null;
    }
}
pub fn update_usage(m: *Module, content: panel_data.Update) void {
    setWindows(&m.view, content.windows);
    setUsage(m.allocator, &m.usage, content);
    if (m.usage_menu) |menu| menu.redraw();
}
/// Fills the usage popup from a reading and enables its refresh button.
pub fn setUsage(allocator: std.mem.Allocator, usage: *native.Usage, content: panel_data.Update) void {
    for (0..2) |i| {
        const window: panel_data.Window = if (i < content.windows.len) content.windows[i] else .{};
        const percent = windowPercent(window);
        var buffer: [64]u8 = undefined;
        const label = if (percent) |value| std.fmt.bufPrint(&buffer, "{d:.1}% remaining", .{value}) catch "—" else "—";
        usage.percent[i].set(allocator, label);
        usage.values[i] = percent orelse 0;
        usage.pace[i] = if (percent != null) window.pace else null;
        usage.reset[i].set(allocator, window.reset);
    }
    usage.checked.set(allocator, if (content.checked.len != 0) content.checked else "Checked: —");
    usage.error_label.set(allocator, content.@"error");
    usage.enabled = true;
}
fn update_items(m: *Module, items: []const panel_data.Item) void {
    setItems(m.allocator, &m.view, items);
}
pub fn setItems(allocator: std.mem.Allocator, view: *native.View, items: []const panel_data.Item) void {
    for (&view.items, 0..) |*item, i| {
        item.visible = i < items.len;
        if (!item.visible) continue;
        const value = items[i];
        item.setIcon(allocator, value.icon);
        item.label.set(allocator, value.text);
        item.tooltip.set(allocator, value.tooltip);
        item.action = value.action;
    }
}

/// Appends a monitor sample to a graph's history; false if it was already shown.
pub fn update_graph(allocator: std.mem.Allocator, g: *native.Graph, graph: panel_data.Graph) bool {
    g.tooltip.set(allocator, graph.tooltip);
    if (graph.sequence == g.sequence) return false;
    g.sequence = graph.sequence;
    g.series = @intCast(@min(graph.values.len, 5));
    if (g.series == 0) return true;
    g.maximum = graph.maximum;
    g.autoscale = @intFromBool(g.maximum <= 0);
    if (g.count == 100) {
        for (0..5) |row| {
            for (0..99) |col| g.history[row][col] = g.history[row][col + 1];
        }
        g.count -= 1;
    }
    var total: f64 = 0;
    for (0..g.series) |i| {
        const val = graph.values[i];
        total += if (std.math.isFinite(val)) @max(0, val) else 0;
        g.history[i][g.count] = total;
        g.colors[i] = raster.hex(if (i < graph.colors.len) graph.colors[i] else 0xffffff);
    }
    g.count += 1;
    return true;
}

pub fn update(m: *Module, value: panel_data.Update) void {
    var changed = m.monitors == 0;
    if (m.monitors != 0) {
        if (value.monitors) |graphs| for (graphs[0..@min(3, graphs.len)], 0..) |graph, i| {
            if (update_graph(m.allocator, &m.view.graphs[i], graph)) changed = true;
        };
    } else if (value.items) |items| update_items(m, items);
    if (m.tooltip) |text| m.allocator.free(text);
    m.tooltip = m.allocator.dupe(u8, value.tooltip) catch null;
    if (m.view.usage) update_usage(m, value);
    if (changed) resize(m);
}

test "monitor polling updates tooltips without repainting unchanged graph samples" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const Counter = struct {
        fn redraw(ptr: ?*anyopaque) void {
            const count: *usize = @ptrCast(@alignCast(ptr.?));
            count.* += 1;
        }
    };
    var redraws: usize = 0;
    var resources: Resources = .init(std.testing.allocator, std.testing.io, environ);
    defer resources.deinit();
    var module: Module = .{ .allocator = std.testing.allocator, .io = std.testing.io, .environ = environ, .loop = loop, .resources = &resources, .monitors = 1, .usage = .{ .resources = &resources, .renderer = .{ .resources = &resources } }, .view = .{ .resources = &resources, .renderer = .{ .resources = &resources }, .monitors = true }, .on_redraw = &Counter.redraw, .redraw_context = &redraws };
    defer module.view.deinit(std.testing.allocator);
    defer if (module.tooltip) |text| std.testing.allocator.free(text);
    var graph: panel_data.Graph = .{ .values = &.{10}, .sequence = 1, .maximum = 100, .tooltip = "first" };
    update(&module, .{ .monitors = &.{graph} });
    try std.testing.expectEqual(@as(usize, 1), redraws);
    graph.tooltip = "new tooltip";
    update(&module, .{ .monitors = &.{graph} });
    try std.testing.expectEqual(@as(usize, 1), redraws);
    try std.testing.expectEqualStrings("new tooltip", module.view.graphs[0].tooltip.value);
    graph.sequence += 1;
    update(&module, .{ .monitors = &.{graph} });
    try std.testing.expectEqual(@as(usize, 2), redraws);
    try std.testing.expectEqual(@as(u32, 2), module.view.graphs[0].count);
}
fn initCommon(m: *Module, options: Options, devices: ?*@import("desktop-devices.zig").Service) void {
    if (m.monitors != 0) {
        resize(m);
    } else if (m.view.usage) {
        const icon = panel_data.usageIcon(options.source);
        update_items(m, &.{.{ .icon = icon, .text = if (icon.len == 0) "Codex…" else "…" }});
        m.tooltip = std.fmt.allocPrint(m.allocator, "Loading {s} usage…", .{panel_data.usageName(options.source)}) catch null;
        m.usage.checked.set(m.allocator, "Loading…");
        make_usage_menu(m);
    } else if (m.status != 0) {
        m.quick = quick.Controls.createWithDevices(m.allocator, m.io, m.environ, m.loop, m.resources, devices);
        const controls = m.quick.?;
        controls.profile_context = m;
        controls.profile_selected = &native_profile_selected;
        update_power(m);
        m.power_timer = m.loop.timeoutSeconds(2, m, refresh_power);
    } else if (std.mem.eql(u8, options.kind, "clock")) {
        make_calendar(m);
        _ = update_clock(m);
        m.clock_timer = m.loop.timeoutSeconds(1, m, update_clock);
    }
    resize(m);
    m.source = options.source;
}
pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, options: Options, devices: ?*@import("desktop-devices.zig").Service, on_redraw: ?*const fn (?*anyopaque) void, redraw_context: ?*anyopaque) *Module {
    const m = allocator.create(Module) catch @panic("out of memory");
    m.* = .{
        .allocator = allocator,
        .io = io,
        .environ = environ,
        .loop = loop,
        .resources = resources,
        .power = options.power,
        .monitors = @intFromBool(std.mem.eql(u8, options.kind, "monitors")),
        .status = @intFromBool(std.mem.eql(u8, options.source, "status")),
        .usage = .{ .resources = resources, .renderer = .{ .resources = resources } },
        .view = .{ .resources = resources, .renderer = .{ .resources = resources }, .monitors = std.mem.eql(u8, options.kind, "monitors"), .status = std.mem.eql(u8, options.source, "status"), .activities = std.mem.eql(u8, options.kind, "activities"), .usage = panel_data.isUsage(options.source), .disk = std.mem.eql(u8, options.source, "disk") },
        .on_redraw = on_redraw,
        .redraw_context = redraw_context,
    };
    initCommon(m, options, devices);
    return m;
}

test "usage indicators are visible before either collector returns" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    var resources: Resources = .init(std.testing.allocator, std.testing.io, environ);
    defer resources.deinit();
    const codex = init(std.testing.allocator, std.testing.io, environ, loop, &resources, .{ .source = "codex" }, null, null, null);
    defer deinit(codex);
    const claude = init(std.testing.allocator, std.testing.io, environ, loop, &resources, .{ .source = "claude" }, null, null, null);
    defer deinit(claude);

    update(claude, .{ .items = &.{.{ .text = "72%" }} });
    try std.testing.expectEqualStrings("72%", claude.view.items[0].label.value);
    try std.testing.expect(codex.view.items[0].visible);
    try std.testing.expectEqualStrings("Loading Codex usage…", codex.tooltip.?);
    try std.testing.expectEqualStrings("Loading…", codex.usage.checked.value);
    try std.testing.expect(!codex.usage.enabled);

    update(codex, .{ .items = &.{.{ .text = "54%" }}, .windows = &.{ .{ .percent = 54, .pace = 45 }, .{ .percent = 93, .pace = 62 } } });
    try std.testing.expectEqualStrings("54%", codex.view.items[0].label.value);
    try std.testing.expect(codex.usage.enabled);
    try std.testing.expectEqual(@as(?f64, 54), codex.view.window_percent[0]);
    try std.testing.expectEqual(@as(?f64, 45), codex.view.window_pace[0]);
    try std.testing.expectEqual(@as(?f64, 93), codex.view.window_percent[1]);
    try std.testing.expectEqual(@as(?f64, 62), codex.view.window_pace[1]);

    update(codex, .{ .items = &.{.{ .text = "—" }}, .windows = &.{} });
    try std.testing.expectEqual(@as(?f64, null), codex.view.window_percent[1]);
    try std.testing.expectEqual(@as(?f64, null), codex.view.window_pace[1]);
    try std.testing.expectEqual(@as(?f64, null), codex.view.window_percent[0]);
}

pub fn deinit(m: *Module) void {
    if (m.notices) |notices| {
        // Closing a clock during panel/output teardown must restore banners.
        if (m.date_controls.?.popup.visible) notices.setCalendarOpen(false);
        notices.unsubscribe(&m.history_listener);
        m.notices = null;
    }
    m.dead = 1;
    if (m.history_idle != 0) _ = m.loop.remove(m.history_idle);
    m.history_idle = 0;
    if (m.clock_timer != 0) {
        _ = m.loop.remove(m.clock_timer);
    }
    if (m.date_controls) |controls| controls.destroy();
    m.date_controls = null;
    if (m.usage_menu) |menu| menu.destroy();
    m.usage_menu = null;
    if (m.quick) |controls| controls.deinit();
    if (m.power_timer != 0) _ = m.loop.remove(m.power_timer);
    destroy(m);
}

/// How a usage widget asks the session's collectors for a fresh reading;
/// called on the main loop's thread.
pub const Refresh = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, []const u8) void,
};

fn resize(m: *Module) void {
    m.view.prepare(m.allocator, @max(1, m.view.scale), 32) catch |err| {
        std.log.err("panel layout: {s}", .{@errorName(err)});
        return;
    };
    if (m.on_redraw) |cb| cb(m.redraw_context);
}
pub fn setOverviewState(m: *Module, active: bool, workspace_count: u8, workspace_active: u8) void {
    const changed = m.view.overview != active or m.view.workspace_count != workspace_count or m.view.workspace_active != workspace_active;
    m.view.overview = active;
    m.view.workspace_count = workspace_count;
    m.view.workspace_active = workspace_active;
    if (changed) if (m.on_redraw) |cb| cb(m.redraw_context);
}

// Native Wayland calendar and notification-history popup.
const date_menu = struct {
    const keyboard = @import("desktop-keyboard.zig");
    const calendar_view = @import("desktop-date-menu-view.zig");
    pub const Callbacks = struct {
        context: ?*anyopaque,
        clear: *const fn (?*anyopaque) void,
        dismiss: *const fn (?*anyopaque, u32) void,
        activate: *const fn (?*anyopaque, u32, []const u8) void,
        closed: ?*const fn (?*anyopaque) void = null,
    };

    pub const Controls = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        popup: popup.Host = undefined,
        view: calendar_view.View,
        callbacks: Callbacks,
        pointer_x: f64 = 0,
        pointer_y: f64 = 0,
        scroll_grab: ?f64 = null,

        pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, callbacks: Callbacks) !*Controls {
            const self = try allocator.create(Controls);
            errdefer allocator.destroy(self);
            var view = try calendar_view.View.init(allocator, io, resources);
            errdefer view.deinit();
            try view.prepare(1);
            self.* = .{ .allocator = allocator, .io = io, .view = view, .callbacks = callbacks };
            self.popup = .{
                .allocator = allocator,
                .io = io,
                .environ = environ,
                .loop = loop,
                .context = self,
                .namespace = "desktop-date-menu",
                .partial = true, // Draws only through blit.
                .paint = &draw,
                .input = .{ .motion = &motion, .button = &button, .leave = &leave, .symbol = &key, .scroll = &scroll },
                .dismiss = &dismiss,
            };
            return self;
        }
        pub fn destroy(self: *Controls) void {
            self.popup.deinit();
            self.view.deinit();
            self.allocator.destroy(self);
        }
        pub fn show(self: *Controls, global_x: i32, global_y: i32) !void {
            try self.popup.prepare(global_x, global_y);
            self.popup.place(self.view.width, self.view.height);
            try self.popup.show();
        }
        pub fn hide(self: *Controls) void {
            const was_visible = self.popup.visible;
            self.scroll_grab = null;
            self.view.pressed = .none;
            self.view.hover = .none;
            self.popup.hide();
            if (was_visible) if (self.callbacks.closed) |callback| callback(self.callbacks.context);
        }
        fn requestHide(self: *Controls) void {
            self.popup.requestHide();
        }
        fn dismiss(ptr: ?*anyopaque) void {
            @as(*Controls, @ptrCast(@alignCast(ptr))).hide();
        }
        pub fn reset(self: *Controls) void {
            self.view.navigate(0);
            self.view.prepare(self.scale()) catch |err| return self.failed(err);
            self.view.focus = .{ .day = self.view.selectedIndex() };
            self.view.keyboard_focus = true;
            self.redraw();
        }
        pub fn load(self: *Controls, notices: []const calendar_view.banner.Data, revision: u64) void {
            self.view.load(notices, revision) catch |err| return self.failed(err);
            self.redraw();
        }
        pub fn tick(self: *Controls) void {
            if (!self.popup.visible) return;
            if (self.popup.client.?.failed or self.popup.surface == null or self.popup.surface.?.role == null) {
                self.requestHide();
                return;
            }
            if (self.view.minute != @divTrunc(std.Io.Clock.real.now(self.io).toMicroseconds(), 60_000_000)) self.redraw();
        }
        fn redraw(self: *Controls) void {
            self.popup.redraw();
        }
        fn scale(self: *const Controls) u32 {
            return if (self.popup.surface) |surface| surface.output.scale else 1;
        }
        fn failed(self: *Controls, err: anyerror) void {
            std.log.err("date menu: {s}", .{@errorName(err)});
            if (self.popup.visible) self.requestHide();
        }
        fn deliver(self: *Controls, value: calendar_view.Effect) void {
            switch (value) {
                .none => {},
                .clear => self.callbacks.clear(self.callbacks.context),
                .dismiss => |id| self.callbacks.dismiss(self.callbacks.context, id),
                .activate => |action| self.callbacks.activate(self.callbacks.context, action.id, action.key),
            }
        }
        pub fn activate(self: *Controls, target: calendar_view.Target) void {
            const effect = self.view.activate(target) catch |err| return self.failed(err);
            self.redraw();
            self.deliver(effect);
        }
        pub fn handleKey(self: *Controls, symbol: u32, modifiers: u32) bool {
            if (self.popup.close_idle != 0) return true;
            if (symbol == 0xff1b) {
                self.requestHide();
                return true;
            }
            switch (symbol) {
                0xff09, 0xfe20, 0xff0d, 0xff8d, 0x20, 0xff55, 0xff56, 0xff50, 0xff51, 0xff52, 0xff53, 0xff54 => {},
                else => return false,
            }
            const effect = self.view.key(symbol, modifiers & keyboard.shift != 0) catch |err| {
                self.failed(err);
                return true;
            };
            self.redraw();
            self.deliver(effect);
            return true;
        }
        fn draw(ptr: ?*anyopaque, target: wire.Pixels) void {
            const self: *Controls = @ptrCast(@alignCast(ptr));
            self.paint(target) catch |err| self.failed(err);
        }
        fn paint(self: *Controls, target: wire.Pixels) !void {
            try self.view.prepare(self.popup.surface.?.buffer_scale);
            try self.view.paint(try self.popup.canvas(self.view.width, self.view.height));
            try self.popup.blit(target);
        }
        fn point(self: *Controls, x: f64, y: f64) void {
            const local = self.popup.point(x, y);
            self.pointer_x = local.x;
            self.pointer_y = local.y;
        }
        fn button(ptr: ?*anyopaque, _: *wire.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
            if (code != 272) return;
            const self: *Controls = @ptrCast(@alignCast(ptr));
            if (!self.popup.visible or self.popup.close_idle != 0) return;
            if (pressed and !self.popup.contains(x, y)) {
                self.requestHide();
                return;
            }
            self.point(x, y);
            if (pressed) {
                self.view.keyboard_focus = false;
                self.view.hover = self.view.hit(self.pointer_x, self.pointer_y);
                self.view.pressed = self.view.hover;
                if (self.view.pressed != .none) self.view.focus = self.view.pressed;
                if (self.view.pressed == .scrollbar) {
                    const thumb = self.view.scrollbarRect();
                    self.scroll_grab = if (self.pointer_y >= thumb.y and self.pointer_y < thumb.y + thumb.height) self.pointer_y - thumb.y else thumb.height / 2;
                    self.view.dragScroll(self.pointer_y, self.scroll_grab.?);
                }
            } else {
                if (self.scroll_grab != null) {
                    self.scroll_grab = null;
                    self.view.pressed = .none;
                    self.redraw();
                    return;
                }
                const target = self.view.pressed;
                self.view.pressed = .none;
                self.redraw();
                if (target != .none and std.meta.eql(target, self.view.hit(self.pointer_x, self.pointer_y))) self.activate(target);
                return;
            }
            self.redraw();
        }
        fn motion(ptr: ?*anyopaque, _: *wire.Surface, x: f64, y: f64) void {
            const self: *Controls = @ptrCast(@alignCast(ptr));
            if (!self.popup.visible or self.popup.close_idle != 0) return;
            self.point(x, y);
            const previous = self.view.hover;
            const previous_scroll = self.view.scroll;
            if (self.scroll_grab) |grab| self.view.dragScroll(self.pointer_y, grab);
            self.view.hover = self.view.hit(self.pointer_x, self.pointer_y);
            if (!std.meta.eql(previous, self.view.hover) or self.view.scroll != previous_scroll) self.redraw();
        }
        fn leave(ptr: ?*anyopaque, _: *wire.Surface) void {
            const self: *Controls = @ptrCast(@alignCast(ptr));
            self.view.hover = .none;
            self.redraw();
        }
        fn key(ptr: ?*anyopaque, _: *wire.Surface, symbol: u32, modifiers: u32, pressed: bool) bool {
            return !pressed or @as(*Controls, @ptrCast(@alignCast(ptr))).handleKey(symbol, modifiers);
        }
        fn scroll(ptr: ?*anyopaque, _: *wire.Surface, axis: u32, amount: f64) void {
            const self: *Controls = @ptrCast(@alignCast(ptr));
            if (!self.popup.visible or self.popup.close_idle != 0 or axis != 0 or !self.view.historyRect().contains(self.pointer_x, self.pointer_y)) return;
            self.view.scrollBy(amount * 4);
            self.redraw();
        }
    };
};
