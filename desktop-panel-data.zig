//! Typed panel updates. Each worker result owns a bounded arena.
const std = @import("std");
const linux = std.os.linux;
const darwin = @import("builtin").os.tag.isDarwin();
const macos = @import("desktop-darwin.zig");
const network = @import("desktop-network.zig");
const audio = @import("desktop-audio.zig");
const battery = @import("desktop-battery.zig");
const codex = @import("desktop-codex.zig");
const claude = @import("desktop-claude.zig");
const antigravity = @import("desktop-antigravity.zig");
const usage = @import("desktop-usage.zig");
const Action = @import("desktop-command.zig").Action;
pub const Item = struct {
    icon: []const u8 = "",
    text: []const u8 = "",
    tooltip: []const u8 = "",
    action: ?Action = null,
};
pub const Graph = struct {
    values: []const f64,
    colors: []const u32 = &.{},
    sequence: i64,
    markup: []const u8 = "",
    tooltip: []const u8 = "",
    maximum: f64 = 0,
};
/// `pace` is the remaining share expected if usage were spread evenly over the period.
pub const Window = struct { percent: ?f64 = null, reset: []const u8 = "Resets: —", pace: ?f64 = null };
pub const Update = struct {
    items: ?[]const Item = null,
    monitors: ?[]const Graph = null,
    windows: []const Window = &.{},
    tooltip: []const u8 = "",
    checked: []const u8 = "Checked: —",
    @"error": []const u8 = "",
};
const cpu_colors = [_]u32{ 0x0072b3, 0x0092e6, 0x00a3ff, 0x002f3d, 0x001d26 };
const memory_colors = [_]u32{ 0x00b35b, 0x00ff82, 0xaaf5d0 };
const network_colors = [_]u32{ 0xfce94f, 0xff6e00, 0xfb74fb, 0xe0006e, 0xff0000 };

pub fn cpuCounters(contents: []const u8) [8]u64 {
    var words = std.mem.tokenizeAny(u8, contents[0 .. std.mem.indexOfScalar(u8, contents, '\n') orelse contents.len], " \t");
    _ = words.next();
    var result = @as([8]u64, @splat(0));
    for (&result) |*value| value.* = std.fmt.parseInt(u64, words.next() orelse "0", 10) catch 0;
    return result;
}
pub fn cpuUsage(previous: [8]u64, current: [8]u64) [5]f64 {
    var delta: [8]u64 = undefined;
    var total: f64 = 0;
    for (previous, current, &delta) |old, new, *d| {
        d.* = new -| old;
        total += @floatFromInt(d.*);
    }
    if (total == 0) return @as([5]f64, @splat(0));
    const values = [_]u64{ delta[0], delta[2], delta[1], delta[4], delta[5] + delta[6] + delta[7] };
    var result: [5]f64 = undefined;
    for (values, &result) |value, *out| out.* = @as(f64, @floatFromInt(value)) * 100 / total;
    return result;
}
pub const Memory = struct { values: [3]f64, used: f64, total: f64 };

