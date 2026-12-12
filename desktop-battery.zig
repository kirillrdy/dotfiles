//! Native Linux power-supply monitoring, shared by the panel and system power policy.
const std = @import("std");
const linux = std.os.linux;
const mainloop = @import("desktop-loop");
const fdio = @import("desktop-fd");
// Test builds account for service state and asynchronous callback allocations.

pub const State = struct {
    present: bool = false,
    on_battery: bool = false,
    energy: f64 = 0,
    energy_full: f64 = 0,
    energy_full_design: f64 = 0,
    capacity: f64 = 0,
    /// Charge cycles reported by a single battery; zero when unknown or aggregated.
    cycle_count: u32 = 0,
    energy_rate: f64 = 0,
    percent: f64 = 0,
    state: u32 = 0,
    time_to_empty: i64 = 0,
    time_to_full: i64 = 0,
    charge_threshold: bool = false,

    pub fn warning(self: State) Warning {
        if (!self.visible() or !self.on_battery or (self.state != 2 and self.state != 3 and self.state != 6)) return .none;
        if (self.percent <= 2) return .action;
        if (self.percent <= 5) return .critical;
        if (self.percent <= 20) return .low;
        return .discharging;
    }
    pub fn visible(self: State) bool {
        return self.present and std.math.isFinite(self.percent) and self.percent >= 0 and self.percent <= 100;
    }
    pub fn icon(self: State, buffer: []u8) ![]u8 {
        if (!self.visible()) return std.fmt.bufPrint(buffer, "battery-missing-symbolic", .{});
        // Full batteries can report slightly less than 100%; Adwaita only
        // provides the charged icon at level 100.
        if (self.state == 4 or (self.state == 1 and self.percent >= 100)) return std.fmt.bufPrint(buffer, "battery-level-100-charged-symbolic", .{});
        const level: u32 = @as(u32, @intFromFloat(self.percent)) / 10 * 10;
        const suffix: []const u8 = if (self.state == 1) "-charging" else if (self.state == 5 and self.charge_threshold) "-plugged-in" else "";
        return std.fmt.bufPrint(buffer, "battery-level-{d}{s}-symbolic", .{ level, suffix });
    }
    pub fn duration(self: State, buffer: []u8) ![]const u8 {
        const seconds = if (self.state == 1 or self.state == 5) self.time_to_full else if (self.state == 2 or self.state == 6) self.time_to_empty else 0;
        if (seconds <= 0) return "";
        const minutes: u64 = @intCast(@divTrunc(seconds +| 30, 60));
        return std.fmt.bufPrint(buffer, "{d}∶{d:0>2}", .{ @divTrunc(minutes, 60), @mod(minutes, 60) });
    }
    pub fn description(self: State) []const u8 {
        return switch (self.state) {
            1 => "charging",
            2 => "discharging",
            3 => "empty",
            4 => "fully-charged",
            5 => "pending-charge",
            6 => "pending-discharge",
            else => "unknown",
        };
    }
};
test "battery presentation preserves levels, charging states, and exact estimates" {
    var buffer: [100]u8 = undefined;
    const state = State{ .present = true, .percent = 80, .state = 2, .time_to_empty = 9000 };
    try std.testing.expectEqualStrings("battery-level-80-symbolic", try state.icon(&buffer));
    try std.testing.expectEqualStrings("2∶30", try state.duration(&buffer));
    for ([_]u32{ 1, 4, 5 }, [_][]const u8{ "battery-level-80-charging-symbolic", "battery-level-100-charged-symbolic", "battery-level-80-plugged-in-symbolic" }) |kind, icon| {
        try std.testing.expectEqualStrings(icon, try (State{ .present = true, .percent = 85, .state = kind, .charge_threshold = true }).icon(&buffer));
    }
    try std.testing.expectEqualStrings("battery-level-100-charged-symbolic", try (State{ .present = true, .percent = 99.88, .state = 4 }).icon(&buffer));
    try std.testing.expectEqualStrings("battery-level-100-charged-symbolic", try (State{ .present = true, .percent = 100, .state = 1 }).icon(&buffer));
    for ([_]f64{ -1, 101, std.math.nan(f64), std.math.inf(f64) }) |percent| try std.testing.expect(!(State{ .present = true, .percent = percent }).visible());
    try std.testing.expect(!(State{}).visible());
    try std.testing.expectEqualStrings("", try (State{ .state = 4, .time_to_full = 9000 }).duration(&buffer));
}

