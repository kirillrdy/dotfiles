//! Icon theme lookup in Zig. Images decode through desktop-decode.zig.
const std = @import("std");
const Image = @import("desktop-raster.zig").Image;
const decode = @import("desktop-decode.zig");
const files = @import("desktop-paths.zig");
const KeyFile = @import("desktop-keyfile.zig").KeyFile;
const Resources = @import("desktop-resources.zig").Resources;
const Color = @import("desktop-raster.zig").Color;

pub const white: Color = .{ .red = 1, .green = 1, .blue = 1, .alpha = 1 };
pub const foreground: Color = .{ .red = 250.0 / 255.0, .green = 250.0 / 255.0, .blue = 251.0 / 255.0, .alpha = 1 };
const Directory = struct {
    path: []const u8,
    size: i64 = 0,
    scale: i64 = 1,
    min: ?i64 = null,
    max: ?i64 = null,
    threshold: i64 = 2,
    kind: enum { fixed, scalable, threshold } = .threshold,

    fn distance(self: Directory, size: u32, scale: u32) i64 {
        const requested = @as(i64, size) * scale;
        const low = switch (self.kind) {
            .fixed => self.size,
            .scalable => self.min orelse self.size,
            .threshold => self.size - self.threshold,
        } * self.scale;
        const high = switch (self.kind) {
            .fixed => self.size,
            .scalable => self.max orelse self.size,
            .threshold => self.size + self.threshold,
        } * self.scale;
        return @max(0, @max(low - requested, requested - high));
    }
};
const Theme = struct {
    name: []const u8,
    dirs: std.ArrayList(Directory) = .empty,
    inherits: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Theme, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        for (self.dirs.items) |dir| allocator.free(dir.path);
        self.dirs.deinit(allocator);
        for (self.inherits.items) |parent| allocator.free(parent);
        self.inherits.deinit(allocator);
    }
};
const Cached = struct { name: []const u8, size: u32, scale: u32, path: ?[]const u8 };