fn field(contents: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, line[0..colon], " \n\r\t"), key)) return std.mem.trim(u8, line[colon + 1 ..], " \n\r\t");
    }
    return "";
}
fn integerField(contents: []const u8, key: []const u8) u64 {
    var words = std.mem.tokenizeAny(u8, field(contents, key), " \t");
    return std.fmt.parseInt(u64, words.next() orelse "0", 10) catch 0;
}
pub fn memoryUsage(contents: []const u8) Memory {
    const total = @max(1, integerField(contents, "MemTotal"));
    const cache = (integerField(contents, "Cached") + integerField(contents, "SReclaimable")) -| integerField(contents, "Shmem");
    const buffers = integerField(contents, "Buffers");
    const used = total -| (integerField(contents, "MemFree") + buffers + cache);
    return memoryShares(total, .{ used, buffers, cache }, 1024 * 1024);
}
/// Shares of `total` used by programs, buffers and cache; `per_gib` units make a GiB.
fn memoryShares(total: u64, parts: [3]u64, per_gib: f64) Memory {
    const whole: f64 = @floatFromInt(@max(1, total));
    var values: [3]f64 = undefined;
    for (parts, &values) |value, *out| out.* = @as(f64, @floatFromInt(value)) * 100 / whole;
    return .{ .values = values, .used = @as(f64, @floatFromInt(parts[0])) / per_gib, .total = whole / per_gib };
}
test "macOS memory counts cache apart from programs" {
    const gib = 1024 * 1024 * 1024;
    const result = memoryShares(16 * gib, .{ 4 * gib, 0, 8 * gib }, gib);
    try std.testing.expectEqual([3]f64{ 25, 0, 50 }, result.values);
    try std.testing.expectEqual(@as(f64, 4), result.used);
    try std.testing.expectEqual(@as(f64, 16), result.total);
}
fn readCpu(allocator: std.mem.Allocator, io: std.Io) ![8]u64 {
    if (darwin) {
        const ticks = macos.cpuTicks() orelse return error.CpuUnavailable;
        // /proc/stat order: user, nice, system, idle, then states macOS does not report.
        return .{ ticks.user, ticks.nice, ticks.system, ticks.idle, 0, 0, 0, 0 };
    }
    return cpuCounters(try read(allocator, io, "/proc/stat"));
}
fn readMemory(allocator: std.mem.Allocator, io: std.Io) !Memory {
    if (darwin) {
        const bytes = macos.memory() orelse return error.MemoryUnavailable;
        return memoryShares(bytes.total, .{ bytes.used, 0, bytes.cache }, 1024 * 1024 * 1024);
    }
    return memoryUsage(try read(allocator, io, "/proc/meminfo"));
}
pub fn read(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    // procfs/sysfs files can report size zero while still returning data.
    var reader = file.readerStreaming(io, &.{});
    return reader.interface.allocRemaining(allocator, .limited(4 * 1024 * 1024)) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        else => |e| return e,
    };
}
fn networkCounters(allocator: std.mem.Allocator, io: std.Io) ![2]u64 {
    if (darwin) return macos.networkBytes(allocator) orelse error.NetworkUnavailable;
    var result = @as([2]u64, @splat(0));
    var lines = std.mem.splitScalar(u8, try read(allocator, io, "/proc/net/dev"), '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        std.Io.Dir.cwd().access(io, try std.fmt.allocPrint(allocator, "/sys/class/net/{s}/device", .{std.mem.trim(u8, line[0..colon], " \n\r\t")}), .{}) catch continue;
        var words = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
        var i: usize = 0;
        while (words.next()) |word| : (i += 1) {
            if (i == 0 or i == 8) result[if (i == 0) @as(usize, 0) else 1] += std.fmt.parseInt(u64, word, 10) catch 0;
        }
    }
    return result;
}
// Three significant digits without trailing zeros, matching the compact GNOME
// graph labels. Unlike C's %.3g, values of 1000 and more keep their integer
// digits instead of switching to exponent notation.
pub fn shortNumber(allocator: std.mem.Allocator, value: f64) ![]const u8 {
    if (!std.math.isFinite(value)) return error.InvalidNumber;
    if (value == 0) return allocator.dupe(u8, "0");
    const digits = 3;
    var exponent: i32 = @intFromFloat(@floor(@log10(@abs(value))));
    // Rounding can carry into the next power of ten, as 9.996 becomes 10.0.
    if (@round(@abs(value) * std.math.pow(f64, 10, @floatFromInt(digits - 1 - exponent))) >= std.math.pow(f64, 10, digits)) exponent += 1;
    const decimals: usize = @intCast(@max(0, digits - 1 - exponent));
    const text = try std.fmt.allocPrint(allocator, "{d:.[1]}", .{ value, decimals });
    if (std.mem.indexOfScalar(u8, text, '.') == null) return text;
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, text, "0"), ".");
}
pub fn rateText(allocator: std.mem.Allocator, rate: f64) ![]const u8 {
    var value = @max(0, rate) / 1024;
    var unit: []const u8 = "KiB/s";
    if (value >= 1024) {
        value /= 1024;
        unit = "MiB/s";
    }
    if (value >= 1024) {
        value /= 1024;
        unit = "GiB/s";
    }
    return std.fmt.allocPrint(allocator, "{s}<span size=\"62.5%\" alpha=\"65%\"> {s}</span>", .{ try shortNumber(allocator, value), unit });
}
pub const Monitor = struct {
    previous_cpu: [8]u64,
    previous_net: [2]u64,
    started: std.Io.Timestamp,
    last: [3]f64 = @splat(-10),
    sequences: [3]u64 = @splat(0),
    cpu: [5]f64 = @splat(0),
    memory: Memory = .{ .values = .{ 0, 0, 0 }, .used = 0, .total = 0 },
    down: f64 = 0,
    up: f64 = 0,
    tick: f64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !Monitor {
        return .{ .previous_cpu = try readCpu(allocator, io), .previous_net = try networkCounters(allocator, io), .started = std.Io.Clock.awake.now(io) };
    }

    pub fn sample(self: *Monitor, allocator: std.mem.Allocator, io: std.Io, demo: bool) !Update {
        const now = @as(f64, @floatFromInt(self.started.untilNow(io, .awake).toNanoseconds())) / std.time.ns_per_s;
        if (demo or now - self.last[0] >= 1.5) {
            const current = try readCpu(allocator, io);
            self.cpu = if (demo) .{ 12 + 8 * @sin(self.tick / 9), 5, 0, 1, 0 } else cpuUsage(self.previous_cpu, current);
            self.previous_cpu = current;
            self.last[0] = now;
            self.sequences[0] += 1;
        }
        if (demo or now - self.last[1] >= 5) {
            self.memory = if (demo) .{ .values = .{ 24 + 2 * @sin(self.tick / 18), 1, 32 }, .used = 7.65, .total = 31 } else try readMemory(allocator, io);
            self.last[1] = now;
            self.sequences[1] += 1;
        }
        if (demo or now - self.last[2] >= 1) {
            const current = try networkCounters(allocator, io);
            const elapsed = @max(0.001, now - @max(0, self.last[2]));
            self.down = if (demo) 12000 + 8000 * @sin(self.tick / 8) else @as(f64, @floatFromInt(current[0] -| self.previous_net[0])) / elapsed;
            self.up = if (demo) 3000 + 1500 * @sin(self.tick / 5) else @as(f64, @floatFromInt(current[1] -| self.previous_net[1])) / elapsed;
            self.previous_net = current;
            self.last[2] = now;
            self.sequences[2] += 1;
        }
        const percent = @round(self.cpu[0] + self.cpu[1] + self.cpu[2] + self.cpu[3] + self.cpu[4]);
        const graphs = try allocator.alloc(Graph, 3);
        graphs[0] = .{ .values = try allocator.dupe(f64, &self.cpu), .colors = &cpu_colors, .sequence = @intCast(self.sequences[0]), .markup = try std.fmt.allocPrint(allocator, "{d:.0}<span size=\"62.5%\" alpha=\"65%\">%</span>", .{percent}), .tooltip = try std.fmt.allocPrint(allocator, "CPU: {d:.0}%", .{percent}), .maximum = 100 };
        graphs[1] = .{ .values = try allocator.dupe(f64, &self.memory.values), .colors = &memory_colors, .sequence = @intCast(self.sequences[1]), .markup = try std.fmt.allocPrint(allocator, "{s} / {s}<span size=\"62.5%\" alpha=\"65%\"> GiB</span>", .{ try shortNumber(allocator, self.memory.used), try shortNumber(allocator, self.memory.total) }), .tooltip = try std.fmt.allocPrint(allocator, "Memory: {d:.0}% programs, {d:.0}% buffers, {d:.0}% cache", .{ self.memory.values[0], self.memory.values[1], self.memory.values[2] }), .maximum = 100 };
        graphs[2] = .{ .values = try allocator.dupe(f64, &.{ self.down, 0, self.up, 0, 0 }), .colors = &network_colors, .sequence = @intCast(self.sequences[2]), .markup = try std.fmt.allocPrint(allocator, "{s}\n{s}", .{ try rateText(allocator, self.down), try rateText(allocator, self.up) }), .tooltip = try std.fmt.allocPrint(allocator, "Download: {d:.1} KiB/s\nUpload: {d:.1} KiB/s", .{ self.down / 1024, self.up / 1024 }) };
        self.tick += 1;
        return .{ .monitors = graphs };
    }
};
pub const Status = struct { icon: []const u8, label: []const u8 = "", tooltip: []const u8 };
fn append(allocator: std.mem.Allocator, out: *Update, value: Item) !void {
    const old = out.items orelse return;
    const items = try allocator.alloc(Item, old.len + 1);
    @memcpy(items[0..old.len], old);
    items[old.len] = value;
    out.items = items;
}
pub fn addNetwork(allocator: std.mem.Allocator, out: *Update, state: *const network.State) !void {
    const info = state.indicator();
    try append(allocator, out, .{ .icon = info.icon, .tooltip = info.title, .action = .{ .settings = .network } });
}
pub fn batteryInfo(allocator: std.mem.Allocator, state: battery.State) !Status {
    var icon_buffer: [100]u8 = undefined;
    var time_buffer: [80]u8 = undefined;
    return .{ .icon = try allocator.dupe(u8, try state.icon(&icon_buffer)), .label = try allocator.dupe(u8, try state.duration(&time_buffer)), .tooltip = try std.fmt.allocPrint(allocator, "Battery: {d:.0}% · {s}", .{ state.percent, state.description() }) };
}
pub fn addBattery(allocator: std.mem.Allocator, out: *Update, state: battery.State) !void {
    if (!state.visible()) return;
    const info = try batteryInfo(allocator, state);
    try append(allocator, out, .{ .icon = info.icon, .text = info.label, .tooltip = try std.fmt.allocPrint(allocator, "{s} · Quick Settings", .{info.tooltip}) });
}
pub fn addAudio(allocator: std.mem.Allocator, out: *Update, output: ?audio.State, input: ?audio.State) !void {
    if (output) |state| {
        const level = if (state.muted or state.percent == 0) "muted" else if (state.percent >= 66) "high" else if (state.percent >= 33) "medium" else "low";
        try append(allocator, out, .{ .icon = try std.fmt.allocPrint(allocator, "audio-volume-{s}-symbolic", .{level}), .tooltip = try std.fmt.allocPrint(allocator, "Volume: {d:.0}%", .{state.percent}), .action = .{ .settings = .sound } });
    }
    if (input) |state| if (state.muted) {
        try append(allocator, out, .{ .icon = "microphone-sensitivity-muted-symbolic", .tooltip = "Microphone muted" });
    };
}
fn diskSize(allocator: std.mem.Allocator, bytes: u128) ![]const u8 {
    var size: f64 = @floatFromInt(bytes);
    const units = "BKMGTPEZY";
    var unit: usize = 0;
    while (size >= 1024 and unit + 1 < units.len) : (unit += 1) size /= 1024;
    if (unit > 0 and size < 10) return std.fmt.allocPrint(allocator, "{d:.1}{c}", .{ @ceil(size * 10) / 10, units[unit] });
    return std.fmt.allocPrint(allocator, "{d:.0}{c}", .{ @ceil(size), units[unit] });
}

