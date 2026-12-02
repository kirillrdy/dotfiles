//! Portal settings: fixed GNOME appearance values matching desktop.nix, and a
//! fontconfig serial that changes when font directories do.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const env = @import("desktop-env");
const mainloop = @import("desktop-loop.zig");
const dbus = @import("dbus");
const appearance = "org.freedesktop.appearance";
const fontconfig = "org.gnome.fontconfig";
const Setting = struct { key: []const u8, value: dbus.Value };
const Namespace = struct { name: []const u8, settings: []const Setting };
/// What sandboxed GTK apps would otherwise read from dconf.
const namespaces = [_]Namespace{
    .{ .name = appearance, .settings = &.{
        .{ .key = "color-scheme", .value = .{ .uint32 = 0 } },
        .{ .key = "contrast", .value = .{ .uint32 = 0 } },
    } },
    .{ .name = "org.gnome.desktop.interface", .settings = &.{
        .{ .key = "color-scheme", .value = .{ .string = "default" } },
        .{ .key = "icon-theme", .value = .{ .string = "Adwaita" } },
        .{ .key = "cursor-theme", .value = .{ .string = "Adwaita" } },
        .{ .key = "cursor-size", .value = .{ .int32 = 24 } },
        .{ .key = "font-name", .value = .{ .string = "Adwaita Sans 11" } },
        .{ .key = "document-font-name", .value = .{ .string = "Adwaita Sans 11" } },
        .{ .key = "monospace-font-name", .value = .{ .string = "Adwaita Mono 11" } },
        .{ .key = "gtk-enable-primary-paste", .value = .{ .boolean = true } },
        .{ .key = "enable-animations", .value = .{ .boolean = true } },
    } },
    .{ .name = "org.gnome.desktop.wm.preferences", .settings = &.{
        .{ .key = "button-layout", .value = .{ .string = "appmenu:close" } },
    } },
};
pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    connection: *dbus.Connection,
    fonts: ?*@import("desktop-watch.zig").Watcher = null,
    serial: i32 = 0,
    timer: u32 = 0,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, dirs: *const @import("desktop-paths.zig").Dirs, connection: *dbus.Connection) !*Service {
        const self = try allocator.create(Service);
        self.* = .{ .allocator = allocator, .io = io, .loop = loop, .connection = connection };
        errdefer self.destroy();
        // Font changes invalidate fontconfig caches in clients.
        if (@import("desktop-watch.zig").Watcher.create(allocator, io, loop, &fontsChanged, self)) |watcher| {
            self.fonts = watcher;
            try watcher.watch("/etc/fonts");
            if (environ.get("HOME")) |home| {
                const directory = try std.fmt.allocPrint(allocator, "{s}/.fonts", .{home});
                defer allocator.free(directory);
                try watcher.watch(directory);
            }
            const fonts = try std.fmt.allocPrint(allocator, "{s}/fonts", .{dirs.data});
            defer allocator.free(fonts);
            try watcher.watch(fonts);
        } else |_| {}
        return self;
    }
    pub fn destroy(self: *Service) void {
        if (self.timer != 0) _ = self.loop.remove(self.timer);
        if (self.fonts) |watcher| watcher.destroy();
        self.allocator.destroy(self);
    }
    fn fontsChanged(data: ?*anyopaque) void {
        const self: *Service = @ptrCast(@alignCast(data));
        if (self.timer == 0) self.timer = self.loop.timeout(100, self, fontsSettled);
    }
    fn fontsSettled(self: *Service) bool {
        self.timer = 0;
        self.serial +%= 1;
        self.connection.emit("/org/freedesktop/portal/desktop", "org.freedesktop.portal.Settings", "SettingChanged", .{ fontconfig, "serial", dbus.Value{ .int32 = self.serial } }) catch {};
        return false;
    }
    /// A setting's value; null for unknown settings.
    pub fn read(self: *Service, namespace: []const u8, key: []const u8) ?dbus.Value {
        if (std.mem.eql(u8, namespace, fontconfig)) return if (std.mem.eql(u8, key, "serial")) .{ .int32 = self.serial } else null;
        for (namespaces) |entry| if (std.mem.eql(u8, entry.name, namespace)) {
            for (entry.settings) |setting| if (std.mem.eql(u8, setting.key, key)) return setting.value;
        };
        return null;
    }
    fn matches(namespace: []const u8, patterns: []const []const u8) bool {
        if (patterns.len == 0) return true;
        for (patterns) |pattern| {
            if (pattern.len == 0 or std.mem.eql(u8, pattern, namespace)) return true;
            if (std.mem.endsWith(u8, pattern, "*") and std.mem.startsWith(u8, namespace, pattern[0 .. pattern.len - 1])) return true;
        }
        return false;
    }
    const Values = dbus.Dict([]const u8, dbus.Value);
    const Namespaces = dbus.Dict([]const u8, Values);
    /// Every setting in the namespaces matching `patterns`, allocated from `arena`.
    pub fn readAll(self: *Service, arena: std.mem.Allocator, patterns: []const []const u8) !Namespaces {
        var out: std.ArrayList(Namespaces.Entry) = .empty;
        for (namespaces) |entry| {
            if (!matches(entry.name, patterns)) continue;
            const values = try arena.alloc(Values.Entry, entry.settings.len);
            for (values, entry.settings) |*value, setting| value.* = .{ .key = setting.key, .value = setting.value };
            try out.append(arena, .{ .key = entry.name, .value = .{ .entries = values } });
        }
        if (matches(fontconfig, patterns)) {
            const values = try arena.dupe(Values.Entry, &.{.{ .key = "serial", .value = .{ .int32 = self.serial } }});
            try out.append(arena, .{ .key = fontconfig, .value = .{ .entries = values } });
        }
        return .{ .entries = out.items };
    }
    /// Answers Read, ReadOne and ReadAll.
    pub fn call(self: *Service, method: []const u8, message: *const dbus.Message) !void {
        const connection = self.connection;
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        if (std.mem.eql(u8, method, "ReadAll")) {
            const patterns = (try message.read(struct { []const []const u8 }))[0];
            return connection.reply(message, .{try self.readAll(arena.allocator(), patterns)});
        }
        const args = try message.read(struct { []const u8, []const u8 });
        const key = args[1];
        const value = self.read(args[0], key) orelse return connection.replyError(message, "org.freedesktop.portal.Error.NotFound", "Requested setting not found");
        // The deprecated Read wraps the value in a second variant.
        if (std.mem.eql(u8, method, "Read")) return connection.reply(message, .{dbus.Value{ .variant = &value }});
        try connection.reply(message, .{value});
    }
};
