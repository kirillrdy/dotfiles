//! Test-only sysfs injection; the installed shell always uses /sys/class/backlight.
const std = @import("std");
const Environment = @import("desktop").env.Environment;
const mainloop = @import("desktop").mainloop;
const backlight = @import("desktop").backlight;
const osd = @import("desktop").osd;
const quick = @import("desktop").quick;
const assert = std.debug.assert;
const pump = @import("fixture-util.zig").pump;
fn waitControls(io: std.Io, loop: *mainloop.MainLoop, controls: *quick.Controls) void {
    const deadline = std.Io.Clock.awake.now(io).toMicroseconds() + 8_000_000;
    while ((controls.brightness_busy or controls.brightness_timer != 0) and std.Io.Clock.awake.now(io).toMicroseconds() < deadline) pump(io, loop);
    assert(!controls.brightness_busy and controls.brightness_timer == 0);
}
fn controlsTest(init: std.process.Init, environ: *Environment, loop: *mainloop.MainLoop, backend: backlight.Backend, empty: bool, denied: bool) !void {
    var resources: @import("desktop").Resources = .init(init.gpa, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    const controls = quick.Controls.create(init.gpa, init.io, environ, loop, &resources, "true", "true");
    controls.backlight_backend = backend;
    controls.refresh();
    waitControls(init.io, loop, controls);
    if (empty) {
        assert(controls.view.model.brightness == null);
    } else if (denied) {
        controls.setSlider(.brightness, 75);
        waitControls(init.io, loop, controls);
        assert(@abs(controls.view.model.brightness.? - 20) < 0.01);
    } else {
        assert(controls.view.model.brightness != null);
        assert(@abs(controls.view.model.brightness.? - 20) < 0.01);
        controls.setSlider(.brightness, 75);
        const deadline = std.Io.Clock.awake.now(init.io).toMicroseconds() + 3_000_000;
        while (!controls.brightness_busy and std.Io.Clock.awake.now(init.io).toMicroseconds() < deadline) pump(init.io, loop);
        assert(controls.brightness_busy);
        controls.setSlider(.brightness, 38);
        waitControls(init.io, loop, controls);
        assert(@abs(controls.view.model.brightness.? - 38) < 0.01);
        controls.setSlider(.brightness, 0);
        waitControls(init.io, loop, controls);
        assert(@abs(controls.view.model.brightness.? - 1) < 0.01);
        controls.refresh(); // Exercise disposal while a native read is in flight.
    }
    controls.deinit();
    const deadline = std.Io.Clock.awake.now(init.io).toMicroseconds() + 250_000;
    while (std.Io.Clock.awake.now(init.io).toMicroseconds() < deadline) pump(init.io, loop);
}
const Completion = struct {
    result: ?backlight.Result = null,
    fn done(data: ?*anyopaque, result: backlight.Result) void {
        @as(*Completion, @ptrCast(@alignCast(data))).result = result;
    }
};
pub fn main(init: std.process.Init) !void {
    var process_environment: Environment = .init(init.gpa, init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var fixture_loop: mainloop.MainLoop = .init(init.gpa, init.io);
    defer fixture_loop.deinit();
    const loop = &fixture_loop;
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const args = try init.minimal.args.toSlice(arena.allocator());
    const root = environ.get("DESKTOP_BACKLIGHT_FIXTURE_ROOT") orelse return error.ExpectedFixtureRoot;
    const backend = backlight.Backend{ .root = root };
    if (args.len < 2) return error.ExpectedMode;
    if (std.mem.eql(u8, args[1], "serve") or osd.parseCommand(args[1..]) != null) return runOsd(init, environ, loop, backend);
    if (std.mem.startsWith(u8, args[1], "controls")) return controlsTest(init, environ, loop, backend, std.mem.eql(u8, args[1], "controls-empty"), std.mem.eql(u8, args[1], "controls-denied"));
    const action: backlight.Action = if (std.mem.eql(u8, args[1], "read")) .read else if (std.mem.eql(u8, args[1], "set") and args.len == 3) .{ .set = try std.fmt.parseFloat(f64, args[2]) } else if (std.mem.eql(u8, args[1], "step") and args.len == 3) .{ .step = try std.fmt.parseInt(i16, args[2], 10) } else return error.InvalidMode;
    const cancel = mainloop.Cancellable.create(loop);
    defer cancel.unref();
    var completion = Completion{};
    backend.start(environ, init.gpa, action, cancel, &Completion.done, &completion);
    while (completion.result == null) _ = loop.iteration(true);
    switch (completion.result.?) {
        .failure => |err| return err,
        .value => |device| {
            const json = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .device = std.mem.sliceTo(&device.name, 0), .current = device.current, .maximum = device.maximum, .percent = device.percent() }, .{});
            try std.Io.File.stdout().writeStreamingAll(init.io, json);
        },
    }
}

