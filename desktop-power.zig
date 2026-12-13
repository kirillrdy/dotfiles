//! Direct Linux power controls. The session writes them itself; boot and resume run `power restore`.
const std = @import("std");

pub const Profile = enum {
    performance,
    balanced,
    @"power-saver",

    pub fn parse(value: []const u8) !Profile {
        return std.meta.stringToEnum(Profile, value) orelse error.InvalidProfile;
    }
};
pub const State = struct {
    available: [3]bool = @splat(false),
    active: ?Profile = null,
};
const Path = [1024]u8;
fn path(buffer: *Path, comptime format: []const u8, args: anytype) ![]const u8 {
    return std.fmt.bufPrint(buffer, format, args);
}
fn read(io: std.Io, file_path: []const u8, buffer: []u8) ![]const u8 {
    var file = std.Io.Dir.cwd().openFile(io, file_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return error.FileNotFound,
        else => return error.ReadFailed,
    };
    defer file.close(io);
    var bufs = [_][]u8{buffer};
    const n = file.readStreaming(io, &bufs) catch |err| switch (err) {
        error.EndOfStream => 0,
        else => return error.ReadFailed,
    };
    if (n == buffer.len) return error.ValueTooLong;
    return std.mem.trim(u8, buffer[0..n], " \t\r\n");
}
fn write(io: std.Io, file_path: []const u8, value: []const u8) !void {
    var file = std.Io.Dir.cwd().openFile(io, file_path, .{ .mode = .write_only, .follow_symlinks = false }) catch return error.WriteFailed;
    defer file.close(io);
    file.setLength(io, 0) catch {};
    file.writeStreamingAll(io, value) catch return error.WriteFailed;
}
fn has(choices: []const u8, value: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, choices, " \t\r\n");
    while (words.next()) |word| if (std.mem.eql(u8, word, value)) return true;
    return false;
}
fn choose(choices: []const u8, candidates: []const []const u8) ![]const u8 {
    for (candidates) |candidate| if (has(choices, candidate)) return candidate;
    return error.UnsupportedProfile;
}
const Change = struct {
    file: []const u8,
    previous: []const u8,
    value: []const u8,
};
const Plan = struct {
    allocator: std.mem.Allocator,
    changes: std.ArrayList(Change) = .empty,
    fn deinit(self: *Plan) void {
        for (self.changes.items) |change| {
            self.allocator.free(change.file);
            self.allocator.free(change.previous);
        }
        self.changes.deinit(self.allocator);
    }
    fn add(self: *Plan, io: std.Io, file: []const u8, value: []const u8) !void {
        var buffer: [256]u8 = undefined;
        const old = try self.allocator.dupe(u8, try read(io, file, &buffer));
        errdefer self.allocator.free(old);
        const name = try self.allocator.dupe(u8, file);
        errdefer self.allocator.free(name);
        try self.changes.append(self.allocator, .{ .file = name, .previous = old, .value = value });
    }
    fn matches(self: Plan) bool {
        for (self.changes.items) |change| if (!std.mem.eql(u8, change.previous, change.value)) return false;
        return true;
    }
};

const sys = "/sys";
const state_dir = "/var/lib/desktop-power";

fn plan(allocator: std.mem.Allocator, io: std.Io, profile: Profile) !Plan {
    var result = Plan{ .allocator = allocator };
    errdefer result.deinit();
    var name: Path = undefined;
    var buffer: [1024]u8 = undefined;
    const platform_choices = read(io, try path(&name, "{s}/firmware/acpi/platform_profile_choices", .{sys}), &buffer) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    if (platform_choices.len > 0) {
        const value = try choose(platform_choices, switch (profile) {
            .performance => &.{"performance"},
            .balanced => &.{"balanced"},
            .@"power-saver" => &.{ "low-power", "quiet", "cool" },
        });
        try result.add(io, try path(&name, "{s}/firmware/acpi/platform_profile", .{sys}), value);
    }
    const directory = std.Io.Dir.cwd().openDir(io, try path(&name, "{s}/devices/system/cpu/cpufreq", .{sys}), .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return error.ReadFailed,
    };
    if (directory) |opened| {
        var dir = opened;
        defer dir.close(io);
        var iterator = dir.iterate();
        while (iterator.next(io) catch null) |entry| {
            const policy = entry.name;
            if (!std.mem.startsWith(u8, policy, "policy") or policy.len == 6) continue;
            for (policy[6..]) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidPolicy;
            const choices = read(io, try path(&name, "{s}/devices/system/cpu/cpufreq/{s}/energy_performance_available_preferences", .{ sys, policy }), &buffer) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            const value = try choose(choices, switch (profile) {
                .performance => &.{"performance"},
                .balanced => &.{ "balance_performance", "balance_power" },
                .@"power-saver" => &.{ "power", "balance_power" },
            });
            var driver_buffer: [128]u8 = undefined;
            const driver = try read(io, try path(&name, "{s}/devices/system/cpu/cpufreq/{s}/scaling_driver", .{ sys, policy }), &driver_buffer);
            if (std.mem.eql(u8, driver, "intel_pstate") or std.mem.eql(u8, driver, "amd-pstate-epp")) {
                try result.add(io, try path(&name, "{s}/devices/system/cpu/cpufreq/{s}/scaling_governor", .{ sys, policy }), "powersave");
            }
            try result.add(io, try path(&name, "{s}/devices/system/cpu/cpufreq/{s}/energy_performance_preference", .{ sys, policy }), value);
        }
    }
    if (result.changes.items.len == 0) return error.NoSupportedControls;
    return result;
}

