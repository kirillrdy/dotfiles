//! System battery policy and core read-only UPower status compatibility.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const linux = std.os.linux;
const mainloop = @import("desktop-loop.zig");
const dbus = @import("dbus");
const dbus_loop = @import("desktop-dbus-loop.zig");
const battery = @import("desktop-battery.zig");
const name = "org.freedesktop.UPower";
const root = "/org/freedesktop/UPower";
const display = root ++ "/devices/DisplayDevice";
const device = root ++ "/devices/battery_system";
const iface = name ++ ".Device";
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
    source: battery.Options = .{},
    lid_root: [:0]const u8 = "/proc/acpi/button/lid",
    // Fixtures supply their own tree and private logind; production has no overrides.
    action_delay_us: i64 = 20 * 1000000,
};
const Lid = struct { present: bool = false, closed: bool = false };
fn lidState(io: std.Io, directory: [:0]const u8) Lid {
    var dir = std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true }) catch return .{};
    defer dir.close(io);
    var iterator = dir.iterate();
    var result = Lid{};
    while (iterator.next(io) catch null) |entry| {
        const item = entry.name;
        if (item.len == 0 or item[0] == '.') continue;
        var path: [4096]u8 = undefined;
        const file_path = std.fmt.bufPrint(&path, "{s}/{s}/state", .{ directory, item }) catch continue;
        var file = std.Io.Dir.cwd().openFile(io, file_path, .{ .follow_symlinks = false }) catch continue;
        defer file.close(io);
        var buffer: [64]u8 = undefined;
        var bufs = [_][]u8{&buffer};
        const count = file.readStreaming(io, &bufs) catch continue;
        if (count == 0 or count == buffer.len) continue;
        const text = buffer[0..count];
        if (std.mem.indexOf(u8, text, "open") != null) result.present = true;
        if (std.mem.indexOf(u8, text, "closed") != null) result = .{ .present = true, .closed = true };
    }
    return result;
}
const Server = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    options: Options,
    connection: *dbus.Connection,
    service: ?*battery.Service = null,
    cancel: *mainloop.Cancellable,
    state: battery.State = .{},
    lid: Lid = .{},
    policy: Policy = .{},
    update_time: u64 = 0,
    jobs: std.ArrayList(*Job) = .empty,
    stopping: bool = false,
    tick_count: u32 = 0,

    fn property(self: *Server, object: []const u8, key: []const u8, arena: std.mem.Allocator) ?dbus.Value {
        const value = self.state;
        if (std.mem.eql(u8, object, root)) {
            if (std.mem.eql(u8, key, "DaemonVersion")) return .{ .string = "desktop-zig-0.1.0" };
            if (std.mem.eql(u8, key, "OnBattery")) return .{ .boolean = value.on_battery };
            if (std.mem.eql(u8, key, "LidIsPresent")) return .{ .boolean = self.lid.present };
            if (std.mem.eql(u8, key, "LidIsClosed")) return .{ .boolean = self.lid.closed };
            return null;
        }
        if (std.mem.eql(u8, key, "NativePath")) return .{ .string = self.options.source.backend.root };
        if (std.mem.eql(u8, key, "Vendor") or std.mem.eql(u8, key, "Serial")) return .{ .string = "" };
        if (std.mem.eql(u8, key, "Model")) return .{ .string = "System batteries" };
        if (std.mem.eql(u8, key, "UpdateTime")) return .{ .uint64 = self.update_time };
        if (std.mem.eql(u8, key, "Type")) return .{ .uint32 = 2 };
        if (std.mem.eql(u8, key, "State")) return .{ .uint32 = value.state };
        if (std.mem.eql(u8, key, "Technology")) return .{ .uint32 = 0 };
        if (std.mem.eql(u8, key, "WarningLevel")) return .{ .uint32 = @backingInt(value.warning()) };
        if (std.mem.eql(u8, key, "PowerSupply") or std.mem.eql(u8, key, "IsRechargeable")) return .{ .boolean = true };
        if (std.mem.eql(u8, key, "HasHistory") or std.mem.eql(u8, key, "HasStatistics") or std.mem.eql(u8, key, "Online")) return .{ .boolean = false };
        if (std.mem.eql(u8, key, "IsPresent")) return .{ .boolean = if (std.mem.eql(u8, object, display)) value.visible() else value.present };
        if (std.mem.eql(u8, key, "ChargeThresholdEnabled")) return .{ .boolean = value.charge_threshold };
        if (std.mem.eql(u8, key, "TimeToEmpty")) return .{ .int64 = value.time_to_empty };
        if (std.mem.eql(u8, key, "TimeToFull")) return .{ .int64 = value.time_to_full };
        if (std.mem.eql(u8, key, "Energy")) return .{ .double = value.energy };
        if (std.mem.eql(u8, key, "EnergyFull")) return .{ .double = value.energy_full };
        if (std.mem.eql(u8, key, "EnergyFullDesign")) return .{ .double = value.energy_full_design };
        if (std.mem.eql(u8, key, "Capacity")) return .{ .double = value.capacity };
        if (std.mem.eql(u8, key, "EnergyRate")) return .{ .double = value.energy_rate };
        if (std.mem.eql(u8, key, "Percentage")) return .{ .double = if (value.visible()) value.percent else 0 };
        if (std.mem.eql(u8, key, "EnergyEmpty") or std.mem.eql(u8, key, "Voltage") or std.mem.eql(u8, key, "Temperature") or std.mem.eql(u8, key, "Luminosity")) return .{ .double = 0 };
        if (std.mem.eql(u8, key, "ChargeCycles")) return .{ .int32 = -1 };
        if (std.mem.eql(u8, key, "IconName")) {
            var buffer: [100]u8 = undefined;
            const icon = value.icon(&buffer) catch return null;
            return .{ .string = arena.dupe(u8, icon) catch return null };
        }
        return null;
    }
    fn getProperty(context: ?*anyopaque, path: []const u8, _: []const u8, key: []const u8, arena: std.mem.Allocator) ?dbus.Value {
        return @as(*Server, @ptrCast(@alignCast(context))).property(path, key, arena);
    }
    fn methodCall(context: ?*anyopaque, message: *const dbus.Message) void {
        const self: *Server = @ptrCast(@alignCast(context));
        const member = message.member orelse "";
        const connection = self.connection;
        if (std.mem.eql(u8, member, "Refresh")) {
            self.service.?.refresh();
            connection.reply(message, .{}) catch {};
        } else if (std.mem.eql(u8, member, "GetDisplayDevice")) {
            connection.reply(message, .{dbus.ObjectPath{ .value = display }}) catch {};
        } else if (std.mem.eql(u8, member, "GetCriticalAction")) {
            Job.start(self, message) catch connection.replyError(message, "org.freedesktop.UPower.Error.LimitsExceeded", "Too many requests") catch {};
        } else {
            const devices: []const dbus.ObjectPath = if (std.mem.eql(u8, member, "EnumerateDevices") and self.state.present) &.{.{ .value = device }} else &.{};
            connection.reply(message, .{devices}) catch {};
        }
    }
    fn changed(data: ?*anyopaque, value: battery.State) void {
        const self: *Server = @ptrCast(@alignCast(data));
        if (self.stopping) return;
        const was_present = self.state.present;
        self.state = value;
        self.update_time = @intCast(@divTrunc(std.Io.Clock.real.now(self.io).toMicroseconds(), 1000000));
        _ = self.policy.update(value, std.Io.Clock.awake.now(self.io).toMicroseconds(), self.options.action_delay_us);
        self.connection.emitPropertiesChanged(root, name) catch {};
        self.connection.emitPropertiesChanged(display, iface) catch {};
        self.connection.emitPropertiesChanged(device, iface) catch {};
        if (was_present != value.present) self.connection.emit(root, name, if (value.present) "DeviceAdded" else "DeviceRemoved", .{dbus.ObjectPath{ .value = device }}) catch {};
    }
    fn tick(self: *Server) bool {
        self.tick_count +%= 1;
        if (self.tick_count % 4 == 0) {
            const lid = lidState(self.io, self.options.lid_root);
            if (!std.meta.eql(lid, self.lid)) {
                self.lid = lid;
                self.connection.emitPropertiesChanged(root, name) catch {};
            }
        }
        if (self.policy.update(self.state, std.Io.Clock.awake.now(self.io).toMicroseconds(), self.options.action_delay_us)) {
            self.policy.done = true;
            Job.start(self, null) catch {
                self.policy.done = false;
                self.policy.retry_at = std.Io.Clock.awake.now(self.io).toMicroseconds() + 60 * 1000000;
            };
        }
        return true;
    }
    fn deinit(self: *Server) void {
        self.stopping = true;
        self.cancel.cancel();
        // Calls still waiting on logind are dropped; jobs re-reading sysfs finish on cancellation.
        var index: usize = 0;
        while (index < self.jobs.items.len) {
            const job = self.jobs.items[index];
            if (job.serial == 0) {
                index += 1;
                continue;
            }
            self.connection.cancel(job.serial);
            job.serial = 0;
            job.finish(false);
            index = 0;
        }
        if (self.service) |service| {
            service.stop();
            while (service.pending or self.jobs.items.len > 0) _ = self.loop.iteration(true);
            service.destroy();
        } else while (self.jobs.items.len > 0) _ = self.loop.iteration(true);
        self.jobs.deinit(self.allocator);
        self.cancel.unref();
    }
};

