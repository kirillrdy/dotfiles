//! Direct Linux power controls. Only main() runs privileged; the panel uses inspect().
const std = @import("std");
const linux = std.os.linux;

pub const Profile = enum {
    performance,
    balanced,
    @"power-saver",

    pub fn parse(value: []const u8) !Profile {
        if (std.mem.eql(u8, value, "performance")) return .performance;
        if (std.mem.eql(u8, value, "balanced")) return .balanced;
        if (std.mem.eql(u8, value, "power-saver")) return .@"power-saver";
        return error.InvalidProfile;
    }
};
pub const State = struct {
    available: [3]bool = @splat(false),
    active: ?Profile = null,
};
const Path = [1024:0]u8;
fn path(buffer: *Path, comptime format: []const u8, args: anytype) ![:0]const u8 {
    return std.fmt.bufPrintSentinel(buffer, format, args, 0);
}
fn read(file_path: [:0]const u8, buffer: []u8) ![]const u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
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
fn write(file_path: [:0]const u8, value: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var file = std.Io.Dir.cwd().openFile(io, file_path, .{ .mode = .write_only, .follow_symlinks = false }) catch return error.WriteFailed;
    defer file.close(io);
    // Truncate regular files (test fixtures) while ignoring errors on sysfs attributes.
    file.setLength(io, 0) catch {};
    // sysfs attributes expect a single write containing the complete value.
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
    file: [:0]const u8,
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
    fn add(self: *Plan, file: [:0]const u8, value: []const u8) !void {
        var buffer: [256]u8 = undefined;
        const old = try self.allocator.dupe(u8, try read(file, &buffer));
        errdefer self.allocator.free(old);
        const name = try self.allocator.dupeSentinel(u8, file, 0);
        errdefer self.allocator.free(name);
        try self.changes.append(self.allocator, .{ .file = name, .previous = old, .value = value });
    }
    fn matches(self: Plan) bool {
        for (self.changes.items) |change| if (!std.mem.eql(u8, change.previous, change.value)) return false;
        return true;
    }
};