pub const Warning = enum(u32) { none = 1, discharging = 2, low = 3, critical = 4, action = 5 };
pub const Alerts = struct {
    last: Warning = .none,
    /// Notify once per severity per discharge, with hysteresis when recovering.
    pub fn update(self: *Alerts, value: State) ?Warning {
        if (!value.visible() or !value.on_battery or value.percent > 22) self.last = .none;
        const level = value.warning();
        if (@backingInt(level) < @backingInt(Warning.low) or @backingInt(level) <= @backingInt(self.last)) return null;
        self.last = level;
        return level;
    }
};

pub const Device = struct {
    percent: f64 = std.math.nan(f64),
    state: u32 = 0,
    energy: ?f64 = null,
    full: ?f64 = null,
    full_design: ?f64 = null,
    capacity: ?f64 = null,
    cycle_count: ?u32 = null,
    rate: ?f64 = null,
    time_empty: i64 = 0,
    time_full: i64 = 0,
    threshold: bool = false,
};
fn validName(name: []const u8) bool {
    return name.len > 0 and name.len < 256 and name[0] != '.' and std.mem.indexOfAny(u8, name, "/\x00") == null;
}
fn estimateSeconds(amount: f64, rate: f64) i64 {
    if (amount <= 0 or rate <= 0) return 0;
    const value = amount / rate * 3600;
    if (!std.math.isFinite(value) or value < 0 or value > 365 * 24 * 3600) return 0;
    return @intFromFloat(value);
}

