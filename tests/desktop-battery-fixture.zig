//! Test-only sysfs injection. Production always reads the fixed kernel paths.
const std = @import("std");
const Environment = @import("desktop").env.Environment;
const mainloop = @import("desktop").mainloop;
const battery = @import("desktop").battery;
const quick = @import("desktop").quick;
const data = @import("desktop").panel_data;
var stopping = false;
var latest: battery.State = .{};
var controls: ?*quick.Controls = null;
var last: ?[]u8 = null;
var alerts = battery.Alerts{};
const AlertContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
};
fn changed(data_ptr: ?*anyopaque, state: battery.State) void {
    const context: *const AlertContext = @ptrCast(@alignCast(data_ptr));
    latest = state;
    if (alerts.update(state)) |level| battery.notifyWarning(context.allocator, context.io, context.environ, context.loop, level);
}
fn stop(_: void) bool {
    stopping = true;
    return true;
}
/// The session's critical-battery guard, fed by its own reader until SIGTERM.
fn runMonitor(allocator: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, options: battery.Options) !void {
    const critical = @import("desktop").critical_battery;
    const guard = try critical.Guard.create(allocator, io, environ, loop, .{ .backend = options.backend, .action_delay_us = 750000 });
    defer guard.destroy();
    const Feed = struct {
        fn changed(ptr: ?*anyopaque, state: battery.State) void {
            @as(*critical.Guard, @ptrCast(@alignCast(ptr))).update(state);
        }
    };
    const service = try battery.Service.createWithOptions(allocator, io, loop, options, &Feed.changed, guard);
    defer {
        service.stop();
        while (service.pending) _ = loop.iteration(true);
        service.destroy();
    }
    const term = loop.signal(mainloop.SIGTERM, {}, stop);
    defer _ = loop.remove(term);
    while (!stopping) _ = loop.iteration(true);
}
fn report(context: *const AlertContext) bool {
    const a = context.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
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
        if (last) |old| a.free(old);
        last = a.dupe(u8, json) catch unreachable;
        const terminated = alloc.dupeSentinel(u8, json, 0) catch unreachable;
        @import("fixture-util.zig").printOut(context.io, "{s}\n", .{terminated});
    }
    return true;
}
pub fn main(init: std.process.Init) !void {
    var process_environment: Environment = .init(init.gpa, init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var fixture_loop: mainloop.MainLoop = .init(init.gpa, init.io);
    defer fixture_loop.deinit();
    const loop = &fixture_loop;
    const allocator = init.gpa;
    const a = allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    defer if (last) |old| a.free(old);
    const args = try init.minimal.args.toSlice(arena.allocator());
    if (args.len != 3) return error.ExpectedModeAndFixtureRoot;
    const root = try arena.allocator().dupeSentinel(u8, args[2], 0);
    const options = battery.Options{ .backend = .{ .root = root }, .poll_ms = 100, .events = false };
    var alert_context: AlertContext = .{ .allocator = allocator, .io = init.io, .environ = environ, .loop = loop };
    if (std.mem.eql(u8, args[1], "--read")) {
        latest = options.backend.read(init.io);
        _ = report(&alert_context);
        return;
    }
    if (std.mem.eql(u8, args[1], "--monitor")) {
        var checked: std.heap.DebugAllocator(.{}) = .init;
        defer if (checked.deinit() == .leak) @panic("battery monitor allocation leak");
        try runMonitor(checked.allocator(), init.io, environ, loop, options);
        return;
    }
    var resources: @import("desktop").Resources = .init(init.gpa, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    controls = quick.Controls.create(init.gpa, init.io, environ, loop, &resources, "true", "true");
    controls.?.monitorBattery(options);
    const service = try battery.Service.createWithOptions(allocator, init.io, loop, options, &changed, &alert_context);
    if (std.mem.eql(u8, args[1], "--dispose")) {
        controls.?.deinit();
        service.destroy();
        const deadline = std.Io.Clock.awake.now(init.io).toMicroseconds() + 500000;
        while (std.Io.Clock.awake.now(init.io).toMicroseconds() < deadline) {
            while (loop.iteration(false)) {}
            init.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        return;
    }
    const timer = loop.timeout(20, &alert_context, report);
    const term = loop.signal(mainloop.SIGTERM, {}, stop);
    while (!stopping) _ = loop.iteration(true);
    _ = loop.remove(timer);
    _ = loop.remove(term);
    service.stop();
    while (service.pending) _ = loop.iteration(true);
    service.destroy();
    controls.?.deinit();
    const deadline = std.Io.Clock.awake.now(init.io).toMicroseconds() + 250000;
    while (std.Io.Clock.awake.now(init.io).toMicroseconds() < deadline) {
        while (loop.iteration(false)) {}
        init.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}