const Job = struct {
    server: *Server,
    invocation: ?dbus.Invocation = null,
    generation: u64,
    index: usize = 0,
    stage: enum { capability, action } = .capability,
    serial: u32 = 0,
    fresh: battery.State = .{},
    const capabilities = [_][]const u8{ "CanHybridSleep", "CanHibernate", "CanPowerOff" };
    const actions = [_][]const u8{ "HybridSleep", "Hibernate", "PowerOff" };
    fn start(server: *Server, message: ?*const dbus.Message) !void {
        if (message != null and server.jobs.items.len >= 32) return error.TooManyRequests;
        const self = try server.allocator.create(Job);
        errdefer server.allocator.destroy(self);
        self.* = .{ .server = server, .generation = server.policy.generation };
        if (message) |value| self.invocation = try server.connection.hold(value);
        errdefer if (self.invocation) |*invocation| invocation.release(server.allocator);
        try server.jobs.append(server.allocator, self);
        self.next();
    }
    fn current(self: *Job) bool {
        return !self.server.stopping and (self.invocation != null or self.generation == self.server.policy.generation);
    }
    fn finish(self: *Job, success: bool) void {
        const server = self.server;
        if (self.invocation) |*invocation| {
            if (success) server.connection.answer(invocation, .{actions[self.index]}) catch {} else server.connection.answerError(invocation, "org.freedesktop.UPower.Error.NotSupported", "No critical power action is available") catch {};
        } else if (!success and self.current()) {
            server.policy.done = false;
            server.policy.retry_at = std.Io.Clock.awake.now(server.io).toMicroseconds() + 60 * 1000000;
            std.log.warn("battery: critical power action unavailable; retrying in one minute", .{});
        }
        for (server.jobs.items, 0..) |job, i| if (job == self) {
            _ = server.jobs.orderedRemove(i);
            break;
        };
        server.allocator.destroy(self);
    }
    fn call(self: *Job, member: []const u8, args: anytype, timeout: u32) void {
        self.serial = self.server.connection.call(.{ .destination = login, .path = login_path, .interface = login_iface, .member = member }, args, timeout, &completed, self) catch return self.finish(false);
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
            if (self.invocation != null) return self.finish(true);
            // Re-read AC and every battery after capability negotiation, before acting.
            self.server.loop.background(self, validateWork, validated);
            return;
        }
        self.index += 1;
        self.next();
    }
    fn validateWork(self: *Job) void {
        self.fresh = self.server.options.source.backend.read(self.server.io);
    }
    fn validated(self: *Job) void {
        if (!self.current()) return self.finish(false);
        Server.changed(self.server, self.fresh);
        if (!self.current() or self.fresh.warning() != .action) return self.finish(false);
        self.stage = .action;
        std.log.warn("battery: critical battery level; requesting {s}", .{actions[self.index]});
        self.call(actions[self.index], .{false}, 60000);
    }
};
fn quit(self: *Server) bool {
    self.stopping = true;
    return true;
}
pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop) !void {
    if (linux.geteuid() != 0) return error.RequiresRoot;
    return runWithOptions(.{}, allocator, io, environ, loop);
}
pub fn runWithOptions(options: Options, allocator: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop) !void {
    var introspection = try dbus.Introspection.parse(allocator, @embedFile("desktop-battery.xml"));
    defer introspection.deinit();
    const source = dbus_loop.Source.open(allocator, io, environ, loop, .system) catch return error.NoSystemBus;
    defer source.destroy();
    const connection = source.connection;
    var server = Server{ .allocator = allocator, .io = io, .loop = loop, .options = options, .connection = connection, .cancel = mainloop.Cancellable.create(loop), .lid = lidState(io, options.lid_root) };
    defer server.deinit();
    const manager = introspection.find(name) orelse return error.InvalidXml;
    const device_info = introspection.find(iface) orelse return error.InvalidXml;
    _ = try connection.exportObject(root, manager, &Server.methodCall, &Server.getProperty, &server);
    _ = try connection.exportObject(display, device_info, &Server.methodCall, &Server.getProperty, &server);
    _ = try connection.exportObject(device, device_info, &Server.methodCall, &Server.getProperty, &server);
    server.service = try battery.Service.createWithOptions(allocator, io, loop, options.source, &Server.changed, &server);
    if ((connection.requestName(name, 4) catch return error.NameUnavailable) != 1) return error.NameUnavailable;
    const timer = loop.timeout(250, &server, Server.tick);
    const term = loop.signal(mainloop.SIGTERM, &server, quit);
    const interrupt = loop.signal(mainloop.SIGINT, &server, quit);
    defer {
        _ = loop.remove(timer);
        _ = loop.remove(term);
        _ = loop.remove(interrupt);
    }
    while (!server.stopping and !connection.closed) _ = loop.iteration(true);
    if (!server.stopping) return error.SystemBusDisconnected;
}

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