pub const Backend = struct {
    root: []const u8 = "/sys/class/power_supply",

    fn attribute(self: Backend, io: std.Io, name: []const u8, key: []const u8, buffer: []u8) ?[]const u8 {
        if (!validName(name)) return null;
        var path: [4096]u8 = undefined;
        const file_path = std.fmt.bufPrint(&path, "{s}/{s}/{s}", .{ self.root, name, key }) catch return null;
        var file = std.Io.Dir.cwd().openFile(io, file_path, .{ .follow_symlinks = false }) catch return null;
        defer file.close(io);
        var bufs = [_][]u8{buffer};
        const count = file.readStreaming(io, &bufs) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => return null,
        };
        if (count == buffer.len) return null;
        return std.mem.trim(u8, buffer[0..count], " \t\r\n");
    }
    fn number(self: Backend, io: std.Io, name: []const u8, key: []const u8) ?f64 {
        var buffer: [128]u8 = undefined;
        const value = std.fmt.parseFloat(f64, self.attribute(io, name, key, &buffer) orelse return null) catch return null;
        if (!std.math.isFinite(value) or @abs(value) > 1e15) return null;
        return value;
    }
    fn nonnegative(self: Backend, io: std.Io, name: []const u8, key: []const u8) ?f64 {
        const value = self.number(io, name, key) orelse return null;
        return if (value >= 0) value else null;
    }
    fn positive(self: Backend, io: std.Io, name: []const u8, key: []const u8) ?f64 {
        const value = self.number(io, name, key) orelse return null;
        return if (value > 0) value else null;
    }
    fn time(self: Backend, io: std.Io, name: []const u8, key: []const u8) i64 {
        const value = self.nonnegative(io, name, key) orelse return 0;
        return if (value <= 365 * 24 * 3600) @intFromFloat(value) else 0;
    }
    pub fn readDevice(self: Backend, io: std.Io, name: []const u8) ?Device {
        var buffer: [128]u8 = undefined;
        if (!std.mem.eql(u8, self.attribute(io, name, "type", &buffer) orelse "", "Battery")) return null;
        if (std.mem.eql(u8, self.attribute(io, name, "scope", &buffer) orelse "", "Device")) return null;
        if (self.attribute(io, name, "present", &buffer)) |present| {
            if (std.mem.eql(u8, present, "0")) return null;
            if (!std.mem.eql(u8, present, "1")) return Device{};
        }
        var result = Device{};
        const status = self.attribute(io, name, "status", &buffer) orelse "";
        result.state = if (std.mem.eql(u8, status, "Charging")) 1 else if (std.mem.eql(u8, status, "Discharging")) 2 else if (std.mem.eql(u8, status, "Full")) 4 else if (std.mem.eql(u8, status, "Not charging")) 5 else 0;
        const voltage = self.positive(io, name, "voltage_min_design") orelse self.positive(io, name, "voltage_now");
        const voltage_now = self.positive(io, name, "voltage_now") orelse voltage;
        const current = self.number(io, name, "current_now") orelse self.number(io, name, "current_avg");
        const charge = self.nonnegative(io, name, "charge_now");
        const charge_full_actual = self.positive(io, name, "charge_full");
        const charge_full_design = self.positive(io, name, "charge_full_design");
        const charge_full = charge_full_actual orelse charge_full_design;
        const energy_full_actual = self.positive(io, name, "energy_full");
        const energy_full_design = self.positive(io, name, "energy_full_design");
        result.energy = self.nonnegative(io, name, "energy_now");
        result.full = energy_full_actual orelse energy_full_design;
        result.full_design = energy_full_design;
        if (result.full_design == null and charge_full_design != null and voltage != null) result.full_design = charge_full_design.? * voltage.? / 1e6;
        if (energy_full_actual != null and energy_full_design != null) {
            result.capacity = energy_full_actual.? / energy_full_design.? * 100;
        } else if (charge_full_actual != null and charge_full_design != null) {
            result.capacity = charge_full_actual.? / charge_full_design.? * 100;
        }
        if ((result.energy == null or result.full == null) and charge != null and charge_full != null and voltage != null) {
            result.energy = charge.? * voltage.? / 1e6;
            result.full = charge_full.? * voltage.? / 1e6;
        }
        if (result.energy != null and result.full != null) {
            result.percent = std.math.clamp(result.energy.? / result.full.? * 100, 0, 100);
        } else if (self.number(io, name, "capacity")) |capacity| {
            if (capacity >= 0 and capacity <= 100) result.percent = capacity;
        } else if (charge != null and charge_full != null) {
            result.percent = std.math.clamp(charge.? / charge_full.? * 100, 0, 100);
        }
        if (self.number(io, name, "power_now") orelse self.number(io, name, "power_avg")) |power| result.rate = @abs(power) else if (current) |amps| {
            if (voltage_now) |v| result.rate = @abs(amps) * v / 1e6;
        }
        result.time_empty = self.time(io, name, "time_to_empty_now");
        result.time_full = self.time(io, name, "time_to_full_now");
        if (result.energy != null and result.full != null and result.rate != null) {
            if (result.time_empty == 0) result.time_empty = estimateSeconds(result.energy.?, result.rate.?);
            if (result.time_full == 0) result.time_full = estimateSeconds(@max(0, result.full.? - result.energy.?), result.rate.?);
        } else if (charge != null and charge_full != null) {
            if (current) |amps| {
                if (result.time_empty == 0) result.time_empty = estimateSeconds(charge.?, @abs(amps));
                if (result.time_full == 0) result.time_full = estimateSeconds(@max(0, charge_full.? - charge.?), @abs(amps));
            }
        }
        if (self.nonnegative(io, name, "cycle_count")) |cycles| if (cycles <= std.math.maxInt(u32)) {
            result.cycle_count = @intFromFloat(cycles);
        };
        if (self.positive(io, name, "charge_control_end_threshold")) |threshold| result.threshold = threshold < 100;
        return result;
    }
    pub fn read(self: Backend, io: std.Io) State {
        var dir = std.Io.Dir.cwd().openDir(io, self.root, .{ .iterate = true }) catch return .{};
        defer dir.close(io);
        var iterator = dir.iterate();
        var total = Aggregate{};
        var online: ?bool = null;
        while (iterator.next(io) catch null) |entry| {
            const name = entry.name;
            if (!validName(name)) continue;
            var buffer: [128]u8 = undefined;
            const kind = self.attribute(io, name, "type", &buffer) orelse continue;
            if (std.mem.eql(u8, kind, "Battery")) {
                if (self.readDevice(io, name)) |device| total.add(device);
            } else {
                if (std.mem.eql(u8, self.attribute(io, name, "scope", &buffer) orelse "", "Device")) continue;
                if (self.number(io, name, "online")) |value| {
                    if (value == 1) online = true else if (value == 0 and online == null) online = false;
                }
            }
        }
        return total.finish(online);
    }
};

