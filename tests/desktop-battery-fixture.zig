//! Test-only sysfs injection. Production always reads the fixed kernel paths.
const std = @import("std");
const desktop = @import("desktop");
const mainloop = desktop.mainloop;
const battery = desktop.battery;
const quick = desktop.quick;
const data = desktop.panel_data;
const fixture_util = @import("fixture-util.zig");
var latest: battery.State = .{};
var controls: ?*quick.Controls = null;
var last: ?[]u8 = null;
var alerts = battery.Alerts{};
const AlertContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
};
fn changed(data_ptr: ?*anyopaque, state: battery.State) void {
    const context: *const AlertContext = @ptrCast(@alignCast(data_ptr));
    latest = state;
    if (alerts.update(state)) |level| battery.notifyWarning(context.allocator, context.io, context.environ, context.loop, level);
}
/// The session's critical-battery guard, fed by its own reader until SIGTERM.
fn runMonitor(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, options: battery.Options) !void {
    const critical = @import("desktop").critical_battery;
    const guard = try critical.Guard.create(allocator, io, environ, loop, .{ .backend = options.backend, .action_delay_us = 750000 });
    defer guard.destroy();
    const Feed = struct {
        fn changed(ptr: ?*anyopaque, state: battery.State) void {
            @as(*critical.Guard, @ptrCast(@alignCast(ptr))).update(state);
        }
    };
    const service = try battery.Service.create(allocator, io, loop, options, &Feed.changed, guard);
    defer {
        service.stop();
        while (service.pending) _ = loop.iteration(true);
        service.destroy();
    }
    fixture_util.runUntilTerm(loop);
}
fn report(context: *const AlertContext) bool {
    const allocator = context.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const info = data.batteryInfo(alloc, latest) catch unreachable;
    const json = std.json.Stringify.valueAlloc(alloc, .{
        .visible = if (controls) |ui| ui.view.model.battery.len > 0 else latest.visible(),
        .text = if (controls) |ui| ui.view.model.battery.slice() else "",
        .present = latest.present,
        .percent = if (latest.visible()) @as(?f64, latest.percent) else null,
        .state = latest.state,
        .on_battery = latest.on_battery,
        .icon = info.icon,
        .duration = info.label,
        .time_to_empty = latest.time_to_empty,
        .time_to_full = latest.time_to_full,
        .energy = latest.energy,
        .energy_full = latest.energy_full,
        .energy_full_design = latest.energy_full_design,
        .capacity = latest.capacity,
        .energy_rate = latest.energy_rate,
        .charge_threshold = latest.charge_threshold,
        .warning = @backingInt(latest.warning()),
    }, .{}) catch unreachable;
    if (last == null or !std.mem.eql(u8, last.?, json)) {
        if (last) |old| allocator.free(old);
        last = allocator.dupe(u8, json) catch unreachable;
        const terminated = alloc.dupeSentinel(u8, json, 0) catch unreachable;
        @import("fixture-util.zig").printOut(context.io, "{s}\n", .{terminated});
    }
    return true;
}
pub fn main(ctx: fixture_util.Context) !void {
    defer if (last) |old| ctx.gpa.free(old);
    if (ctx.args.len != 3) return error.ExpectedModeAndFixtureRoot;
    const options = battery.Options{ .backend = .{ .root = ctx.args[2] }, .poll_ms = 100, .events = false };
    var alert_context: AlertContext = .{ .allocator = ctx.gpa, .io = ctx.io, .environ = ctx.environ, .loop = ctx.loop };
    if (std.mem.eql(u8, ctx.args[1], "--read")) {
        latest = options.backend.read(ctx.io);
        _ = report(&alert_context);
        return;
    }
    if (std.mem.eql(u8, ctx.args[1], "--monitor")) {
        var checked: std.heap.DebugAllocator(.{}) = .init;
        defer if (checked.deinit() == .leak) @panic("battery monitor allocation leak");
        try runMonitor(checked.allocator(), ctx.io, ctx.environ, ctx.loop, options);
        return;
    }
    var resources: desktop.Resources = .init(ctx.gpa, std.heap.page_allocator, ctx.io, ctx.environ);
    defer resources.deinit();
    controls = quick.Controls.create(ctx.gpa, ctx.io, ctx.environ, ctx.loop, &resources);
    controls.?.monitorBattery(options);
    const service = try battery.Service.create(ctx.gpa, ctx.io, ctx.loop, options, &changed, &alert_context);
    if (std.mem.eql(u8, ctx.args[1], "--dispose")) {
        controls.?.deinit();
        service.destroy();
        fixture_util.pumpFor(ctx.io, ctx.loop, 500_000);
        return;
    }
    const timer = ctx.loop.timeout(20, &alert_context, report);
    fixture_util.runUntilTerm(ctx.loop);
    _ = ctx.loop.remove(timer);
    service.stop();
    while (service.pending) _ = ctx.loop.iteration(true);
    service.destroy();
    controls.?.deinit();
    fixture_util.pumpFor(ctx.io, ctx.loop, 250_000);
}
