//! Native panel modules and popup checks on a private Wayland display.
const std = @import("std");
const Environment = @import("desktop").env.Environment;
const p = @import("desktop").widgets;
const decode = @import("desktop").decode;
const icons = @import("desktop").icons;
const mainloop = @import("desktop").mainloop;
const assert = std.debug.assert;
const fixture_util = @import("fixture-util.zig");
const eq = fixture_util.assertEq;
fn pumpEvents(io: std.Io, loop: *mainloop.MainLoop, milliseconds: i64) void {
    fixture_util.pumpFor(io, loop, milliseconds * 1000);
}
fn refresh(context: *anyopaque, kind: []const u8) void {
    assert(std.mem.eql(u8, kind, "codex"));
    const count: *usize = @ptrCast(@alignCast(context));
    count.* += 1;
}
fn clickControl(controls: *@import("desktop").quick.Controls, target: @import("desktop").quick.Target) void {
    const rect = (controls.view.item(target) orelse std.debug.panic("quick settings control {s} is not shown", .{@tagName(target)})).rect;
    controls.pointerButton(true, rect.x + rect.width / 2, rect.y + rect.height / 2);
    controls.pointerButton(false, rect.x + rect.width / 2, rect.y + rect.height / 2);
}
/// A private sysfs and state tree, so profile changes run the real backend without touching /sys.
fn powerTree(a: std.mem.Allocator, io: std.Io, environ: *Environment) !@import("desktop").power.Backend {
    const root = try @import("desktop").paths.createTemporaryDirectory(a, io, environ, "desktop-widgets-power-");
    const files = [_][2][]const u8{
        .{ "firmware/acpi/platform_profile_choices", "low-power balanced performance\n" },
        .{ "firmware/acpi/platform_profile", "balanced\n" },
        .{ "devices/system/cpu/cpufreq/policy0/energy_performance_available_preferences", "performance balance_performance power\n" },
        .{ "devices/system/cpu/cpufreq/policy0/energy_performance_preference", "balance_performance\n" },
        .{ "devices/system/cpu/cpufreq/policy0/scaling_driver", "acpi-cpufreq\n" },
    };
    for (files) |entry| {
        const name = try std.fs.path.join(a, &.{ root, entry[0] });
        defer a.free(name);
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(name).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = entry[1] });
    }
    const state = try std.fs.path.join(a, &.{ root, "state" });
    try std.Io.Dir.cwd().createDirPath(io, state);
    return .{ .root = root, .state = state };
}
fn savedProfile(a: std.mem.Allocator, io: std.Io, backend: @import("desktop").power.Backend) ![]const u8 {
    const name = try std.fs.path.join(a, &.{ backend.state, "profile" });
    return std.Io.Dir.cwd().readFileAlloc(io, name, a, .limited(64));
}
pub fn main(process_init: std.process.Init) !void {
    var process_environment: Environment = .init(process_init.gpa, process_init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var fixture_loop: mainloop.MainLoop = .init(process_init.gpa, process_init.io);
    defer fixture_loop.deinit();
    const loop = &fixture_loop;
    var resources: @import("desktop").Resources = .init(process_init.gpa, std.heap.page_allocator, process_init.io, environ);
    defer resources.deinit();
    // Resolve and decode the SVGs through the native icon loader.
    if (environ.get("DESKTOP_PANEL_ICON_PATH") != null) {
        for ([_][:0]const u8{
            "network-wireless-signal-good-symbolic",
            "battery-level-90-symbolic",
            "battery-level-50-charging-symbolic",
            "audio-volume-medium-symbolic",
            "microphone-sensitivity-high-symbolic",
            "microphone-sensitivity-muted-symbolic",
            "display-brightness-symbolic",
        }) |name| {
            for ([_]u32{ 1, 2 }) |scale| {
                const image = icons.load(&resources, process_init.gpa, name, 16, scale, null).?;
                assert(image.width > 0 and image.height > 0);
                decode.free(process_init.gpa, image);
            }
        }
    }
    const power_tree = try powerTree(process_init.arena.allocator(), process_init.io, environ);
    defer std.Io.Dir.cwd().deleteTree(process_init.io, power_tree.root) catch {};
    const status = p.init(process_init.gpa, process_init.io, environ, loop, &resources, .{ .source = "status", .power = power_tree }, null, null, null);
    assert(status.quick != null);
    const initial_network_title = status.quick.?.view.model.network_title;
    p.update(status, .{ .items = &.{ .{ .icon = "audio-volume-high-symbolic" }, .{ .icon = "battery-level-80-symbolic" } } });
    assert(status.view.items[0].visible and status.view.items[1].visible);
    p.update(status, .{ .items = &.{.{ .icon = "network-wired-symbolic", .tooltip = "Wired network" }} });
    // Collector tooltips must not overwrite the quick-settings connection name.
    assert(std.mem.eql(u8, status.quick.?.view.model.network_title.slice(), initial_network_title.slice()));
    assert(status.quick.?.view.item(.wifi).?.rect.height == 48);
    const controls = status.quick.?;
    assert(controls.view.model.power_state.active == .balanced);
    // A second panel borrows the same services and detaches independently.
    const peer = p.init(process_init.gpa, process_init.io, environ, loop, &resources, .{ .source = "status", .power = power_tree }, controls.devices, null, null);
    assert(peer.quick.?.devices == controls.devices);
    assert(controls.devices.subscribers.items.len == 2);
    p.deinit(peer);
    assert(controls.devices.subscribers.items.len == 1);
    p.apply_power_state(status, .{});
    assert(std.mem.eql(u8, controls.view.model.message.slice(), "Power profiles unavailable"));
    clickControl(controls, .profiles);
    assert(controls.view.item(.profile0) == null and controls.view.item(.profile1) == null);
    p.apply_power_state(status, .{ .available = .{ false, true, true }, .active = .balanced });
    assert(controls.view.item(.profile0) == null and controls.view.item(.profile1) != null);
    assert(std.mem.eql(u8, controls.view.item(.profile_toggle).?.subtitle, "Balanced"));
    p.update_power(status);
    // A click writes the controls and saves the choice before the tile refreshes.
    clickControl(controls, .profile0);
    assert(controls.view.model.power_state.active == .performance);
    assert(controls.view.model.message.len == 0);
    assert(std.mem.eql(u8, try savedProfile(process_init.arena.allocator(), process_init.io, power_tree), "performance"));
    // A failed change reports why and leaves the previous profile in place.
    const state = status.power.state;
    status.power.state = try std.fs.path.join(process_init.arena.allocator(), &.{ power_tree.root, "missing" });
    clickControl(controls, .profile2);
    status.power.state = state;
    assert(std.mem.startsWith(u8, controls.view.model.message.slice(), "Could not change the power profile"));
    assert(controls.view.model.power_state.active == .performance);
    clickControl(controls, .profiles);

    // Refreshing the tile must never launch another profile change, including
    // transitions between balanced (inactive) and either active toggle state.
    for ([_]?@import("desktop").power.Profile{ .performance, .balanced, .@"power-saver", .balanced, null }) |profile| {
        p.apply_power_state(status, .{ .available = .{ true, true, true }, .active = profile });
        assert(controls.view.item(.profile_toggle).?.active == (profile != null and profile.? != .balanced));
    }
    assert(std.mem.eql(u8, try savedProfile(process_init.arena.allocator(), process_init.io, power_tree), "performance"));
    // A toggle click changes the profile once.
    p.update_power(status);
    clickControl(controls, .profile_toggle);
    assert(!std.mem.eql(u8, try savedProfile(process_init.arena.allocator(), process_init.io, power_tree), "performance"));
    assert(controls.view.model.power_state.active != .performance);
    clickControl(controls, .dnd);
    assert(controls.view.model.dnd);
    clickControl(controls, .dnd);
    assert(!controls.view.model.dnd);
    // A timed pause turns banners off and shows when they come back.
    clickControl(controls, .dnd_menu);
    assert(controls.view.submenu == .dnd);
    clickControl(controls, .dnd1);
    assert(controls.view.submenu == .none and controls.view.model.dnd);
    assert(controls.dnd_until != 0 and controls.view.item(.dnd).?.subtitle.len > 0);
    // Turning it off by hand cancels the pending deadline.
    clickControl(controls, .dnd);
    assert(!controls.view.model.dnd and controls.dnd_until == 0);
    clickControl(controls, .profiles);
    assert(controls.view.submenu == .profiles);
    clickControl(controls, .network);
    assert(controls.view.submenu == .network and controls.view.item(.power_settings) == null);
    clickControl(controls, .network);
    assert(controls.view.submenu == .none);
    const previous_volume = controls.view.model.volume;
    controls.view.model.volume = 50;
    controls.redraw();
    const slider = controls.view.item(.volume).?.rect;
    controls.pointerButton(true, slider.x + 8, slider.y + slider.height / 2);
    assert(controls.view.model.volume.? == 0);
    controls.pointerMotion(slider.x + slider.width + 100, slider.y + 100);
    assert(controls.view.model.volume.? == 100);
    controls.pointerButton(false, slider.x + slider.width + 100, slider.y + 100);
    assert(controls.view.pressed == .none and controls.view.model.volume.? == 100);
    controls.view.focus = .volume;
    assert(controls.handleKey(0xff50, 0) and controls.view.model.volume.? == 0); // Home
    assert(controls.handleKey(0xff53, 0) and controls.view.model.volume.? == 5); // Right
    assert(controls.handleKey(0xff57, 0) and controls.view.model.volume.? == 100); // End
    controls.view.focus = .network;
    assert(controls.handleKey(0xff0d, 0) and controls.view.submenu == .network);
    assert(controls.handleKey(0xff1b, 0) and controls.view.submenu == .none and controls.view.focus == .network);
    _ = loop.remove(controls.volume_timer);
    controls.volume_timer = 0;
    controls.view.model.volume = previous_volume;
    controls.redraw();
    p.apply_power_state(status, .{ .available = .{ true, true, true }, .active = .balanced });
    clickControl(controls, .profiles);
    clickControl(controls, .profile0);
    p.deinit(status);
    pumpEvents(process_init.io, loop, 500);

    const usage = p.init(process_init.gpa, process_init.io, environ, loop, &resources, .{ .source = "codex" }, null, null, null);
    var refresh_count: usize = 0;
    usage.refresh = .{ .context = &refresh_count, .call = &refresh };
    const usage_menu = usage.usage_menu.?;
    assert(usage_menu.module == usage);
    p.update(usage, .{});
    try usage_menu.show(320, 32);
    pumpEvents(process_init.io, loop, 50);
    const refresh_rect = usage.usage.refreshRect();
    const codex_surface = usage_menu.popup.surface.?;
    const zoom = usage_menu.popup.rect.width / @as(f64, @floatFromInt(usage.usage.width));
    const rx = usage_menu.popup.rect.x + (refresh_rect.x + refresh_rect.width / 2) * zoom;
    const ry = usage_menu.popup.rect.y + (refresh_rect.y + refresh_rect.height / 2) * zoom;
    codex_surface.input.button.?(usage_menu, codex_surface, 272, true, rx, ry);
    assert(usage.usage.pressed);
    codex_surface.input.button.?(usage_menu, codex_surface, 272, false, rx, ry);
    assert(refresh_count == 1);
    // Ignore another activation until the collector delivers completion.
    p.usage_refresh(usage);
    assert(refresh_count == 1);
    assert(!usage.usage.enabled);
    eq(usage.usage.checked.value, "Refreshing…");
    p.update(usage, .{ .items = &.{.{ .text = "54%" }}, .tooltip = "5h: 54% remaining", .windows = &.{ .{ .percent = 54, .reset = "Resets in 2h 15m" }, .{ .percent = 93, .reset = "Resets in 4d 8h" } }, .checked = "Checked: 12:00:00" });
    assert(usage.usage.enabled);
    assert(codex_surface.input.symbol.?(usage_menu, codex_surface, 0xff0d, 0, true));
    assert(refresh_count == 2 and !usage.usage.enabled);
    p.update(usage, .{ .windows = &.{ .{ .percent = 54, .reset = "Resets in 2h 15m" }, .{ .percent = 93, .reset = "Resets in 4d 8h" } }, .tooltip = "5h: 54% remaining" });
    usage_menu.hide();
    eq(usage.tooltip.?, "5h: 54% remaining");
    try usage_menu.show(320, 32);
    p.update(usage, .{ .items = &.{.{ .text = "54%" }}, .tooltip = "5h: 54% remaining", .windows = &.{ .{ .percent = 54, .reset = "Resets in 2h 15m" }, .{ .percent = 93, .reset = "Resets in 4d 8h" } }, .checked = "Checked: 12:00:00" });
    assert(usage_menu.popup.visible);
    usage_menu.hide();
    eq(usage.usage.percent[0].value, "54.0% remaining");
    eq(usage.usage.percent[1].value, "93.0% remaining");
    assert(usage.usage.values[0] == 54);
    assert(p.native.usageColor(54).green > 0.7);
    eq(usage.usage.reset[1].value, "Resets in 4d 8h");
    assert(usage.usage.error_label.value.len == 0);
    p.update(usage, .{ .items = &.{.{ .text = "—" }}, .windows = &.{}, .@"error" = "Sign in with codex login" });
    eq(usage.usage.percent[0].value, "—");
    assert(usage.usage.values[0] == 0 and usage.usage.error_label.value.len > 0);
    // Disposal must cancel a dismissal queued from native keyboard input.
    try usage_menu.show(320, 32);
    assert(usage_menu.handleKey(0xff1b));
    assert(usage_menu.popup.close_idle != 0);
    p.deinit(usage);
    pumpEvents(process_init.io, loop, 50);

    const clock = p.init(process_init.gpa, process_init.io, environ, loop, &resources, .{ .kind = "clock" }, null, null, null);
    const date = &clock.date_controls.?.view;
    const DateTime = @TypeOf(date.selected);
    date.setDate(try DateTime.local(2024, 2, 29, 12, 0, 0));
    try date.prepare(1);
    assert(date.selectedIndex() == 32);
    date.selectDay(33);
    assert(date.selected.month() == 3 and date.selected.day() == 1);
    for (0..3) |_| date.navigate(-1);
    assert(date.selected.year() == 2023 and date.selected.month() == 12);
    clock.date_controls.?.reset();
    assert(date.selected.sameDay(try DateTime.now(process_init.io, resources.localZone())));
    p.deinit(clock);
    // Exercise graph history rollover and the native draw callback after migration.
    const monitors = p.init(process_init.gpa, process_init.io, environ, loop, &resources, .{ .kind = "monitors" }, null, null, null);
    for (0..130) |i| {
        p.update(monitors, .{ .monitors = &.{.{ .sequence = @intCast(i), .values = &.{@floatFromInt(i)}, .colors = &.{0x0072b3}, .maximum = 100 }} });
    }
    assert(monitors.view.graphs[0].count == 100);
    assert(monitors.view.graphs[0].history[0][0] == 30 and monitors.view.graphs[0].history[0][99] == 129);
    var pixels: [100 * 32]u32 = @splat(0);
    monitors.view.graphs[0].paint(.{ .target = .{ .pixels = &pixels, .width = 100, .height = 32 }, .scale = 1 }, 0, 100, 32, monitors.view.foreground);
    assert(pixels[pixels.len - 1] != 0);
    // Verify #ffffff16 background and clipped polygon bounds on a step graph.
    const empty_graph = p.init(process_init.gpa, process_init.io, environ, loop, &resources, .{ .kind = "monitors" }, null, null, null);
    var step_pixels: [110 * 32]u32 = @splat(0);
    empty_graph.view.graphs[0].paint(.{ .target = .{ .pixels = &step_pixels, .width = 110, .height = 32 }, .scale = 1 }, 5, 100, 32, empty_graph.view.foreground);
    assert(step_pixels[4] == 0 and step_pixels[5] == 0x16161616 and step_pixels[104] == 0x16161616 and step_pixels[105] == 0);
    p.update(empty_graph, .{ .monitors = &.{.{ .sequence = 1, .values = &.{50}, .colors = &.{0x0072b3}, .maximum = 100 }} });
    p.update(empty_graph, .{ .monitors = &.{.{ .sequence = 2, .values = &.{50}, .colors = &.{0x0072b3}, .maximum = 100 }} });
    @memset(&step_pixels, 0);
    empty_graph.view.graphs[0].paint(.{ .target = .{ .pixels = &step_pixels, .width = 110, .height = 32 }, .scale = 1 }, 5, 100, 32, empty_graph.view.foreground);
    assert(step_pixels[104] == 0x16161616);
    assert(step_pixels[31 * 110 + 104] != 0x16161616);
    assert(step_pixels[31 * 110 + 103] == 0xff0072b3);
    assert(step_pixels[31 * 110 + 101] == 0x16161616);
    p.deinit(empty_graph);
    p.deinit(monitors);
    std.debug.print("desktop-widgets: power controls, quick settings, calendar, codex and monitors graph passed\n", .{});
}
