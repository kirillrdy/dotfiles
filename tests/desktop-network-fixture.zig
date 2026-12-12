//! Private system-bus test harness for the networkd + iwd backend and UI.
const std = @import("std");
const desktop = @import("desktop");
const mainloop = desktop.mainloop;
const network = desktop.network;
const quick = desktop.quick;
const settings = desktop.settings;
const Resources = desktop.Resources;
const fixture_util = @import("fixture-util.zig");

const Wait = struct {
    done: bool = false,
    ok: bool = false,
    message: []u8 = &.{},
    allocator: std.mem.Allocator,

    fn finished(ptr: ?*anyopaque, result: network.Result) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.done = true;
        switch (result) {
            .success => self.ok = true,
            .failure => |msg| {
                self.ok = false;
                self.message = self.allocator.dupe(u8, msg) catch &.{};
            },
        }
    }
};

fn waitReady(io: std.Io, loop: *mainloop.MainLoop, client: *network.Client) !void {
    const deadline = std.Io.Clock.awake.now(io).toMicroseconds() + 8_000_000;
    while (std.Io.Clock.awake.now(io).toMicroseconds() < deadline) {
        const s = client.state();
        if (s.iwd_available and s.networkd_available and s.access_points.items.len > 0 and s.access_points.items[0].strength > 0 and s.devices.items.len > 0) return;
        _ = loop.iteration(false);
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    return error.Timeout;
}

fn writeJsonState(allocator: std.mem.Allocator, io: std.Io, s: *const network.State) !void {
    const ApJson = struct { path: []const u8, title: []const u8, strength: u8, connected: bool, secure: bool };
    const DevJson = struct { iface: []const u8, is_wifi: bool, state: []const u8, connected: bool };
    var aps = try allocator.alloc(ApJson, s.access_points.items.len);
    defer allocator.free(aps);
    for (s.access_points.items, 0..) |ap, i| {
        aps[i] = .{ .path = ap.path, .title = ap.title, .strength = ap.strength, .connected = ap.connected, .secure = ap.passwordRequired() };
    }
    var devs = try allocator.alloc(DevJson, s.devices.items.len);
    defer allocator.free(devs);
    for (s.devices.items, 0..) |d, i| {
        devs[i] = .{ .iface = d.interface, .is_wifi = d.is_wifi, .state = d.operational_state, .connected = d.connected };
    }
    const payload = .{
        .available = s.available,
        .wifi = s.wifi_enabled,
        .has_wifi = s.has_wifi,
        .profiles = s.profiles.items.len,
        .strength = if (s.access_points.items.len > 0) s.access_points.items[0].strength else @as(u8, 0),
        .indicator = s.indicator().title,
        .aps = aps,
        .devices = devs,
    };
    const json = try std.json.Stringify.valueAlloc(allocator, payload, .{});
    defer allocator.free(json);
    const stdout = std.Io.File.stdout();
    try stdout.writeStreamingAll(io, json);
    try stdout.writeStreamingAll(io, "\n");
}

const EventPrinter = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    count: usize = 0,
    fn changed(ptr: ?*anyopaque, client: *network.Client) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.count += 1;
        writeJsonState(self.allocator, self.io, client.state()) catch {};
    }
};