pub const Resolver = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    roots: []const []const u8,
    theme: []const u8,
    themes: std.ArrayList(Theme) = .empty,
    cache: std.ArrayList(Cached) = .empty,
    cache_cursor: usize = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, roots: []const []const u8, theme: []const u8) !Resolver {
        const owned = try allocator.alloc([]const u8, roots.len);
        var copied: usize = 0;
        errdefer {
            for (owned[0..copied]) |root| allocator.free(root);
            allocator.free(owned);
        }
        for (owned, roots) |*out, root| {
            out.* = try allocator.dupe(u8, root);
            copied += 1;
        }
        return .{ .allocator = allocator, .io = io, .roots = owned, .theme = try allocator.dupe(u8, theme) };
    }
    pub fn deinit(self: *Resolver) void {
        const alloc = self.allocator;
        for (self.cache.items) |entry| {
            alloc.free(entry.name);
            if (entry.path) |path| alloc.free(path);
        }
        self.cache.deinit(alloc);
        for (self.themes.items) |*theme| theme.deinit(alloc);
        self.themes.deinit(alloc);
        for (self.roots) |root| alloc.free(root);
        alloc.free(self.roots);
        alloc.free(self.theme);
    }
    fn themeInfo(self: *Resolver, name: []const u8) !usize {
        for (self.themes.items, 0..) |theme, i| if (std.mem.eql(u8, theme.name, name)) return i;
        const alloc = self.allocator;
        var theme: Theme = .{ .name = try alloc.dupe(u8, name) };
        errdefer theme.deinit(alloc);
        for (self.roots) |root| {
            var buffer: [4096]u8 = undefined;
            const path = std.fmt.bufPrint(&buffer, "{s}/{s}/index.theme", .{ root, name }) catch continue;
            var index = KeyFile.load(alloc, self.io, path, 1 << 20) orelse continue;
            defer index.deinit();
            for (index.entries.items) |entry| {
                const section = entry.group;
                const key = entry.key;
                const value = std.mem.trimEnd(u8, entry.value, " \t");
                if (std.mem.eql(u8, section, "Icon Theme")) {
                    const inherits = std.mem.eql(u8, key, "Inherits");
                    if (!inherits and !std.mem.eql(u8, key, "Directories") and !std.mem.eql(u8, key, "ScaledDirectories")) continue;
                    var parts = std.mem.splitScalar(u8, value, ',');
                    while (parts.next()) |raw| {
                        const part = std.mem.trim(u8, raw, " \t");
                        if (part.len == 0) continue;
                        if (inherits) {
                            try theme.inherits.ensureUnusedCapacity(alloc, 1);
                            theme.inherits.appendAssumeCapacity(try alloc.dupe(u8, part));
                            continue;
                        }
                        for (theme.dirs.items) |existing| {
                            if (std.mem.eql(u8, existing.path, part)) break;
                        } else {
                            try theme.dirs.ensureUnusedCapacity(alloc, 1);
                            theme.dirs.appendAssumeCapacity(.{ .path = try alloc.dupe(u8, part) });
                        }
                    }
                } else for (theme.dirs.items) |*dir| {
                    if (!std.mem.eql(u8, dir.path, section)) continue;
                    if (std.mem.eql(u8, key, "Type")) {
                        dir.kind = if (std.mem.eql(u8, value, "Fixed")) .fixed else if (std.mem.eql(u8, value, "Scalable")) .scalable else .threshold;
                    } else {
                        const n = std.fmt.parseInt(i64, value, 10) catch continue;
                        if (n < 0 or n > 32768) continue;
                        if (std.mem.eql(u8, key, "Size")) dir.size = n;
                        if (std.mem.eql(u8, key, "Scale") and n > 0) dir.scale = n;
                        if (std.mem.eql(u8, key, "MinSize")) dir.min = n;
                        if (std.mem.eql(u8, key, "MaxSize")) dir.max = n;
                        if (std.mem.eql(u8, key, "Threshold")) dir.threshold = n;
                    }
                }
            }
            break;
        }
        if (theme.dirs.items.len == 0 and std.mem.eql(u8, name, "hicolor")) {
            for ([_][]const u8{ "actions", "apps", "categories", "devices", "emblems", "mimetypes", "places", "status" }) |context| {
                try theme.dirs.ensureUnusedCapacity(alloc, 1);
                theme.dirs.appendAssumeCapacity(.{ .path = try std.fmt.allocPrint(alloc, "scalable/{s}", .{context}), .size = 16, .kind = .scalable, .min = 1, .max = 512 });
            }
        }
        try self.themes.append(alloc, theme);
        return self.themes.items.len - 1;
    }
    /// Found paths are written to `found`; the result is a slice of it.
    fn inTheme(self: *Resolver, name: []const u8, size: u32, scale: u32, theme_name: []const u8, visited: *std.ArrayList([]const u8), found: *[4096]u8) anyerror!?[]const u8 {
        for (visited.items) |old| if (std.mem.eql(u8, old, theme_name)) return null;
        if (visited.items.len >= visited.capacity or !validName(theme_name)) return null;
        const index = try self.themeInfo(theme_name);
        const theme = self.themes.items[index];
        visited.appendAssumeCapacity(theme.name);
        var best: ?[]const u8 = null;
        var best_dir: ?Directory = null;
        var distance: i64 = std.math.maxInt(i64);
        for ([_]bool{ true, false }) |exact| {
            for (theme.dirs.items) |dir| {
                var parts = std.mem.splitScalar(u8, dir.path, '/');
                const parent = while (parts.next()) |part| {
                    if (std.mem.eql(u8, part, "..")) break true;
                } else false;
                if (dir.size <= 0 or dir.path.len == 0 or dir.path[0] == '/' or std.mem.indexOfScalar(u8, dir.path, 0) != null or parent) continue;
                const d = dir.distance(size, scale);
                if (exact and (d != 0 or dir.scale != scale)) continue;
                // Prefer the nearest size, then downscaling over upscaling, then the closer size, then the exact scale.
                if (!exact) if (best_dir) |current| {
                    if (d != distance) {
                        if (d > distance) continue;
                    } else {
                        const requested = @as(i64, size) * scale;
                        const cand_size = dir.size * dir.scale;
                        const best_size = current.size * current.scale;
                        const cand_downscale = cand_size >= requested;
                        const best_downscale = best_size >= requested;
                        const better = if (cand_downscale != best_downscale)
                            cand_downscale
                        else if (cand_size != best_size)
                            (if (cand_downscale) cand_size < best_size else cand_size > best_size)
                        else
                            dir.scale == scale and current.scale != scale;
                        if (!better) continue;
                    }
                };
                for (self.roots) |root| {
                    if (self.file(root, theme.name, dir.path, name, found)) |path| {
                        if (exact) return path;
                        best = path;
                        best_dir = dir;
                        distance = d;
                        break;
                    }
                }
            }
            if (best != null) return best;
        }
        for (theme.inherits.items) |parent| if (try self.inTheme(name, size, scale, parent, visited, found)) |path| return path;
        return null;
    }
    fn file(self: *Resolver, root: []const u8, theme: []const u8, dir: []const u8, name: []const u8, found: *[4096]u8) ?[]const u8 {
        var buf: [4096]u8 = undefined;
        for ([_][]const u8{ ".png", ".symbolic.png", ".svg", ".xpm" }) |ext| {
            const path = std.fmt.bufPrint(&buf, "{s}/{s}/{s}/{s}{s}", .{ root, theme, dir, name, ext }) catch continue;
            if (std.Io.Dir.cwd().access(self.io, path, .{ .read = true })) |_| {
                @memcpy(found[0..path.len], path);
                return found[0..path.len];
            } else |_| {}
        }
        return null;
    }
    pub fn lookup(self: *Resolver, name: []const u8, size: u32, scale: u32) !?[]const u8 {
        if (!validName(name) or size == 0 or size > 4096 or scale == 0 or scale > 8) return null;
        for (self.cache.items) |entry| if (entry.size == size and entry.scale == scale and std.mem.eql(u8, entry.name, name)) return entry.path;
        var visited_buffer: [64][]const u8 = undefined;
        var visited: std.ArrayList([]const u8) = .initBuffer(&visited_buffer);
        var found: [4096]u8 = undefined;
        var path = try self.inTheme(name, size, scale, self.theme, &visited, &found);
        if (path == null) path = try self.inTheme(name, size, scale, "hicolor", &visited, &found);
        if (path == null) for (self.roots) |root| {
            if (self.file(root, "", "", name, &found)) |value| {
                path = value;
                break;
            }
        };
        const alloc = self.allocator;
        const key = try alloc.dupe(u8, name);
        errdefer alloc.free(key);
        const owned_path = if (path) |value| try alloc.dupe(u8, value) else null;
        errdefer if (owned_path) |value| alloc.free(value);
        const entry: Cached = .{ .name = key, .size = size, .scale = scale, .path = owned_path };
        if (self.cache.items.len < 512) {
            try self.cache.append(alloc, entry);
        } else {
            const old = self.cache.items[self.cache_cursor];
            alloc.free(old.name);
            if (old.path) |value| alloc.free(value);
            self.cache.items[self.cache_cursor] = entry;
            self.cache_cursor = (self.cache_cursor + 1) % self.cache.items.len;
        }
        return owned_path;
    }
};

