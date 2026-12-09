//! Shared collectors: blocking device and API queries run on background threads.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const mainloop = @import("desktop-loop");
const data = @import("desktop-panel-data.zig");
const devices = @import("desktop-devices.zig");
const battery = @import("desktop-battery.zig");
const panel = @import("desktop-panel.zig");
const Resources = @import("desktop-resources.zig").Resources;
const kinds = [_][]const u8{ "monitors", "status", "disk", "codex", "claude", "antigravity" };
const intervals = [_]u32{ 1, 10, 10, 240, 240, 240 }; // Half-second ticks.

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
    /// WB_PANEL_DEMO=1 shows fixed values for screenshots instead of live data.
    demo: bool = false,

    pub fn start(self: *Service) void {
        self.demo = std.mem.eql(u8, self.environ.get("WB_PANEL_DEMO") orelse "", "1");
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
            if (!source.busy) source.launch();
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
        if (self.index == 1 and !self.owner.demo) {
            if (self.owner.devices.network_client) |client| data.addNetwork(alloc, &update, client.state()) catch return;
            data.addAudio(alloc, &update, if (self.owner.devices.audio_service) |service| service.state(.output) else null, if (self.owner.devices.audio_service) |service| service.state(.input) else null) catch return;
            data.addBattery(alloc, &update, self.owner.devices.battery_state) catch return;
        }
        self.owner.panel.update(kind, update);
    }
    fn launch(self: *Source) void {
        self.busy = true;
        self.remaining = intervals[self.index];
        self.owner.loop.background(self, work, done);
    }

    fn work(self: *Source) ?*Output {
        const output = self.owner.allocator.create(Output) catch return null;
        output.* = .{ .allocator = self.owner.allocator, .arena = std.heap.ArenaAllocator.init(self.owner.allocator), .value = undefined };
        const alloc = output.arena.allocator();
        const result = blk: {
            if (self.index == 0) {
                if (self.monitor == null) self.monitor = data.Monitor.init(alloc, self.owner.io) catch break :blk null;
                break :blk self.monitor.?.sample(alloc, self.owner.io, self.owner.demo) catch null;
            }
            break :blk data.sample(alloc, self.owner.io, self.owner.environ, self.owner.resources.localZone(), kinds[self.index], self.owner.demo) catch null;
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
        self.busy = false;
        const kind = kinds[self.index];
        if (output) |out| {
            if (self.cached) |old| old.destroy();
            self.cached = out;
            self.usage_error = "";
        } else if (data.isUsage(kind)) {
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