pub const Aggregate = struct {
    count: usize = 0,
    valid: bool = true,
    energy_known: bool = true,
    design_known: bool = true,
    capacity_known: bool = true,
    rate_known: bool = true,
    energy: f64 = 0,
    full: f64 = 0,
    full_design: f64 = 0,
    rate: f64 = 0,
    percent: f64 = 0,
    charging: bool = false,
    discharging: bool = false,
    all_full: bool = true,
    threshold: bool = false,
    single: Device = .{},
    pub fn add(self: *Aggregate, value: Device) void {
        self.count += 1;
        self.single = value;
        self.valid = self.valid and std.math.isFinite(value.percent) and value.percent >= 0 and value.percent <= 100;
        self.percent += value.percent;
        self.threshold = self.threshold or value.threshold;
        self.charging = self.charging or value.state == 1;
        self.discharging = self.discharging or value.state == 2;
        self.all_full = self.all_full and value.state == 4;
        if (value.full_design) |design| self.full_design += design else self.design_known = false;
        self.capacity_known = self.capacity_known and value.capacity != null;
        if (value.energy != null and value.full != null) {
            self.energy += value.energy.?;
            self.full += value.full.?;
        } else self.energy_known = false;
        if (value.state == 0) self.rate_known = false;
        if (value.state == 1 or value.state == 2) {
            if (value.rate) |rate| self.rate += if (value.state == 1) -rate else rate else self.rate_known = false;
        }
    }
    pub fn finish(self: Aggregate, online: ?bool) State {
        if (self.count == 0) return .{};
        const weighted = self.energy_known and self.full > 0;
        var result = State{
            .present = true,
            .percent = if (!self.valid) std.math.nan(f64) else if (weighted) std.math.clamp(self.energy / self.full * 100, 0, 100) else self.percent / @as(f64, @floatFromInt(self.count)),
            .charge_threshold = self.threshold,
            .energy = if (weighted) self.energy / 1e6 else 0,
            .energy_full = if (weighted) self.full / 1e6 else 0,
            .energy_full_design = if (self.design_known) self.full_design / 1e6 else 0,
            .capacity = if (self.count == 1) self.single.capacity orelse 0 else if (self.capacity_known and self.energy_known and self.design_known and self.full_design > 0) self.full / self.full_design * 100 else 0,
            .cycle_count = if (self.count == 1) self.single.cycle_count orelse 0 else 0,
            .energy_rate = if (self.rate_known) @abs(self.rate) / 1e6 else 0,
        };
        if (self.charging and self.discharging and self.rate_known and self.rate != 0) {
            result.state = if (self.rate > 0) 2 else 1;
        } else result.state = if (self.discharging) 2 else if (self.charging) 1 else if (self.all_full) 4 else if (online == true) 5 else if (online == false) 6 else 0;
        result.on_battery = online == false or (online == null and (result.state == 2 or result.state == 6));
        if (weighted and self.rate_known and self.rate != 0) {
            if (result.state == 2) result.time_to_empty = estimateSeconds(self.energy, self.rate);
            if (result.state == 1) result.time_to_full = estimateSeconds(@max(0, self.full - self.energy), -self.rate);
        }
        if (self.count == 1) {
            if (result.state == 2) result.time_to_empty = self.single.time_empty;
            if (result.state == 1) result.time_to_full = self.single.time_full;
        }
        return result;
    }
};