fn validName(name: []const u8) bool {
    return name.len > 0 and name.len < 256 and std.mem.indexOfAny(u8, name, "/\\\x00") == null and !std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..");
}

pub fn userTheme(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, dirs: *const files.Dirs) !Resolver {
    var roots: std.ArrayList([]const u8) = .empty;
    defer {
        for (roots.items) |root| allocator.free(root);
        roots.deinit(allocator);
    }
    const system = environ.get("XDG_DATA_DIRS") orelse "/usr/local/share:/usr/share";
    try roots.ensureTotalCapacity(allocator, 3 + std.mem.countScalar(u8, system, ':') + 1);
    roots.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s}/.icons", .{dirs.home}));
    roots.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s}/icons", .{dirs.data}));
    var paths = std.mem.splitScalar(u8, system, ':');
    while (paths.next()) |path| if (std.fs.path.isAbsolute(path)) {
        roots.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "{s}/icons", .{path}));
    };
    roots.appendAssumeCapacity(try allocator.dupe(u8, "/usr/share/pixmaps"));
    return Resolver.init(allocator, io, roots.items, "Adwaita");
}

pub fn load(resources: *Resources, allocator: std.mem.Allocator, name: []const u8, size: u32, scale: u32, tint: ?Color) ?Image {
    if (size == 0 or size > 4096 or scale == 0 or scale > 8) return null;
    if (std.fs.path.isAbsolute(name)) return loadPath(allocator, resources.io, name, size * scale, tint);
    const theme = resources.iconTheme() orelse return null;
    const path = (theme.lookup(name, size, scale) catch return null) orelse return null;
    return loadPath(allocator, resources.io, path, size * scale, tint);
}

