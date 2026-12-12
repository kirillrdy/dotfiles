//! Portal settings: fixed GNOME appearance values matching desktop.nix.
const std = @import("std");
const dbus = @import("dbus");
const Setting = struct { key: []const u8, value: dbus.Value };
const Namespace = struct { name: []const u8, settings: []const Setting };
/// What sandboxed GTK apps would otherwise read from dconf.
const namespaces = [_]Namespace{
    .{ .name = "org.freedesktop.appearance", .settings = &.{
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
    .{ .name = "org.gnome.fontconfig", .settings = &.{
        .{ .key = "serial", .value = .{ .int32 = 0 } },
    } },
};

fn read(namespace: []const u8, key: []const u8) ?dbus.Value {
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

fn readAll(arena: std.mem.Allocator, patterns: []const []const u8) !Namespaces {
    var out: std.ArrayList(Namespaces.Entry) = .empty;
    for (namespaces) |entry| {
        if (!matches(entry.name, patterns)) continue;
        const values = try arena.alloc(Values.Entry, entry.settings.len);
        for (values, entry.settings) |*value, setting| value.* = .{ .key = setting.key, .value = setting.value };
        try out.append(arena, .{ .key = entry.name, .value = .{ .entries = values } });
    }
    return .{ .entries = out.items };
}

/// Answers Read, ReadOne and ReadAll.
pub fn call(allocator: std.mem.Allocator, connection: *dbus.Connection, method: []const u8, message: *const dbus.Message) !void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    if (std.mem.eql(u8, method, "ReadAll")) {
        const patterns = (try message.read(struct { []const []const u8 }))[0];
        return connection.reply(message, .{try readAll(arena.allocator(), patterns)});
    }
    const args = try message.read(struct { []const u8, []const u8 });
    const value = read(args[0], args[1]) orelse return connection.replyError(message, "org.freedesktop.portal.Error.NotFound", "Requested setting not found");
    // The deprecated Read wraps the value in a second variant.
    if (std.mem.eql(u8, method, "Read")) return connection.reply(message, .{dbus.Value{ .variant = &value }});
    try connection.reply(message, .{value});
}