pub const Options = struct {
    backend: Backend = .{},
    poll_ms: u32 = 5000,
    events: bool = true,
};

pub fn powerSupplyEvent(payload: []const u8, sender_pid: u32) bool {
    if (sender_pid != 0 or payload.len == 0 or payload[payload.len - 1] != 0) return false;
    var fields = std.mem.splitScalar(u8, payload, 0);
    while (fields.next()) |field| if (std.mem.eql(u8, field, "SUBSYSTEM=power_supply")) return true;
    return false;
}

/// Reads the batteries in `std.Io` tasks and reports changes on the main loop.
///
/// One task polls every `poll_ms` and, with `events`, reads again 100 ms
/// after a power_supply uevent; `refresh` asks for a read now. Readings are
/// numbered as they start, so a slower, older read never replaces a newer one.
pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    callback: *const fn (?*anyopaque, State) void,
    data: ?*anyopaque,
    backend: Backend,
    root: []u8,
    poll_ms: u32,
    events: bool,
    watcher: ?std.Io.Future(void) = null,
    /// Reads asked for by `refresh`.
    reads: std.Io.Group = .init,
    started: std.atomic.Value(u64) = .init(0),
    /// The newest reading on its way to the main loop, guarded by `mailbox`.
    mailbox: std.Io.Mutex = .init,
    latest: ?State = null,
    latest_number: u64 = 0,
    delivery: u32 = 0,
    // Main loop state.
    value: State = .{},
    sent: bool = false,
    /// A reading was asked for and has not been reported yet.
    pending: bool = true,
    stopped: bool = false,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, loop: *mainloop.MainLoop, options: Options, callback: *const fn (?*anyopaque, State) void, data: ?*anyopaque) !*Service {
        if (options.poll_ms == 0) return error.InvalidPollInterval;
        const self = try allocator.create(Service);
        errdefer allocator.destroy(self);
        const root = try allocator.dupe(u8, options.backend.root);
        errdefer allocator.free(root);
        self.* = .{ .allocator = allocator, .io = io, .loop = loop, .callback = callback, .data = data, .backend = .{ .root = root }, .root = root, .poll_ms = options.poll_ms, .events = options.events };
        self.watcher = try io.concurrent(watch, .{self});
        return self;
    }
    pub fn destroy(self: *Service) void {
        self.stop();
        self.allocator.free(self.root);
        self.allocator.destroy(self);
    }
    /// Stops reading; nothing is reported afterwards.
    pub fn stop(self: *Service) void {
        if (self.stopped) return;
        self.stopped = true;
        self.pending = false;
        if (self.watcher) |*watcher| watcher.cancel(self.io);
        self.watcher = null;
        self.reads.cancel(self.io);
        self.mailbox.lockUncancelable(self.io);
        defer self.mailbox.unlock(self.io);
        if (self.delivery != 0) _ = self.loop.remove(self.delivery);
        self.delivery = 0;
    }
    /// Reads the batteries again now.
    pub fn refresh(self: *Service) void {
        if (self.stopped) return;
        self.pending = true;
        // Concurrently, so a busy pool never runs the sysfs read on the UI thread.
        self.reads.concurrent(self.io, read, .{self}) catch self.read();
    }

    fn read(self: *Service) void {
        const number = self.started.fetchAdd(1, .acq_rel) + 1;
        // Backend reads swallow errors, Canceled included, and a cancel request is
        // delivered only once: shield them so `watch` still sees it and `stop` returns.
        const protection = self.io.swapCancelProtection(.blocked);
        const state = self.backend.read(self.io);
        _ = self.io.swapCancelProtection(protection);
        self.mailbox.lockUncancelable(self.io);
        defer self.mailbox.unlock(self.io);
        if (number <= self.latest_number) return;
        self.latest = state;
        self.latest_number = number;
        if (self.delivery == 0) self.delivery = self.loop.timeout(0, self, deliver);
    }

    fn deliver(self: *Service) bool {
        self.mailbox.lockUncancelable(self.io);
        const latest = self.latest;
        self.latest = null;
        self.delivery = 0;
        self.mailbox.unlock(self.io);
        const state = latest orelse return false;
        self.pending = false;
        if (!self.sent or !std.meta.eql(self.value, state)) {
            self.value = state;
            self.sent = true;
            self.callback(self.data, state);
        }
        return false;
    }

    fn watch(self: *Service) void {
        const io = self.io;
        var socket: ?linux.fd_t = null;
        defer if (socket) |fd| {
            _ = linux.close(fd);
        };
        var connect = self.events;
        self.read();
        var next_poll: std.Io.Clock.Timestamp = .fromNow(io, .{ .raw = .fromMilliseconds(self.poll_ms), .clock = .awake });
        while (true) {
            if (connect and socket == null) socket = openEvents();
            connect = false;
            const ready = if (socket) |fd| fdio.waitReadable(io, fd, .{ .deadline = next_poll }) catch |err| switch (err) {
                error.Canceled => return,
                error.IoFailed => blk: {
                    _ = linux.close(fd);
                    socket = null;
                    break :blk false;
                },
            } else blk: {
                std.Io.Timeout.sleep(.{ .deadline = next_poll }, io) catch return;
                break :blk false;
            };
            if (ready) {
                switch (drain(socket.?)) {
                    .none => {},
                    .lost => self.read(),
                    .power => {
                        // Events arrive in bursts; read once they settle.
                        io.sleep(.fromMilliseconds(100), .awake) catch return;
                        if (drain(socket.?) == .closed) closeEvents(&socket);
                        self.read();
                    },
                    .closed => {
                        closeEvents(&socket);
                        self.read();
                    },
                }
                continue;
            }
            if (std.Io.Clock.awake.now(io).nanoseconds < next_poll.raw.nanoseconds) continue;
            // Lost or never opened events are tried again at each poll.
            connect = self.events;
            self.read();
            next_poll = .fromNow(io, .{ .raw = .fromMilliseconds(self.poll_ms), .clock = .awake });
        }
    }

    fn closeEvents(socket: *?linux.fd_t) void {
        if (socket.*) |fd| _ = linux.close(fd);
        socket.* = null;
    }

    fn openEvents() ?linux.fd_t {
        const fd_rc = linux.socket(linux.AF.NETLINK, linux.SOCK.DGRAM | linux.SOCK.CLOEXEC, linux.NETLINK.KOBJECT_UEVENT);
        if (linux.errno(fd_rc) != .SUCCESS) return null;
        const fd: linux.fd_t = @intCast(fd_rc);
        var address = linux.sockaddr.nl{ .pid = 0, .groups = 1 };
        if (linux.bind(fd, @ptrCast(&address), @sizeOf(@TypeOf(address))) != 0) {
            _ = linux.close(fd);
            return null;
        }
        return fd;
    }

    /// Reads every queued uevent without waiting.
    const Drained = enum { none, power, lost, closed };

    fn drain(fd: linux.fd_t) Drained {
        var result: Drained = .none;
        var buffer: [8192]u8 = undefined;
        while (true) {
            var sender = linux.sockaddr.nl{ .pid = 0, .groups = 0 };
            var size: linux.socklen_t = @sizeOf(@TypeOf(sender));
            const count = linux.recvfrom(fd, &buffer, buffer.len, linux.MSG.DONTWAIT, @ptrCast(&sender), &size);
            switch (linux.errno(count)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => return result,
                // A lost event is recovered by reading sysfs.
                .NOBUFS => return if (result == .power) .power else .lost,
                else => return .closed,
            }
            if (size >= @sizeOf(@TypeOf(sender)) and count < buffer.len and powerSupplyEvent(buffer[0..@intCast(count)], sender.pid)) result = .power;
        }
    }
};