fn loadPath(allocator: std.mem.Allocator, io: std.Io, path: []const u8, physical: u32, tint: ?Color) ?Image {
    if (tint) |rgba| {
        if (std.mem.endsWith(u8, path, ".symbolic.png")) return symbolicPng(allocator, io, path, physical, rgba);
        for ([_][]const u8{ "-symbolic.svg", "-symbolic-ltr.svg", "-symbolic-rtl.svg" }) |suffix| {
            if (std.mem.endsWith(u8, path, suffix)) return symbolic(allocator, io, path, physical, rgba);
        }
    }
    return decode.file(allocator, io, path, physical);
}

pub fn loadApp(resources: *Resources, allocator: std.mem.Allocator, icon: ?[]const u8, size: u32, fallback: ?Image, fallback_name: ?[]const u8) ?Image {
    if (size == 0) return null;
    if (icon) |value| if (value.len > 0) {
        if (load(resources, allocator, value, size, 1, foreground)) |image| return image;
        if (!std.fs.path.isAbsolute(value)) {
            var buffer: [256]u8 = undefined;
            const suffix = "-symbolic";
            const variant = if (std.mem.endsWith(u8, value, suffix))
                std.fmt.bufPrint(&buffer, "{s}", .{value[0 .. value.len - suffix.len]}) catch null
            else
                std.fmt.bufPrint(&buffer, "{s}{s}", .{ value, suffix }) catch null;
            if (variant) |name| if (load(resources, allocator, name, size, 1, foreground)) |image| return image;
        }
    };
    if (fallback) |image| return decode.clone(allocator, image);
    if (fallback_name) |name| return load(resources, allocator, name, size, 1, null);
    return null;
}

fn symbolic(allocator: std.mem.Allocator, io: std.Io, path: []const u8, size: u32, tint: Color) ?Image {
    const data = decode.read(allocator, io, path) orelse return null;
    defer allocator.free(data);
    const channel = struct {
        fn f(value: f64) u32 {
            return @intFromFloat(@round(std.math.clamp(value, 0, 1) * 255));
        }
    }.f;
    const color: decode.Color = .{ .rgb = channel(tint.red) << 16 | channel(tint.green) << 8 | channel(tint.blue) };
    return decode.symbolic(allocator, data, size, .{ .foreground = color }, tint.alpha);
}

fn symbolicPng(allocator: std.mem.Allocator, io: std.Io, path: []const u8, size: u32, tint: Color) ?Image {
    const image = decode.file(allocator, io, path, size) orelse return null;
    const colors = [_][3]u32{
        .{ @intFromFloat(std.math.clamp(tint.red, 0, 1) * 255), @intFromFloat(std.math.clamp(tint.green, 0, 1) * 255), @intFromFloat(std.math.clamp(tint.blue, 0, 1) * 255) },
        .{ 77, 153, 5 },
        .{ 244, 120, 61 },
        .{ 203, 0, 0 },
    };
    const opacity: u32 = @intFromFloat(std.math.clamp(tint.alpha, 0, 1) * 255);
    const words: []u32 = @constCast(std.mem.bytesAsSlice(u32, image.pixels));
    for (words) |*pixel| {
        const alpha = pixel.* >> 24;
        if (alpha == 0) {
            pixel.* = 0;
            continue;
        }
        var source: [3]u32 = undefined;
        for (&source, [_]u5{ 16, 8, 0 }) |*channel, shift| channel.* = @min(255, (((pixel.* >> shift) & 255) * 255 + alpha / 2) / alpha);
        const weights = [4]u32{ 255 -| (source[0] + source[1] + source[2]), source[0], source[1], source[2] };
        var rgb: [3]u32 = @splat(0);
        for (colors, weights) |color, weight| for (&rgb, color) |*out, channel| {
            out.* += channel * weight;
        };
        const result = alpha * opacity / 255;
        pixel.* = result << 24;
        for (rgb, [_]u5{ 16, 8, 0 }) |channel, shift| pixel.* |= ((@min(255, channel / 255) * result + 127) / 255) << shift;
    }
    return image;
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        return .{ .tmp = tmp, .root = try std.testing.allocator.dupe(u8, buffer[0..try tmp.dir.realPath(std.testing.io, &buffer)]) };
    }
    fn deinit(self: *Fixture) void {
        std.testing.allocator.free(self.root);
        self.tmp.cleanup();
    }
    fn put(self: *Fixture, path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(path)) |dir| try self.tmp.dir.createDirPath(std.testing.io, dir);
        try self.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = data });
    }
};