pub fn inspect(allocator: std.mem.Allocator, io: std.Io) State {
    var state = State{};
    inline for (std.meta.tags(Profile), 0..) |profile, i| {
        if (plan(allocator, io, profile)) |value| {
            var candidate = value;
            defer candidate.deinit();
            state.available[i] = true;
            if (candidate.matches()) state.active = profile;
        } else |_| {}
    }
    return state;
}

pub fn apply(allocator: std.mem.Allocator, io: std.Io, profile: Profile) !void {
    var changes = try plan(allocator, io, profile);
    defer changes.deinit();
    var failure: ?anyerror = null;
    for (changes.changes.items) |change| {
        write(io, change.file, change.value) catch |err| {
            failure = err;
            break;
        };
    }
    if (failure == null) save(io, profile) catch |err| {
        failure = err;
    };
    if (failure) |err| {
        var restored = true;
        for (changes.changes.items) |change| write(io, change.file, change.previous) catch {
            restored = false;
        };
        return if (restored) err else error.RollbackFailed;
    }
}

fn save(io: std.Io, profile: Profile) !void {
    var name: Path = undefined;
    var temporary: Path = undefined;
    const destination = try path(&name, "{s}/profile", .{state_dir});
    const staging = try path(&temporary, "{s}/profile.tmp", .{state_dir});
    var file = std.Io.Dir.cwd().createFile(io, staging, .{ .truncate = true, .permissions = .fromMode(0o644) }) catch return error.SaveFailed;
    defer file.close(io);
    errdefer std.Io.Dir.cwd().deleteFile(io, staging) catch {};
    file.writeStreamingAll(io, @tagName(profile)) catch return error.SaveFailed;
    file.sync(io) catch return error.SaveFailed;
    std.Io.Dir.rename(std.Io.Dir.cwd(), staging, std.Io.Dir.cwd(), destination, io) catch return error.SaveFailed;
}

pub fn restore(allocator: std.mem.Allocator, io: std.Io) !void {
    var name: Path = undefined;
    var buffer: [64]u8 = undefined;
    const value = read(io, try path(&name, "{s}/profile", .{state_dir}), &buffer) catch |err| switch (err) {
        error.FileNotFound => "balanced",
        else => return err,
    };
    try apply(allocator, io, try Profile.parse(if (value.len == 0) "balanced" else value));
}

fn lock(io: std.Io) !std.Io.File {
    var name: Path = undefined;
    const file = std.Io.Dir.cwd().createFile(io, try path(&name, "{s}/lock", .{state_dir}), .{ .truncate = false, .permissions = .fromMode(0o664) }) catch return error.LockFailed;
    errdefer file.close(io);
    file.lock(io, .exclusive) catch return error.LockFailed;
    return file;
}

pub fn set(allocator: std.mem.Allocator, io: std.Io, profile: Profile) !void {
    const held = try lock(io);
    defer held.close(io);
    try apply(allocator, io, profile);
}

pub fn runArgs(init: std.process.Init, args: []const []const u8) !void {
    if (args.len != 2 or !std.mem.eql(u8, args[1], "restore")) return error.InvalidArguments;
    const held = try lock(init.io);
    defer held.close(init.io);
    restore(init.gpa, init.io) catch |err| switch (err) {
        error.NoSupportedControls => {},
        else => return err,
    };
}