test "cycle counts are reported only for a single battery" {
    var aggregate = Aggregate{};
    aggregate.add(.{ .percent = 50, .state = 2, .cycle_count = 27 });
    try std.testing.expectEqual(@as(u32, 27), aggregate.finish(false).cycle_count);
    aggregate.add(.{ .percent = 50, .state = 2, .cycle_count = 30 });
    try std.testing.expectEqual(@as(u32, 0), aggregate.finish(false).cycle_count);
}

test "aggregation weights energy, nets charging rates and never mixes charge with energy" {
    var aggregate = Aggregate{};
    aggregate.add(.{ .percent = 50, .state = 2, .energy = 10e6, .full = 20e6, .rate = 5e6 });
    aggregate.add(.{ .percent = 90, .state = 2, .energy = 72e6, .full = 80e6, .rate = 3e6 });
    const state = aggregate.finish(false);
    try std.testing.expectApproxEqAbs(@as(f64, 82), state.percent, 0.00001);
    try std.testing.expectEqual(@as(i64, 36900), state.time_to_empty);
    try std.testing.expect(state.on_battery);
    try std.testing.expect(!aggregate.finish(true).on_battery);
    aggregate = .{};
    aggregate.add(.{ .percent = 50, .state = 1, .energy = 10e6, .full = 20e6, .rate = 3e6 });
    aggregate.add(.{ .percent = 90, .state = 2, .energy = 72e6, .full = 80e6, .rate = 5e6 });
    try std.testing.expectEqual(@as(u32, 2), aggregate.finish(false).state);
    try std.testing.expectEqual(@as(i64, 147600), aggregate.finish(false).time_to_empty);
    aggregate.add(.{ .percent = 20, .state = 2 });
    try std.testing.expectApproxEqAbs(@as(f64, 160.0 / 3.0), aggregate.finish(false).percent, 0.00001);
    try std.testing.expectEqual(@as(i64, 0), aggregate.finish(false).time_to_empty);
    aggregate.add(.{ .state = 2 });
    try std.testing.expect(!aggregate.finish(false).visible());
}
test "warnings honor AC, reject invalid readings and suppress repeated alerts" {
    var alerts = Alerts{};
    var state = State{ .present = true, .percent = 20, .state = 2, .on_battery = true };
    try std.testing.expectEqual(Warning.low, alerts.update(state).?);
    try std.testing.expectEqual(@as(?Warning, null), alerts.update(state));
    state.percent = 5;
    try std.testing.expectEqual(Warning.critical, alerts.update(state).?);
    state.percent = 6;
    try std.testing.expectEqual(@as(?Warning, null), alerts.update(state));
    state.percent = 2;
    try std.testing.expectEqual(Warning.action, alerts.update(state).?);
    state.on_battery = false;
    try std.testing.expectEqual(Warning.none, state.warning());
    try std.testing.expectEqual(@as(?Warning, null), alerts.update(state));
    state.on_battery = true;
    try std.testing.expectEqual(Warning.action, alerts.update(state).?);
    state.state = 1;
    try std.testing.expectEqual(Warning.none, state.warning());
    state.state = 4;
    try std.testing.expectEqual(Warning.none, state.warning());
    state.state = 2;
    state.percent = std.math.nan(f64);
    try std.testing.expectEqual(Warning.none, state.warning());
}
test "only complete kernel power-supply events trigger a scan" {
    try std.testing.expect(powerSupplyEvent("change@/devices/BAT0\x00SUBSYSTEM=power_supply\x00", 0));
    try std.testing.expect(!powerSupplyEvent("SUBSYSTEM=power_supply\x00", 100));
    try std.testing.expect(!powerSupplyEvent("SUBSYSTEM=power_supply", 0));
    try std.testing.expect(!powerSupplyEvent("SUBSYSTEM=backlight\x00", 0));
    try std.testing.expect(!powerSupplyEvent("NOT_SUBSYSTEM=power_supply\x00", 0));
}