pub const Backend = struct {
    // These paths are fixed in the installed helper, never taken from arguments/environment.
    root: []const u8 = "/sys",
    state: []const u8 = "/var/lib/desktop-power",

    fn plan(self: Backend, a: std.mem.Allocator, profile: Profile) !Plan {
        var result = Plan{ .allocator = a };
        errdefer result.deinit();
        var name: Path = undefined;
        var buffer: [1024]u8 = undefined;
        const platform_choices = read(try path(&name, "{s}/firmware/acpi/platform_profile_choices", .{self.root}), &buffer) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        if (platform_choices.len > 0) {
            const value = try choose(platform_choices, switch (profile) {
                .performance => &.{"performance"},
                .balanced => &.{"balanced"},
                .@"power-saver" => &.{ "low-power", "quiet", "cool" },
            });
            try result.add(try path(&name, "{s}/firmware/acpi/platform_profile", .{self.root}), value);
        }
        const io = std.Io.Threaded.global_single_threaded.io();
        const directory = std.Io.Dir.cwd().openDir(io, try path(&name, "{s}/devices/system/cpu/cpufreq", .{self.root}), .{ .iterate = true }) catch |err| switch (err) {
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
                const choices = read(try path(&name, "{s}/devices/system/cpu/cpufreq/{s}/energy_performance_available_preferences", .{ self.root, policy }), &buffer) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return err,
                };
                const value = try choose(choices, switch (profile) {
                    .performance => &.{"performance"},
                    .balanced => &.{ "balance_performance", "balance_power" },
                    .@"power-saver" => &.{ "power", "balance_power" },
                });
                var driver_buffer: [128]u8 = undefined;
                const driver = try read(try path(&name, "{s}/devices/system/cpu/cpufreq/{s}/scaling_driver", .{ self.root, policy }), &driver_buffer);
                // Active pstate's "performance" governor forces EPP=performance.
                // "powersave" permits all three EPP preferences, including performance.
                if (std.mem.eql(u8, driver, "intel_pstate") or std.mem.eql(u8, driver, "amd-pstate-epp")) {
                    try result.add(try path(&name, "{s}/devices/system/cpu/cpufreq/{s}/scaling_governor", .{ self.root, policy }), "powersave");
                }
                try result.add(try path(&name, "{s}/devices/system/cpu/cpufreq/{s}/energy_performance_preference", .{ self.root, policy }), value);
            }
        }
        if (result.changes.items.len == 0) return error.NoSupportedControls;
        return result;
    }

    pub fn inspect(self: Backend, a: std.mem.Allocator) State {
        var state = State{};
        inline for (std.meta.tags(Profile), 0..) |profile, i| {
            if (self.plan(a, profile)) |value| {
                var candidate = value;
                defer candidate.deinit();
                state.available[i] = true;
                if (candidate.matches()) state.active = profile;
            } else |_| {}
        }
        return state;
    }

    pub fn apply(self: Backend, a: std.mem.Allocator, profile: Profile) !void {
        var changes = try self.plan(a, profile);
        defer changes.deinit();
        var failure: ?anyerror = null;
        for (changes.changes.items) |change| {
            // A preceding platform/governor write can also change EPP implicitly.
            write(change.file, change.value) catch |err| {
                failure = err;
                break;
            };
        }
        if (failure == null) self.save(profile) catch |err| {
            failure = err;
        };
        if (failure) |err| {
            var restored = true;
            // Restore the platform first, then governors and their EPP values.
            // Include controls that may have changed implicitly before a failure.
            for (changes.changes.items) |change| write(change.file, change.previous) catch {
                restored = false;
            };
            return if (restored) err else error.RollbackFailed;
        }
    }

    fn save(self: Backend, profile: Profile) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        var name: Path = undefined;
        var temporary: Path = undefined;
        const destination = try path(&name, "{s}/profile", .{self.state});
        const staging = try path(&temporary, "{s}/profile.tmp", .{self.state});
        var file = std.Io.Dir.cwd().createFile(io, staging, .{ .truncate = true, .permissions = .fromMode(0o644) }) catch return error.SaveFailed;
        defer file.close(io);
        errdefer std.Io.Dir.cwd().deleteFile(io, staging) catch {};
        file.writeStreamingAll(io, @tagName(profile)) catch return error.SaveFailed;
        file.sync(io) catch return error.SaveFailed;
        std.Io.Dir.rename(std.Io.Dir.cwd(), staging, std.Io.Dir.cwd(), destination, io) catch return error.SaveFailed;
    }

    pub fn restore(self: Backend, a: std.mem.Allocator) !void {
        var name: Path = undefined;
        var buffer: [64]u8 = undefined;
        const value = read(try path(&name, "{s}/profile", .{self.state}), &buffer) catch |err| switch (err) {
            error.FileNotFound => "balanced",
            else => return err,
        };
        try self.apply(a, try Profile.parse(value));
    }
};

pub fn runArgs(init: std.process.Init, args: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    // Validate before opening files. No arbitrary paths or commands are accepted.
    const restore = args.len == 2 and std.mem.eql(u8, args[1], "restore");
    const profile: ?Profile = if (args.len == 3 and std.mem.eql(u8, args[1], "set")) try Profile.parse(args[2]) else if (restore) null else return error.InvalidArguments;
    if (linux.geteuid() != 0) return error.RootRequired;
    var lock_file = std.Io.Dir.cwd().createFile(init.io, "/var/lib/desktop-power/lock", .{ .truncate = false, .permissions = .fromMode(0o600) }) catch return error.LockFailed;
    defer lock_file.close(init.io);
    lock_file.lock(init.io, .exclusive) catch return error.LockFailed;
    const backend = Backend{};
    if (profile) |selected| {
        try backend.apply(init.gpa, selected);
    } else backend.restore(init.gpa) catch |err| switch (err) {
        error.NoSupportedControls => {},
        else => return err,
    };
}
