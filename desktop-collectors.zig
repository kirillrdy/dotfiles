//! Shared collectors: blocking device and API queries run on background threads.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const env = @import("desktop-env");
const mainloop = @import("desktop-loop.zig");
const data = @import("desktop-panel-data.zig");
const devices = @import("desktop-devices.zig");
const battery = @import("desktop-battery.zig");
const panel = @import("desktop-panel.zig");
const Resources = @import("desktop-resources.zig").Resources;
const kinds = [_][]const u8{ "monitors", "status", "disk", "codex", "claude", "antigravity" };
const intervals = [_]u32{ 1, 10, 10, 240, 240, 240 }; // Half-second ticks.
const usage_timeout_seconds = 15;
const usage_timeout_message = "Usage refresh timed out";

pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    /// The local time zone for usage times.
    resources: *Resources,
    panel: *panel.Service,
    sources: [kinds.len]Source = undefined,
    timer: u32 = 0,
    dead: bool = false,
    revision: u64 = 0,
    devices: *devices.Service,
    subscription: devices.Subscriber = undefined,
    battery_alerts: battery.Alerts = .{},

    pub fn start(self: *Service) void {
        for (&self.sources, 0..) |*source, i| source.* = .{ .owner = self, .index = i };
        self.subscription = .{ .context = self, .changed = &deviceChanged };
        self.devices.subscribe(&self.subscription);
        _ = tick(self);
        self.timer = self.loop.timeout(500, self, tick);
    }

    pub fn refresh(self: *Service, kind: []const u8) void {
        if (self.dead) return;
        for (&self.sources, kinds) |*source, name| if (std.mem.eql(u8, kind, name)) {
            source.remaining = 0;
            if (!source.busy) {
                source.launch();
            } else if (source.usage_error.len != 0) {
                source.publish(name);
            }
        };
    }

    fn tick(self: *Service) bool {
        const revision = self.panel.revision();
        for (&self.sources, kinds) |*source, kind| {
            // Initialize new panels without repeatedly repainting unchanged data.
            if (revision != self.revision) source.publish(kind);
            if (source.remaining > 0) source.remaining -= 1;
            if (source.remaining == 0 and !source.busy) source.launch();
        }
        self.revision = revision;
        return true;
    }

    fn deviceChanged(ptr: ?*anyopaque, service: *devices.Service, event: devices.Event) void {
        const self: *Service = @ptrCast(@alignCast(ptr));
        if (self.dead) return;
        if (event == .battery) if (self.battery_alerts.update(service.battery_state)) |level| battery.notifyWarning(self.allocator, self.io, self.environ, self.loop, level);
        self.sources[1].publish("status");
    }
    pub fn deinit(self: *Service) void {
        self.dead = true;
        self.devices.unsubscribe(&self.subscription);
        if (self.timer != 0) _ = self.loop.remove(self.timer);
        for (&self.sources) |*source| {
            source.clearDeadline();
            while (source.busy) _ = self.loop.iteration(true);
            if (source.cached) |output| output.destroy();
        }
    }
};
const Source = struct {
    owner: *Service,
    index: usize,
    remaining: u32 = 0,
    busy: bool = false,
    usage_deadline: u32 = 0,
    usage_error: []const u8 = "",
    cached: ?*Output = null,
    monitor: ?data.Monitor = null, // Accessed only by this source's worker.

    fn publish(self: *Source, kind: []const u8) void {
        const placeholder = [_]data.Item{.{ .icon = data.usageIcon(kind), .text = "—" }};
        var update = if (self.cached) |output| output.value else if (self.usage_error.len != 0) data.Update{ .items = &placeholder } else return;
        if (self.usage_error.len != 0) {
            update.tooltip = self.usage_error;
            update.@"error" = self.usage_error;
        }
        var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        if (self.index == 1 and !std.mem.eql(u8, self.owner.environ.get("WB_PANEL_DEMO") orelse "", "1")) {
            if (self.owner.devices.network_client) |client| data.addNetwork(alloc, &update, client.state()) catch return;
            data.addAudio(alloc, &update, if (self.owner.devices.audio_service) |service| service.state(.output) else null, if (self.owner.devices.audio_service) |service| service.state(.input) else null) catch return;
            data.addBattery(alloc, &update, self.owner.devices.battery_state) catch return;
        }
        self.owner.panel.update(kind, update);
    }
    fn launch(self: *Source) void {
        self.busy = true;
        self.remaining = intervals[self.index];
        if (data.isUsage(kinds[self.index])) {
            self.usage_error = "";
            self.usage_deadline = self.owner.loop.timeoutSeconds(usage_timeout_seconds, self, usageTimedOut);
        }
        self.owner.loop.background(self, work, done);
    }

    fn clearDeadline(self: *Source) void {
        if (self.usage_deadline == 0) return;
        _ = self.owner.loop.remove(self.usage_deadline);
        self.usage_deadline = 0;
    }

    fn usageTimedOut(self: *Source) bool {
        self.usage_deadline = 0;
        self.usage_error = usage_timeout_message;
        // Keep one worker per source. A late result can still update the panel.
        if (!self.owner.dead) self.publish(kinds[self.index]);
        return false;
    }

    fn work(self: *Source) ?*Output {
        const output = self.owner.allocator.create(Output) catch return null;
        output.* = .{ .allocator = self.owner.allocator, .arena = std.heap.ArenaAllocator.init(self.owner.allocator), .value = undefined };
        const alloc = output.arena.allocator();
        const demo = std.mem.eql(u8, self.owner.environ.get("WB_PANEL_DEMO") orelse "", "1");
        const result = blk: {
            if (self.index == 0) {
                if (self.monitor == null) self.monitor = data.Monitor.init(alloc, self.owner.io) catch break :blk null;
                break :blk self.monitor.?.sample(alloc, self.owner.io, demo) catch null;
            }
            break :blk data.sample(alloc, self.owner.io, self.owner.environ, self.owner.resources.localZone(), kinds[self.index], demo) catch null;
        };
        // Transfer the arena and its typed update to the main thread.
        if (result) |value| {
            output.value = value;
            return output;
        }
        output.destroy();
        return null;
    }

    fn done(self: *Source, output: ?*Output) void {
        self.clearDeadline();
        self.busy = false;
        const kind = kinds[self.index];
        if (output) |out| {
            if (self.cached) |old| old.destroy();
            self.cached = out;
            self.usage_error = "";
        } else if (data.isUsage(kind) and self.usage_error.len == 0) {
            self.usage_error = "Usage refresh failed";
        }
        if (!self.owner.dead and (output != null or self.usage_error.len != 0)) self.publish(kind);
    }
};
const Output = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    value: data.Update,
    fn destroy(self: *Output) void {
        self.arena.deinit();
        self.allocator.destroy(self);
    }
};

test "a stalled usage refresh reports its timeout and accepts a late result" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var panels: panel.Service = undefined;
    panels.app.panels = .empty;
    var resources: Resources = .init(allocator, std.heap.page_allocator, io, environ);
    defer resources.deinit();
    var service: Service = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = &resources, .panel = &panels, .devices = undefined };
    for (&service.sources, 0..) |*source, index| source.* = .{ .owner = &service, .index = index };
    const source = &service.sources[kinds.len - 1];
    source.busy = true;
    source.usage_deadline = loop.timeout(0, source, Source.usageTimedOut);
    defer source.clearDeadline();

    _ = loop.iteration(false);
    try std.testing.expectEqualStrings(usage_timeout_message, source.usage_error);
    try std.testing.expectEqual(@as(u32, 0), source.usage_deadline);
    service.refresh("antigravity");
    try std.testing.expect(source.busy);
    try std.testing.expectEqualStrings(usage_timeout_message, source.usage_error);

    const output = try allocator.create(Output);
    output.* = .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator), .value = .{} };
    source.done(output);
    defer source.cached.?.destroy();
    try std.testing.expect(!source.busy);
    try std.testing.expectEqualStrings("", source.usage_error);
    try std.testing.expectEqual(output, source.cached.?);
}