/// The kernel's statfs(2) result on the desktop's 64-bit targets.
pub const Statfs = extern struct {
    f_type: c_long = 0,
    f_bsize: c_long = 0,
    f_blocks: c_ulong = 0,
    f_bfree: c_ulong = 0,
    f_bavail: c_ulong = 0,
    f_files: c_ulong = 0,
    f_ffree: c_ulong = 0,
    f_fsid: [8]u8 = @splat(0),
    f_namelen: c_long = 0,
    f_frsize: c_long = 0,
    f_flags: c_long = 0,
    f_spare: [4]c_long = @splat(0),
};

pub fn diskUsageText(allocator: std.mem.Allocator, stats: Statfs) ![]const u8 {
    // f_bfree includes reserved blocks; f_bavail would count them as used.
    const block_size: u128 = @intCast(stats.f_frsize);
    const total = @as(u128, stats.f_blocks) * block_size;
    const used = @as(u128, stats.f_blocks -| stats.f_bfree) * block_size;
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ try diskSize(allocator, used), try diskSize(allocator, total) });
}

/// Sources shown as allowance usage indicators.
pub fn isUsage(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "codex") or std.mem.eql(u8, kind, "claude") or std.mem.eql(u8, kind, "antigravity");
}
/// The usage indicator's display name, as used in its loading tooltip.
pub fn usageName(kind: []const u8) []const u8 {
    return if (std.mem.eql(u8, kind, "claude")) "Claude" else if (std.mem.eql(u8, kind, "antigravity")) "Antigravity" else "Codex";
}

