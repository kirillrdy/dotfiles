//! Typed panel updates. An `Update` owns every string and slice it holds,
//! except `Graph.colors`, which point at static palettes; `deinit` frees them.
const std = @import("std");
const linux = std.os.linux;
const darwin = @import("builtin").os.tag.isDarwin();
const macos = @import("desktop-darwin.zig");
const network = @import("desktop-network.zig");
const audio = @import("desktop-audio.zig");
const battery = @import("desktop-battery.zig");
const usage = @import("desktop-usage.zig");
pub const Item = struct {
    icon: []const u8 = "",
    text: []const u8 = "",
    tooltip: []const u8 = "",
};
pub const Graph = struct {
    values: []const f64,
    colors: []const u32 = &.{},
    sequence: i64,
    tooltip: []const u8 = "",
    maximum: f64 = 0,
};
pub const Window = struct { percent: ?f64 = null, reset: []const u8 = "", pace: ?f64 = null };
pub const Update = struct {
    items: ?[]const Item = null,
    monitors: ?[]const Graph = null,
    windows: []const Window = &.{},
    tooltip: []const u8 = "",
    checked: []const u8 = "",
    @"error": []const u8 = "",

    pub fn deinit(self: Update, allocator: std.mem.Allocator) void {
        if (self.items) |items| {
            for (items) |item| {
                allocator.free(item.icon);
                allocator.free(item.text);
                allocator.free(item.tooltip);
            }
            allocator.free(items);
        }
        if (self.monitors) |graphs| {
            for (graphs) |graph| {
                allocator.free(graph.values);
                allocator.free(graph.tooltip);
            }
            allocator.free(graphs);
        }
        for (self.windows) |window| allocator.free(window.reset);
        allocator.free(self.windows);
        allocator.free(self.tooltip);
        allocator.free(self.checked);
        allocator.free(self.@"error");
    }
};
const cpu_colors = [_]u32{ 0x0072b3, 0x0092e6, 0x00a3ff, 0x002f3d, 0x001d26 };
const memory_colors = [_]u32{ 0x00b35b, 0x00ff82, 0xaaf5d0 };
const network_colors = [_]u32{ 0xfce94f, 0xff6e00, 0xfb74fb, 0xe0006e, 0xff0000 };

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
fn memoryShares(total: u64, parts: [3]u64) [3]f64 {
    const whole: f64 = @floatFromInt(@max(1, total));
    var values: [3]f64 = undefined;
    for (parts, &values) |value, *out| out.* = @as(f64, @floatFromInt(value)) * 100 / whole;
    return values;
}
test "macOS memory counts cache apart from programs" {
    try std.testing.expectEqual([3]f64{ 25, 0, 50 }, memoryShares(16, .{ 4, 0, 8 }));
}
fn readCpu(allocator: std.mem.Allocator, io: std.Io) ![8]u64 {
    if (darwin) {
        const ticks = macos.cpuTicks() orelse return error.CpuUnavailable;
        return .{ ticks.user, ticks.nice, ticks.system, ticks.idle, 0, 0, 0, 0 };
    }
    const contents = try read(allocator, io, "/proc/stat");
    defer allocator.free(contents);
    var words = std.mem.tokenizeAny(u8, contents[0 .. std.mem.indexOfScalar(u8, contents, '\n') orelse contents.len], " \t");
    _ = words.next();
    var result = @as([8]u64, @splat(0));
    for (&result) |*value| value.* = std.fmt.parseInt(u64, words.next() orelse "0", 10) catch 0;
    return result;
}
pub fn read(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]const u8 {
    return @import("desktop-paths.zig").readFile(allocator, io, path, 4 * 1024 * 1024);
}
fn networkCounters(allocator: std.mem.Allocator, io: std.Io) ![2]u64 {
    if (darwin) return macos.networkBytes(allocator) orelse error.NetworkUnavailable;
    var result = @as([2]u64, @splat(0));
    const contents = try read(allocator, io, "/proc/net/dev");
    defer allocator.free(contents);
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const device = try std.fmt.allocPrint(allocator, "/sys/class/net/{s}/device", .{std.mem.trim(u8, line[0..colon], " \n\r\t")});
        defer allocator.free(device);
        std.Io.Dir.cwd().access(io, device, .{}) catch continue;
        var words = std.mem.tokenizeAny(u8, line[colon + 1 ..], " \t");
        var i: usize = 0;
        while (words.next()) |word| : (i += 1) {
            if (i == 0 or i == 8) result[if (i == 0) @as(usize, 0) else 1] += std.fmt.parseInt(u64, word, 10) catch 0;
        }
    }
    return result;
}
pub const Monitor = struct {
    previous_cpu: [8]u64,
    previous_net: [2]u64,
    started: std.Io.Timestamp,
    last: [3]f64 = @splat(-10),
    sequences: [3]u64 = @splat(0),
    cpu: [5]f64 = @splat(0),
    memory: [3]f64 = @splat(0),
    down: f64 = 0,
    up: f64 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) !Monitor {
        return .{ .previous_cpu = try readCpu(allocator, io), .previous_net = try networkCounters(allocator, io), .started = std.Io.Clock.awake.now(io) };
    }

    pub fn sample(self: *Monitor, allocator: std.mem.Allocator, io: std.Io) !Update {
        const now = @as(f64, @floatFromInt(self.started.untilNow(io, .awake).toNanoseconds())) / std.time.ns_per_s;
        if (now - self.last[0] >= 1.5) {
            const current = try readCpu(allocator, io);
            var delta: [8]u64 = undefined;
            var total: f64 = 0;
            for (self.previous_cpu, current, &delta) |old, new, *d| {
                d.* = new -| old;
                total += @floatFromInt(d.*);
            }
            if (total == 0) {
                self.cpu = @splat(0);
            } else {
                const values = [_]u64{ delta[0], delta[2], delta[1], delta[4], delta[5] + delta[6] + delta[7] };
                for (values, &self.cpu) |value, *out| out.* = @as(f64, @floatFromInt(value)) * 100 / total;
            }
            self.previous_cpu = current;
            self.last[0] = now;
            self.sequences[0] += 1;
        }
        if (now - self.last[1] >= 5) {
            if (darwin) {
                const bytes = macos.memory() orelse return error.MemoryUnavailable;
                self.memory = memoryShares(bytes.total, .{ bytes.used, 0, bytes.cache });
            } else {
                const contents = try read(allocator, io, "/proc/meminfo");
                defer allocator.free(contents);
                const total = @max(1, integerField(contents, "MemTotal"));
                const cache = (integerField(contents, "Cached") + integerField(contents, "SReclaimable")) -| integerField(contents, "Shmem");
                const buffers = integerField(contents, "Buffers");
                const used = total -| (integerField(contents, "MemFree") + buffers + cache);
                self.memory = memoryShares(total, .{ used, buffers, cache });
            }
            self.last[1] = now;
            self.sequences[1] += 1;
        }
        if (now - self.last[2] >= 1) {
            const current = try networkCounters(allocator, io);
            const elapsed = @max(0.001, now - @max(0, self.last[2]));
            self.down = @as(f64, @floatFromInt(current[0] -| self.previous_net[0])) / elapsed;
            self.up = @as(f64, @floatFromInt(current[1] -| self.previous_net[1])) / elapsed;
            self.previous_net = current;
            self.last[2] = now;
            self.sequences[2] += 1;
        }
        const percent = @round(self.cpu[0] + self.cpu[1] + self.cpu[2] + self.cpu[3] + self.cpu[4]);
        const graphs = try allocator.alloc(Graph, 3);
        graphs[0] = .{ .values = &.{}, .colors = &cpu_colors, .sequence = @intCast(self.sequences[0]), .maximum = 100 };
        graphs[1] = .{ .values = &.{}, .colors = &memory_colors, .sequence = @intCast(self.sequences[1]), .maximum = 100 };
        graphs[2] = .{ .values = &.{}, .colors = &network_colors, .sequence = @intCast(self.sequences[2]) };
        const result: Update = .{ .monitors = graphs };
        errdefer result.deinit(allocator);
        graphs[0].values = try allocator.dupe(f64, &self.cpu);
        graphs[0].tooltip = try std.fmt.allocPrint(allocator, "CPU: {d:.0}%", .{percent});
        graphs[1].values = try allocator.dupe(f64, &self.memory);
        graphs[1].tooltip = try std.fmt.allocPrint(allocator, "Memory: {d:.0}% programs, {d:.0}% buffers, {d:.0}% cache", .{ self.memory[0], self.memory[1], self.memory[2] });
        graphs[2].values = try allocator.dupe(f64, &.{ self.down, 0, self.up, 0, 0 });
        graphs[2].tooltip = try std.fmt.allocPrint(allocator, "Download: {d:.1} KiB/s\nUpload: {d:.1} KiB/s", .{ self.down / 1024, self.up / 1024 });
        return result;
    }
};
/// Adds an empty item that `out` owns, so a failure while filling it is freed with `out`.
fn append(allocator: std.mem.Allocator, out: *Update) !?*Item {
    const old = out.items orelse return null;
    const items = try allocator.alloc(Item, old.len + 1);
    @memcpy(items[0..old.len], old);
    items[old.len] = .{};
    allocator.free(old);
    out.items = items;
    return &items[old.len];
}
pub fn addNetwork(allocator: std.mem.Allocator, out: *Update, state: *const network.State) !void {
    const info = state.indicator();
    const item = try append(allocator, out) orelse return;
    item.icon = try allocator.dupe(u8, info.icon);
    item.tooltip = try allocator.dupe(u8, info.title);
}
pub fn addBattery(allocator: std.mem.Allocator, out: *Update, state: battery.State) !void {
    if (!state.visible()) return;
    var icon_buffer: [100]u8 = undefined;
    var time_buffer: [80]u8 = undefined;
    const icon = try state.icon(&icon_buffer);
    const duration = try state.duration(&time_buffer);
    const item = try append(allocator, out) orelse return;
    item.icon = try allocator.dupe(u8, icon);
    item.text = try allocator.dupe(u8, duration);
    item.tooltip = try std.fmt.allocPrint(allocator, "Battery: {d:.0}% · {s} · Quick Settings", .{ state.percent, state.description() });
}
pub fn addAudio(allocator: std.mem.Allocator, out: *Update, output: ?audio.State, input: ?audio.State) !void {
    if (output) |state| {
        const level = if (state.muted or state.percent == 0) "muted" else if (state.percent >= 66) "high" else if (state.percent >= 33) "medium" else "low";
        const item = try append(allocator, out) orelse return;
        item.icon = try std.fmt.allocPrint(allocator, "audio-volume-{s}-symbolic", .{level});
        item.tooltip = try std.fmt.allocPrint(allocator, "Volume: {d:.0}%", .{state.percent});
    }
    if (input) |state| if (state.muted) {
        const item = try append(allocator, out) orelse return;
        item.icon = try allocator.dupe(u8, "microphone-sensitivity-muted-symbolic");
        item.tooltip = try allocator.dupe(u8, "Microphone muted");
    };
}
fn diskSize(buffer: []u8, bytes: u128) ![]const u8 {
    var size: f64 = @floatFromInt(bytes);
    const units = "BKMGTPEZY";
    var unit: usize = 0;
    while (size >= 1024 and unit + 1 < units.len) : (unit += 1) size /= 1024;
    if (unit > 0 and size < 10) return std.fmt.bufPrint(buffer, "{d:.1}{c}", .{ @ceil(size * 10) / 10, units[unit] });
    return std.fmt.bufPrint(buffer, "{d:.0}{c}", .{ @ceil(size), units[unit] });
}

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