/// Session-only warnings, shown by the shell; the system monitor never raises them.
pub fn notifyWarning(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, level: Warning) void {
    const title: []const u8 = switch (level) {
        .low => "Battery Low",
        .critical => "Battery Critically Low",
        .action => "Battery Almost Empty",
        else => return,
    };
    @import("desktop-notifications.zig").send(allocator, io, environ, loop, .{ .app = "desktop-zig", .icon = "battery-caution-symbolic", .summary = title, .body = "Connect a power source.", .urgency = if (level == .low) 1 else 2 });
}

test "destroying a service with reads in flight reports nothing afterwards" {
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const Callback = struct {
        fn changed(data: ?*anyopaque, _: State) void {
            @as(*bool, @ptrCast(@alignCast(data))).* = true;
        }
    };
    var delivered = false;
    // Repeated, so stopping lands in the middle of a read some of the time.
    for (0..50) |_| {
        const service = try Service.create(std.testing.allocator, std.testing.io, loop, .{ .backend = .{ .root = "/nonexistent/desktop-battery-test" }, .events = false }, &Callback.changed, &delivered);
        service.refresh();
        service.refresh();
        // Stopping waits for the reads, and drops a delivery they queued.
        service.destroy();
    }
    const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 200000;
    while (std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) {
        while (loop.iteration(false)) {}
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(!delivered);
}

test "a service reports its first reading, then only changes" {
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const Count = struct {
        reports: u32 = 0,
        fn changed(data: ?*anyopaque, _: State) void {
            @as(*@This(), @ptrCast(@alignCast(data))).reports += 1;
        }
    };
    var count: Count = .{};
    const service = try Service.create(std.testing.allocator, std.testing.io, loop, .{ .backend = .{ .root = "/nonexistent/desktop-battery-test" }, .events = false, .poll_ms = 10 }, &Count.changed, &count);
    defer service.destroy();
    const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 200000;
    while (std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) {
        while (loop.iteration(false)) {}
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(!service.pending);
    // Polls every 10 ms read the same empty tree: one report.
    try std.testing.expectEqual(@as(u32, 1), count.reports);
}

// Critical-battery protection for the session: after a grace period on battery
// at the action level, ask logind for hybrid sleep, hibernation or power-off.
pub const critical = struct {
    const dbus = @import("dbus");
    const dbus_loop = @import("desktop-dbus-loop.zig");
    const login = "org.freedesktop.login1";
    const login_path = "/org/freedesktop/login1";
    const login_iface = login ++ ".Manager";
    pub const Policy = struct {
        since: ?i64 = null,
        done: bool = false,
        retry_at: i64 = 0,
        generation: u64 = 0,
        pub fn update(self: *Policy, value: State, now: i64, delay: i64) bool {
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
    pub const GuardOptions = struct {
        /// Re-read just before acting; tests supply their own tree.
        backend: Backend = .{},
        action_delay_us: i64 = 20 * 1000000,
    };
    /// Fed battery readings by its owner; acts through logind on the system bus.
    pub const Guard = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        loop: *mainloop.MainLoop,
        backend: Backend,
        action_delay_us: i64,
        bus: *dbus_loop.Source,
        state: State = .{},
        policy: Policy = .{},
        jobs: std.ArrayList(*Job) = .empty,
        timer: u32 = 0,
        stopping: bool = false,

        pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, options: GuardOptions) !*Guard {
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
        pub fn update(self: *Guard, value: State) void {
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
        fresh: State = .{},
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
        var state = State{ .present = true, .percent = 2, .state = 2, .on_battery = true };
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
};
