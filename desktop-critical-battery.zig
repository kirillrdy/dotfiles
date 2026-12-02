//! Critical-battery protection for the session: after a grace period on battery
//! at the action level, ask logind for hybrid sleep, hibernation or power-off.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const mainloop = @import("desktop-loop.zig");
const dbus = @import("dbus");
const dbus_loop = @import("desktop-dbus-loop.zig");
const battery = @import("desktop-battery.zig");
const login = "org.freedesktop.login1";
const login_path = "/org/freedesktop/login1";
const login_iface = login ++ ".Manager";
pub const Policy = struct {
    since: ?i64 = null,
    done: bool = false,
    retry_at: i64 = 0,
    generation: u64 = 0,
    pub fn update(self: *Policy, value: battery.State, now: i64, delay: i64) bool {
        if (value.warning() != .action) {
            if (self.since != null) self.generation +%= 1;
            self.since = null;
            self.done = false;
            self.retry_at = 0;
            return false;
        }
        if (self.since == null) self.since = now;
        return !self.done and now >= self.retry_at and now - self.since.? >= delay;
    }
};
pub const Options = struct {
    /// Re-read just before acting; tests supply their own tree.
    backend: battery.Backend = .{},
    action_delay_us: i64 = 20 * 1000000,
};
/// Fed battery readings by its owner; acts through logind on the system bus.
pub const Guard = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    backend: battery.Backend,
    action_delay_us: i64,
    bus: *dbus_loop.Source,
    state: battery.State = .{},
    policy: Policy = .{},
    jobs: std.ArrayList(*Job) = .empty,
    timer: u32 = 0,
    stopping: bool = false,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, options: Options) !*Guard {
        const bus = try dbus_loop.acquire(allocator, io, environ, loop, .system);
        errdefer dbus_loop.release(bus);
        const self = try allocator.create(Guard);
        self.* = .{ .allocator = allocator, .io = io, .loop = loop, .backend = options.backend, .action_delay_us = options.action_delay_us, .bus = bus };
        self.timer = loop.timeout(250, self, tick);
        return self;
    }
    /// Waits for logind calls already sent; jobs re-reading sysfs finish first.
    pub fn destroy(self: *Guard) void {
        self.stopping = true;
        _ = self.loop.remove(self.timer);
        var index: usize = 0;
        while (index < self.jobs.items.len) {
            const job = self.jobs.items[index];
            if (job.serial == 0) {
                index += 1;
                continue;
            }
            self.connection().cancel(job.serial);
            job.serial = 0;
            job.finish(false);
            index = 0;
        }
        while (self.jobs.items.len > 0) _ = self.loop.iteration(true);
        self.jobs.deinit(self.allocator);
        dbus_loop.release(self.bus);
        self.allocator.destroy(self);
    }
    pub fn update(self: *Guard, value: battery.State) void {
        if (self.stopping) return;
        self.state = value;
        _ = self.policy.update(value, std.Io.Clock.awake.now(self.io).toMicroseconds(), self.action_delay_us);
    }
    fn connection(self: *Guard) *dbus.Connection {
        return self.bus.connection;
    }
    fn tick(self: *Guard) bool {
        if (self.policy.update(self.state, std.Io.Clock.awake.now(self.io).toMicroseconds(), self.action_delay_us)) {
            self.policy.done = true;
            Job.start(self) catch {
                self.policy.done = false;
                self.policy.retry_at = std.Io.Clock.awake.now(self.io).toMicroseconds() + 60 * 1000000;
            };
        }
        return true;
    }
};
/// One critical action: the first action logind allows, after re-reading the batteries.
const Job = struct {
    guard: *Guard,
    generation: u64,
    index: usize = 0,
    stage: enum { capability, action } = .capability,
    serial: u32 = 0,
    fresh: battery.State = .{},
    const capabilities = [_][]const u8{ "CanHybridSleep", "CanHibernate", "CanPowerOff" };
    const actions = [_][]const u8{ "HybridSleep", "Hibernate", "PowerOff" };
    fn start(guard: *Guard) !void {
        const self = try guard.allocator.create(Job);
        errdefer guard.allocator.destroy(self);
        self.* = .{ .guard = guard, .generation = guard.policy.generation };
        try guard.jobs.append(guard.allocator, self);
        self.next();
    }
    fn current(self: *Job) bool {
        return !self.guard.stopping and self.generation == self.guard.policy.generation;
    }
    fn finish(self: *Job, success: bool) void {
        const guard = self.guard;
        if (!success and self.current()) {
            guard.policy.done = false;
            guard.policy.retry_at = std.Io.Clock.awake.now(guard.io).toMicroseconds() + 60 * 1000000;
            std.log.warn("battery: critical power action unavailable; retrying in one minute", .{});
        }
        for (guard.jobs.items, 0..) |job, i| if (job == self) {
            _ = guard.jobs.orderedRemove(i);
            break;
        };
        guard.allocator.destroy(self);
    }
    fn call(self: *Job, member: []const u8, args: anytype, timeout: u32) void {
        self.serial = self.guard.connection().call(.{ .destination = login, .path = login_path, .interface = login_iface, .member = member }, args, timeout, &completed, self) catch return self.finish(false);
    }
    fn next(self: *Job) void {
        if (!self.current() or self.index >= capabilities.len) return self.finish(false);
        self.stage = .capability;
        self.call(capabilities[self.index], .{}, 3000);
    }
    fn completed(data: ?*anyopaque, reply: dbus.Reply) void {
        const self: *Job = @ptrCast(@alignCast(data));
        self.serial = 0;
        if (!self.current()) return self.finish(false);
        const message = switch (reply) {
            .ok => |value| value,
            // A refused capability or a failed action falls back to the next action.
            .failed => {
                self.index += 1;
                return self.next();
            },
        };
        if (self.stage == .action) return self.finish(true);
        const status = message.read(struct { []const u8 }) catch .{""};
        if (std.mem.eql(u8, status[0], "yes")) {
            // Re-read AC and every battery after capability negotiation, before acting.
            self.guard.loop.background(self, validateWork, validated);
            return;
        }
        self.index += 1;
        self.next();
    }
    fn validateWork(self: *Job) void {
        self.fresh = self.guard.backend.read(self.guard.io);
    }
    fn validated(self: *Job) void {
        if (!self.current()) return self.finish(false);
        self.guard.update(self.fresh);
        if (!self.current() or self.fresh.warning() != .action) return self.finish(false);
        self.stage = .action;
        std.log.warn("battery: critical battery level; requesting {s}", .{actions[self.index]});
        self.call(actions[self.index], .{false}, 60000);
    }
};

test "critical battery policy cancels on AC or invalid data and acts once after the grace period" {
    var policy = Policy{};
    var state = battery.State{ .present = true, .percent = 2, .state = 2, .on_battery = true };
    try std.testing.expect(!policy.update(state, 100, 20));
    try std.testing.expect(!policy.update(state, 119, 20));
    try std.testing.expect(policy.update(state, 120, 20));
    policy.done = true;
    try std.testing.expect(!policy.update(state, 140, 20));
    state.on_battery = false;
    try std.testing.expect(!policy.update(state, 145, 20));
    const generation = policy.generation;
    state.on_battery = true;
    try std.testing.expect(!policy.update(state, 150, 20));
    try std.testing.expect(policy.update(state, 170, 20));
    state.percent = std.math.nan(f64);
    try std.testing.expect(!policy.update(state, 171, 20));
    try std.testing.expect(policy.generation > generation);
    state.percent = 1;
    try std.testing.expect(!policy.update(state, 180, 20));
    policy.retry_at = 250;
    try std.testing.expect(!policy.update(state, 230, 20));
    try std.testing.expect(policy.update(state, 250, 20));
}
