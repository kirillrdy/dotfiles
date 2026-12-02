//! Leak assertions only. Requires the private desktop-memory-fixture.nix runtime.
const std = @import("std");
const Environment = @import("desktop").env.Environment;
const mainloop = @import("desktop").mainloop;
const audio = @import("desktop").audio;
const network = @import("desktop").network;
const battery = @import("desktop").battery;
const settings = @import("desktop").settings;
const editor = @import("desktop").network_editor;
const widgets = @import("desktop").widgets;

const fixture_util = @import("fixture-util.zig");
fn pump(loop: *mainloop.MainLoop) void {
    fixture_util.pump(std.testing.io, loop);
}
fn env(environ: *Environment, name: []const u8) ?[:0]const u8 {
    return environ.get(name);
}
fn fixture(environ: *Environment) !void {
    if (!std.mem.eql(u8, env(environ, "DESKTOP_MEMORY_TEST_RUN") orelse "", "1")) return error.PrivateMemoryFixtureRequired;
}
const Objects = struct {
    live: usize = 0,
    fn watch(self: *Objects, cancellable: *mainloop.Cancellable) void {
        self.live += 1;
        cancellable.onFinalize(self, finalized);
    }
    fn finalized(self: *Objects) void {
        self.live -= 1;
    }
    fn wait(self: *Objects, loop: *mainloop.MainLoop, timeout_us: i64) !void {
        const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + timeout_us;
        while (self.live != 0 and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
        if (self.live != 0) {
            std.debug.print("memory: {d} cancellables were not finalized\n", .{self.live});
            return error.RetainedObjects;
        }
    }
};
fn audioChanged(_: ?*anyopaque, _: *audio.Service) void {}
fn batteryChanged(_: ?*anyopaque, _: battery.State) void {}
fn ready(loop: *mainloop.MainLoop, service: *audio.Service) !void {
    const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 15_000_000;
    while ((!service.ready or service.state(.output) == null) and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
    if (!service.ready or service.state(.output) == null) return error.PrivateAudioNotReady;
}
const Completion = struct {
    finished: bool = false,
    fn done(ptr: ?*anyopaque, _: audio.Result) void {
        const self: *Completion = @ptrCast(@alignCast(ptr));
        self.finished = true;
    }
};
fn audioLifetime(environ: *Environment, loop: *mainloop.MainLoop, settle: bool) !void {
    var objects = Objects{};
    const service = try audio.Service.create(std.testing.allocator, std.testing.io, environ, loop, &audioChanged, null);
    if (settle) try ready(loop, service);
    if (settle) {
        const cancel = mainloop.Cancellable.create(loop);
        objects.watch(cancel);
        var completion = Completion{};
        service.apply(.output, .{ .volume = 43 }, cancel, &Completion.done, &completion);
        cancel.cancel();
        service.destroy();
        cancel.unref();
        try objects.wait(loop, 15_000_000);
        try std.testing.expect(completion.finished);
    } else {
        // Native registry ownership is checked by the Zig allocator and Valgrind.
        service.destroy();
        try objects.wait(loop, 15_000_000);
    }
}
fn batteryLifetime(loop: *mainloop.MainLoop, settle: bool) !void {
    // Destroying stops the service's tasks before it returns, so nothing outlives it.
    const service = try battery.Service.create(std.testing.allocator, std.testing.io, loop, &batteryChanged, null);
    if (settle) {
        const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 15_000_000;
        while (service.pending and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
        try std.testing.expect(!service.pending);
    }
    service.destroy();
}
fn networkChanged(_: ?*anyopaque, _: *network.Client) void {}
const NetworkCompletion = struct {
    finished: bool = false,
    succeeded: bool = false,
    fn done(ptr: ?*anyopaque, result: network.Result) void {
        const self: *NetworkCompletion = @ptrCast(@alignCast(ptr));
        self.finished = true;
        self.succeeded = result == .success;
    }
};
fn networkLifetime(environ: *Environment, loop: *mainloop.MainLoop, settle: bool) !void {
    var objects = Objects{};
    const client = try network.Client.create(std.testing.allocator, std.testing.io, environ, loop, &networkChanged, null);
    const second = try network.Client.create(std.testing.allocator, std.testing.io, environ, loop, &networkChanged, null);
    try std.testing.expect(client.service == second.service);
    objects.watch(client.cancel);
    objects.watch(second.cancel);
    var activation = NetworkCompletion{};
    if (settle) {
        const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 15_000_000;
        while ((!client.state().available or client.state().profiles.items.len == 0) and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
        try std.testing.expect(client.state().available and client.state().profiles.items.len != 0);
        const cancel = mainloop.Cancellable.create(loop);
        defer cancel.unref();
        objects.watch(cancel);
        var connected = NetworkCompletion{};
        const ap = client.state().access_points.items[0];
        client.perform(.{ .connect = .{ .ssid = ap.ssid, .access_point = ap.path, .password = "memory-secret" } }, cancel, &NetworkCompletion.done, &connected);
        while (!connected.finished and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
        try std.testing.expect(connected.finished and connected.succeeded);
        var resources: @import("desktop").Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
        defer resources.deinit();
        const ui = settings.Settings.create(std.testing.allocator, std.testing.io, environ, loop, &resources, .network, null);
        objects.watch(ui.audio_cancel);
        const connection_editor = editor.Editor.create(ui.window, std.testing.io, environ, loop, client.state().profiles.items[0]);
        objects.watch(connection_editor.cancel);
        // A close during profile saving must release the editor after the reply.
        connection_editor.save();
        connection_editor.ui.close();
        const new_connection = editor.Editor.create(ui.window, std.testing.io, environ, loop, null);
        const new_settings = try new_connection.values();
        new_settings.unref();
        new_connection.ui.close();
        // Start a real asynchronous action, then cancel it during window teardown.
        ui.refresh();
        ui.ui.close();
        while (!ui.closed) _ = loop.iteration(true);
        while (ui.network_operations != 0) pump(loop);
        ui.destroy();
        client.perform(.{ .activate = client.state().profiles.items[0].path }, cancel, &NetworkCompletion.done, &activation);
        while (!activation.finished and client.service.waiting.items.len == 0 and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
        try std.testing.expect(activation.finished or client.service.waiting.items.len != 0);
    }
    second.destroy();
    client.destroy();
    try objects.wait(loop, 15_000_000);
    if (settle) try std.testing.expect(activation.finished);
}
fn soundLifetime(environ: *Environment, loop: *mainloop.MainLoop, settle: bool) !void {
    var objects = Objects{};
    var resources: @import("desktop").Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    const shell = settings.Settings.create(std.testing.allocator, std.testing.io, environ, loop, &resources, .sound, null);
    const sound = shell.sound.?;
    objects.watch(shell.audio_cancel);
    objects.watch(sound.cancel);
    if (sound.service) |service| {
        if (settle) {
            try ready(loop, service);
            const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 15_000_000;
            while (sound.view.rows.items.len == 0 and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
            try std.testing.expect(sound.view.rows.items.len != 0);
        }
    }
    sound.close();
    while (!sound.closed) pump(loop);
    const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 15_000_000;
    while ((sound.operations != 0 or shell.network_operations != 0) and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
    try std.testing.expect(sound.operations == 0 and shell.network_operations == 0);
    try std.testing.expect(shell.closed);
    shell.destroy();
    try objects.wait(loop, 15_000_000);
}
fn widgetLifetime(environ: *Environment, loop: *mainloop.MainLoop, name: [:0]const u8, kind: [:0]const u8, source: [:0]const u8) !void {
    var objects = Objects{};
    var resources: @import("desktop").Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    const module = widgets.init(std.testing.allocator, std.testing.io, environ, loop, &resources, .{ .name = name, .kind = kind, .source = source }, null, null, null);
    if (module.quick) |controls| {
        objects.watch(controls.cancel);
        if (controls.devices.network_client) |client| {
            objects.watch(client.cancel);
        }
        for (0..2) |cycle| {
            try controls.show(320, 32);
            const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 5_000_000;
            while (!controls.popup.surface.?.configured and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
            try std.testing.expect(controls.popup.surface.?.configured);
            if (cycle == 0) controls.hide() else _ = controls.handleKey(0xff1b, 0);
        }
    }
    if (module.usage_menu) |menu| {
        for (0..2) |cycle| {
            try menu.show(320, 32);
            const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 5_000_000;
            while (!menu.popup.surface.?.configured and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
            try std.testing.expect(menu.popup.surface.?.configured);
            if (cycle == 0) menu.hide() else _ = menu.handleKey(0xff1b);
        }
    }
    if (module.date_controls) |controls| {
        // Exercise native buffers and event sources, then destroy the module
        // with a dismissal still queued rather than merely freeing its model.
        for (0..2) |cycle| {
            try controls.show(320, 32);
            const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 5_000_000;
            while (!controls.popup.surface.?.configured and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) pump(loop);
            try std.testing.expect(controls.popup.surface.?.configured);
            if (cycle == 0) controls.hide() else _ = controls.handleKey(0xff1b, 0);
        }
    }
    // Updating owned strings exercises replacement allocations and final cleanup.
    widgets.update(module, .{ .items = &.{.{ .icon = "audio-volume-high-symbolic", .text = "old", .command = "true" }}, .tooltip = "old" });
    widgets.update(module, .{ .items = &.{.{ .text = "new" }}, .tooltip = "new", .windows = &.{} });
    widgets.deinit(module);
    try objects.wait(loop, 15_000_000);
}

test "memory: detector controls" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    try fixture(environ);
    const probe = env(environ, "DESKTOP_MEMORY_LEAK_PROBE") orelse return;
    if (std.mem.eql(u8, probe, "zig")) {
        _ = try std.testing.allocator.alloc(u8, 37);
    } else if (std.mem.eql(u8, probe, "c")) {
        std.mem.doNotOptimizeAway(std.c.malloc(37));
    } else if (std.mem.eql(u8, probe, "object")) {
        var objects = Objects{};
        const retained = mainloop.Cancellable.create(loop);
        defer retained.unref();
        objects.watch(retained);
        try objects.wait(loop, 50_000);
    } else return error.UnknownLeakProbe;
}

test "memory: repeated asynchronous service and widget teardown releases ownership" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    defer @import("desktop").window.deinit(loop);
    try fixture(environ);
    if (env(environ, "DESKTOP_MEMORY_LEAK_PROBE") != null) return error.SkipZigTest;
    const iterations = std.fmt.parseInt(usize, env(environ, "DESKTOP_MEMORY_ITERATIONS") orelse "4", 10) catch 4;
    for (0..iterations) |_| {
        try networkLifetime(environ, loop, false);
        try networkLifetime(environ, loop, true);
        try audioLifetime(environ, loop, false);
        try audioLifetime(environ, loop, true);
        try batteryLifetime(loop, false);
        try batteryLifetime(loop, true);
        try soundLifetime(environ, loop, false);
        try soundLifetime(environ, loop, true);
        try widgetLifetime(environ, loop, "gnome-status", "indicator", "status");
        try widgetLifetime(environ, loop, "gnome-codex", "indicator", "codex");
        try widgetLifetime(environ, loop, "gnome-claude", "indicator", "claude");
        try widgetLifetime(environ, loop, "gnome-antigravity", "indicator", "antigravity");
        try widgetLifetime(environ, loop, "gnome-clock", "clock", "");
    }
}
