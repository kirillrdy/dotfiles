//! Session-owned device connections shared by panel indicators and controls.
const std = @import("std");
const mainloop = @import("desktop-loop");
const audio = @import("desktop-audio.zig");
const battery = @import("desktop-battery.zig");
const network = @import("desktop-network.zig");
pub const Event = enum { audio, battery, network };
pub const Subscriber = struct {
    context: ?*anyopaque,
    changed: *const fn (?*anyopaque, *Service, Event) void,
};
pub const Service = struct {
    allocator: std.mem.Allocator,
    audio_service: ?*audio.Service = null,
    battery_service: ?*battery.Service = null,
    network_client: ?*network.Client = null,
    battery_state: battery.State = .{},
    subscribers: std.ArrayList(*Subscriber) = .empty,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop) !*Service {
        const self = try allocator.create(Service);
        self.* = .{ .allocator = allocator };
        self.audio_service = audio.Service.create(allocator, io, environ, loop, &audioChanged, self) catch null;
        self.battery_service = battery.Service.create(allocator, io, loop, .{}, &batteryChanged, self) catch null;
        self.network_client = network.Client.create(allocator, io, environ, loop, &networkChanged, self) catch null;
        return self;
    }
    pub fn destroy(self: *Service) void {
        std.debug.assert(self.subscribers.items.len == 0);
        if (self.audio_service) |service| service.destroy();
        if (self.battery_service) |service| service.destroy();
        if (self.network_client) |client| client.destroy();
        self.subscribers.deinit(self.allocator);
        self.allocator.destroy(self);
    }
    pub fn subscribe(self: *Service, subscriber: *Subscriber) void {
        self.subscribers.append(self.allocator, subscriber) catch @panic("out of memory");
        for (std.enums.values(Event)) |event| subscriber.changed(subscriber.context, self, event);
    }
    pub fn unsubscribe(self: *Service, subscriber: *Subscriber) void {
        for (self.subscribers.items, 0..) |entry, i| if (entry == subscriber) {
            _ = self.subscribers.orderedRemove(i);
            return;
        };
    }
    fn notify(self: *Service, event: Event) void {
        var i: usize = 0;
        while (i < self.subscribers.items.len) {
            const subscriber = self.subscribers.items[i];
            subscriber.changed(subscriber.context, self, event);
            if (i < self.subscribers.items.len and self.subscribers.items[i] == subscriber) i += 1;
        }
    }
    fn audioChanged(ptr: ?*anyopaque, _: *audio.Service) void {
        const self: *Service = @ptrCast(@alignCast(ptr));
        self.notify(.audio);
    }
    fn batteryChanged(ptr: ?*anyopaque, state: battery.State) void {
        const self: *Service = @ptrCast(@alignCast(ptr));
        self.battery_state = state;
        self.notify(.battery);
    }
    fn networkChanged(ptr: ?*anyopaque, _: *network.Client) void {
        const self: *Service = @ptrCast(@alignCast(ptr));
        self.notify(.network);
    }
};

test "device subscribers receive initial state and detach before destruction" {
    const allocator = std.testing.allocator;
    const Observer = struct {
        events: [3]usize = @splat(0),
        detach: bool = false,
        subscription: Subscriber = undefined,
        fn changed(ptr: ?*anyopaque, service: *Service, event: Event) void {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            self.events[@backingInt(event)] += 1;
            if (self.detach) service.unsubscribe(&self.subscription);
        }
    };
    const service = try allocator.create(Service);
    service.* = .{ .allocator = allocator };
    defer service.destroy();
    var first: Observer = .{};
    var second: Observer = .{};
    first.subscription = .{ .context = &first, .changed = &Observer.changed };
    second.subscription = .{ .context = &second, .changed = &Observer.changed };
    service.subscribe(&first.subscription);
    service.subscribe(&second.subscription);
    try std.testing.expectEqual([3]usize{ 1, 1, 1 }, first.events);
    first.detach = true;
    service.notify(.audio);
    service.notify(.audio);
    try std.testing.expectEqual([3]usize{ 2, 1, 1 }, first.events);
    try std.testing.expectEqual([3]usize{ 3, 1, 1 }, second.events);
    service.unsubscribe(&second.subscription);
}