pub fn usageIcon(kind: []const u8) []const u8 {
    if (std.mem.eql(u8, kind, "claude")) return "claude-usage-symbolic";
    if (std.mem.eql(u8, kind, "antigravity")) return "antigravity-usage-symbolic";
    return @import("options").CODEX_ICON orelse "";
}

/// One bounded update, suitable for a shared session worker.
/// Usage times are shown in `zone`.
pub fn sample(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, zone: *const @import("desktop-datetime.zig").Zone, kind: []const u8, demo: bool) !Update {
    if (std.mem.eql(u8, kind, "status")) return .{ .items = if (demo) &.{
        .{ .icon = "network-wireless-signal-excellent-symbolic", .tooltip = "Wi-Fi" },
        .{ .icon = "audio-volume-high-symbolic", .tooltip = "Volume" },
        .{ .icon = "battery-level-80-symbolic", .text = "5∶42", .tooltip = "Battery" },
    } else &.{} };
    if (std.mem.eql(u8, kind, "disk")) {
        const items = try allocator.alloc(Item, 1);
        var stats: Statfs = undefined;
        const queried = if (darwin) blk: {
            const volume = macos.disk("/System/Volumes/Data") orelse macos.disk("/") orelse break :blk false;
            stats = .{ .f_blocks = volume.blocks, .f_bfree = volume.free, .f_frsize = @intCast(volume.block_size) };
            break :blk true;
        } else linux.errno(linux.syscall2(.statfs, @intFromPtr("/"), @intFromPtr(&stats))) == .SUCCESS;
        items[0] = .{ .text = if (queried) try diskUsageText(allocator, stats) else "—/—", .tooltip = if (darwin) "Data volume usage" else "Root filesystem usage" };
        return .{ .items = items };
    }
    const now = std.Io.Clock.real.now(io).toSeconds();
    const report = if (demo) usage.demo(now) else if (std.mem.eql(u8, kind, "claude")) claude.read(allocator, io, environ) else if (std.mem.eql(u8, kind, "antigravity")) antigravity.read(allocator, io, environ) else codex.read(allocator, io, environ);
    return usage.update(allocator, zone, report, usageIcon(kind), now);
}