test "theme lookup respects root overrides, size, scale and inheritance cycles" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const index =
        "[Icon Theme]\nName=Child\nInherits=Parent\nDirectories=16/apps,48/apps,scalable/status\nScaledDirectories=16@2/apps\n" ++
        "[16/apps]\nSize=16\nType=Fixed\n[48/apps]\nSize=48\nType=Fixed\n" ++
        "[scalable/status]\nSize=16\nType=Scalable\nMinSize=8\nMaxSize=64\n" ++
        "[16@2/apps]\nSize=16\nScale=2\nType=Fixed\n";
    try fixture.put("system/Child/index.theme", index);
    try fixture.put("system/Child/16/apps/app.svg", "");
    try fixture.put("user/Child/16/apps/app.svg", "");
    try fixture.put("system/Child/48/apps/app.png", "");
    try fixture.put("system/Child/16@2/apps/app.svg", "");
    try fixture.put("system/Child/scalable/status/state-symbolic.svg", "");
    try fixture.put("system/Parent/index.theme", "[Icon Theme]\nInherits=Child\nDirectories=32/apps\n[32/apps]\nSize=32\nType=Fixed\n");
    try fixture.put("system/Parent/32/apps/app.svg", "");
    try fixture.put("system/Parent/32/apps/inherited.svg", "");
    try fixture.put("system/hicolor/scalable/status/fallback.svg", "");
    const user = try std.fmt.allocPrint(std.testing.allocator, "{s}/user", .{fixture.root});
    defer std.testing.allocator.free(user);
    const system = try std.fmt.allocPrint(std.testing.allocator, "{s}/system", .{fixture.root});
    defer std.testing.allocator.free(system);
    var theme = try Resolver.init(std.testing.allocator, std.testing.io, &.{ user, system }, "Child");
    defer theme.deinit();
    try std.testing.expect(std.mem.endsWith(u8, (try theme.lookup("app", 16, 1)).?, "user/Child/16/apps/app.svg"));
    try std.testing.expect(std.mem.endsWith(u8, (try theme.lookup("app", 16, 2)).?, "Child/16@2/apps/app.svg"));
    try std.testing.expect(std.mem.endsWith(u8, (try theme.lookup("app", 32, 1)).?, "Child/16@2/apps/app.svg"));
    try std.testing.expect(std.mem.endsWith(u8, (try theme.lookup("app", 40, 1)).?, "Child/48/apps/app.png"));
    try std.testing.expect(std.mem.endsWith(u8, (try theme.lookup("state-symbolic", 24, 2)).?, "scalable/status/state-symbolic.svg"));
    try std.testing.expect(std.mem.endsWith(u8, (try theme.lookup("inherited", 32, 1)).?, "Parent/32/apps/inherited.svg"));
    try std.testing.expect(std.mem.endsWith(u8, (try theme.lookup("fallback", 32, 1)).?, "hicolor/scalable/status/fallback.svg"));
    try std.testing.expectEqual(@as(?[]const u8, null), try theme.lookup("missing", 16, 1));
    const cached = theme.cache.items.len;
    _ = try theme.lookup("missing", 16, 1);
    try std.testing.expectEqual(cached, theme.cache.items.len);
    try std.testing.expectEqual(@as(?[]const u8, null), try theme.lookup("../escape", 16, 1));
    for (0..520) |i| {
        var buffer: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&buffer, "missing-{d}", .{i});
        try std.testing.expectEqual(@as(?[]const u8, null), try theme.lookup(name, 16, 1));
    }
    try std.testing.expectEqual(@as(usize, 512), theme.cache.items.len);
    try std.testing.expect(std.mem.endsWith(u8, (try theme.lookup("app", 16, 1)).?, "user/Child/16/apps/app.svg"));
}