fn runAction(allocator: std.mem.Allocator, io: std.Io, loop: *mainloop.MainLoop, client: *network.Client, action: network.Action) !void {
    var wait = Wait{ .allocator = allocator };
    defer if (wait.message.len > 0) allocator.free(wait.message);
    client.perform(action, &Wait.finished, &wait);
    const deadline = std.Io.Clock.awake.now(io).toMicroseconds() + 8_000_000;
    while (!wait.done and std.Io.Clock.awake.now(io).toMicroseconds() < deadline) {
        _ = loop.iteration(false);
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    if (!wait.done) return error.Timeout;
    if (!wait.ok) {
        std.debug.print("action failed: {s}\n", .{wait.message});
        return error.ActionFailed;
    }
}

pub fn main(ctx: fixture_util.Context) !void {
    const allocator = ctx.gpa;
    const io = ctx.io;
    const environ = ctx.environ;
    const loop = ctx.loop;
    const args = ctx.args;
    if (args.len < 2) return error.ExpectedCommand;
    const cmd = args[1];

    if (std.mem.eql(u8, cmd, "events")) {
        var printer = EventPrinter{ .allocator = allocator, .io = io };
        const client = try network.Client.create(allocator, io, environ, loop, &EventPrinter.changed, &printer);
        defer client.destroy();
        const deadline = std.Io.Clock.awake.now(io).toMicroseconds() + 10_000_000;
        while (std.Io.Clock.awake.now(io).toMicroseconds() < deadline) {
            _ = loop.iteration(false);
            io.sleep(.fromMilliseconds(10), .awake) catch {};
            if (printer.count >= 6) break;
        }
        return;
    }

    const client = try network.Client.create(allocator, io, environ, loop, null, null);
    defer client.destroy();
    try waitReady(io, loop, client);

    if (std.mem.eql(u8, cmd, "state")) {
        try writeJsonState(allocator, io, client.state());
    } else if (std.mem.eql(u8, cmd, "wifi") and args.len == 3) {
        try runAction(allocator, io, loop, client, .{ .wifi = std.mem.eql(u8, args[2], "on") });
    } else if (std.mem.eql(u8, cmd, "scan")) {
        try runAction(allocator, io, loop, client, .scan);
    } else if (std.mem.eql(u8, cmd, "connect-ap") and args.len >= 4) {
        const ap = client.state().ap(args[2]) orelse return error.ApNotFound;
        try runAction(allocator, io, loop, client, .{ .connect = .{ .network_path = ap.path, .ssid = ap.ssid, .password = args[3] } });
    } else if (std.mem.eql(u8, cmd, "connect-hidden") and args.len >= 4) {
        try runAction(allocator, io, loop, client, .{ .connect = .{ .ssid = args[2], .password = args[3], .hidden = true } });
    } else if (std.mem.eql(u8, cmd, "disconnect")) {
        try runAction(allocator, io, loop, client, .disconnect);
    } else if (std.mem.eql(u8, cmd, "forget") and args.len >= 3) {
        try runAction(allocator, io, loop, client, .{ .forget = args[2] });
    } else if (std.mem.eql(u8, cmd, "cancel")) {
        var wait = Wait{ .allocator = allocator };
        defer if (wait.message.len > 0) allocator.free(wait.message);
        client.perform(.scan, &Wait.finished, &wait);
        client.cancel(&wait);
        const deadline = std.Io.Clock.awake.now(io).toMicroseconds() + 2_000_000;
        while (!wait.done and std.Io.Clock.awake.now(io).toMicroseconds() < deadline) {
            _ = loop.iteration(false);
            io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        if (!wait.done or wait.ok) return error.CancelFailed;
    } else if (std.mem.eql(u8, cmd, "ui")) {
        defer @import("desktop").window.deinit(loop);
        var resources: Resources = .init(allocator, std.heap.page_allocator, io, environ);
        defer resources.deinit();
        const controls = quick.Controls.create(allocator, io, environ, loop, &resources);
        const deadline = std.Io.Clock.awake.now(io).toMicroseconds() + 5_000_000;
        while (controls.view.model.network_count == 0 and std.Io.Clock.awake.now(io).toMicroseconds() < deadline) {
            _ = loop.iteration(false);
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        try std.testing.expect(controls.view.model.network_count > 0);
        controls.view.submenu = .network;
        controls.redraw();
        controls.activate(.network0);
        if (controls.dialog == null) {
            controls.deinit();
            return error.DialogNotOpened;
        }
        try controls.dialog.?.entry.?.insert("quick-native-secret");
        controls.dialog.?.respond(true);
        while ((controls.dialog != null or controls.refs > 1) and std.Io.Clock.awake.now(io).toMicroseconds() < deadline) {
            _ = loop.iteration(false);
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        controls.deinit();
        const ui = settings.Settings.create(allocator, io, environ, loop, &resources, .network, null);
        ui.showPage(.wifi);
        ui.showPage(.saved);
        ui.showPage(.network);
        ui.ui.close();
        const close_deadline = std.Io.Clock.awake.now(io).toMicroseconds() + 5_000_000;
        while ((!ui.closed or ui.network_operations != 0) and std.Io.Clock.awake.now(io).toMicroseconds() < close_deadline) {
            _ = loop.iteration(false);
            io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        try std.testing.expect(ui.closed and ui.network_operations == 0);
        ui.destroy();
    } else {
        return error.UnknownCommand;
    }
}