const dbus = @import("desktop").dbus;
const dbus_loop = @import("desktop").dbus_loop;
const osd_name = "org.dotfiles.DesktopOsd";
const osd_path = "/org/dotfiles/DesktopOsd";
var running = true;

/// Runs `serve` or a media command forwarded by another invocation.
fn run(self: *osd.Server, args: []const []const u8) ![]const u8 {
    if ((args.len == 1 or args.len == 2) and std.mem.eql(u8, args[0], "serve")) {
        if (self.ready) return "";
        self.start() catch |err| return @errorName(err);
        return "";
    }
    if (!self.ready) return "session service is not running";
    const work = osd.parseCommand(args) orelse return "invalid command";
    return if (self.enqueue(work)) "" else "queue full";
}
const Instance = struct {
    server: *osd.Server,
    connection: *dbus.Connection,
    fn command(data: ?*anyopaque, message: *const dbus.Message) void {
        const self: *Instance = @ptrCast(@alignCast(data));
        const args = message.read(struct { []const []const u8 }) catch return;
        const failure = run(self.server, args[0]) catch "failed";
        if (failure.len > 0) self.connection.replyError(message, osd_name ++ ".Error.Failed", failure) catch {} else self.connection.reply(message, .{}) catch {};
    }
};

fn quit(_: void) bool {
    running = false;
    return true;
}

fn runOsd(init: std.process.Init, environ: *Environment, loop: *mainloop.MainLoop, backend: backlight.Backend) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const args = try init.minimal.args.toSlice(arena.allocator());
    const serve = (args.len == 2 or args.len == 3) and std.mem.eql(u8, args[1], "serve");
    if (!serve and osd.parseCommand(args[1..]) == null) {
        std.debug.print("Usage: desktop-osd serve | volume up|down|mute | microphone mute | brightness up|down\n", .{});
        return error.InvalidArguments;
    }
    const forwarded = try arena.allocator().alloc([]const u8, args.len - 1);
    for (forwarded, args[1..]) |*out, arg| out.* = arg;
    if (!serve) return dbus_loop.forwardCommand(init.gpa, init.io, environ, "desktop-osd", osd_name, osd_path, forwarded);
    const bus = try dbus_loop.acquire(init.gpa, init.io, environ, loop, .session);
    defer dbus_loop.release(bus);
    if (try bus.connection.requestName(osd_name, 4) != 1) return dbus_loop.forwardCommand(init.gpa, init.io, environ, "desktop-osd", osd_name, osd_path, forwarded);
    var introspection = try dbus.Introspection.parse(init.gpa, dbus_loop.commandXml(osd_name));
    defer introspection.deinit();
    var server = osd.Server.init(init.gpa, init.io, environ, loop);
    server.backlight_backend = backend;
    server.connection = bus.connection;
    defer server.deinit();
    var instance: Instance = .{ .server = &server, .connection = bus.connection };
    const exported = try bus.connection.exportObject(osd_path, &introspection.interfaces[0], &Instance.command, null, &instance);
    defer bus.connection.unregister(exported);
    const term = loop.signal(mainloop.SIGTERM, {}, quit);
    const interrupt = loop.signal(mainloop.SIGINT, {}, quit);
    defer _ = loop.remove(term);
    defer _ = loop.remove(interrupt);
    const failure = try run(&server, forwarded);
    if (failure.len > 0) {
        std.debug.print("desktop-osd: {s}\n", .{failure});
        return error.CommandFailed;
    }
    while (running and !bus.connection.closed) _ = loop.iteration(true);
}