pub fn isUsage(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "claude") or std.mem.eql(u8, kind, "antigravity");
}

pub fn usageIcon(kind: []const u8) []const u8 {
    return if (std.mem.eql(u8, kind, "claude")) "claude-usage-symbolic" else "antigravity-usage-symbolic";
}

pub fn sample(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, zone: *const @import("desktop-datetime.zig").Zone, kind: []const u8) !Update {
    if (std.mem.eql(u8, kind, "disk")) {
        const items = try allocator.alloc(Item, 1);
        items[0] = .{};
        const result: Update = .{ .items = items };
        errdefer result.deinit(allocator);
        var stats: Statfs = undefined;
        const queried = if (darwin) blk: {
            const volume = macos.disk("/System/Volumes/Data") orelse macos.disk("/") orelse break :blk false;
            stats = .{ .f_blocks = volume.blocks, .f_bfree = volume.free, .f_frsize = @intCast(volume.block_size) };
            break :blk true;
        } else linux.errno(linux.syscall2(.statfs, @intFromPtr("/"), @intFromPtr(&stats))) == .SUCCESS;
        // Fragment-sized blocks; reserved free blocks count as unused.
        if (queried) {
            const block_size: u128 = @intCast(stats.f_frsize);
            const total = @as(u128, stats.f_blocks) * block_size;
            const used = @as(u128, stats.f_blocks -| stats.f_bfree) * block_size;
            var used_buffer: [48]u8 = undefined;
            var total_buffer: [48]u8 = undefined;
            items[0].text = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ try diskSize(&used_buffer, used), try diskSize(&total_buffer, total) });
        } else items[0].text = try allocator.dupe(u8, "—/—");
        items[0].tooltip = try allocator.dupe(u8, if (darwin) "Data volume usage" else "Root filesystem usage");
        return result;
    }
    const now = std.Io.Clock.real.now(io).toSeconds();
    const report = if (std.mem.eql(u8, kind, "claude")) usage.claude.read(allocator, io, environ) else usage.antigravity.read(allocator, io, environ);
    return usage.update(allocator, zone, report, usageIcon(kind), now);
}
