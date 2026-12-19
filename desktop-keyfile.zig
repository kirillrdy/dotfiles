//! GKeyFile-style `[group]` / `key=value` files: desktop entries, mimeapps
//! lists and icon theme indexes. Values are not unescaped.
const std = @import("std");

/// Groups, keys and values point into the parsed bytes. A key repeated in a
/// group keeps every entry; lookups return the last one.
pub const KeyFile = struct {
    allocator: std.mem.Allocator,
    first_group: ?[]const u8 = null,
    entries: std.ArrayList(Entry) = .empty,
    /// The bytes the entries point into, when this key file owns them.
    data: []const u8 = &.{},

    pub const Entry = struct { group: []const u8, key: []const u8, value: []const u8 };

    pub fn deinit(self: *KeyFile) void {
        self.entries.deinit(self.allocator);
        self.allocator.free(self.data);
    }

    pub fn parse(allocator: std.mem.Allocator, data: []const u8) !KeyFile {
        if (!std.unicode.utf8ValidateSlice(data)) return error.InvalidKeyFile;
        var self: KeyFile = .{ .allocator = allocator };
        errdefer self.entries.deinit(allocator);
        var group: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimStart(u8, std.mem.trimEnd(u8, raw_line, "\r"), " \t");
            if (line.len == 0 or line[0] == '#') continue;
            if (line[0] == '[') {
                const close = std.mem.indexOfScalar(u8, line, ']') orelse return error.InvalidKeyFile;
                if (std.mem.trimEnd(u8, line[close + 1 ..], " \t").len != 0) return error.InvalidKeyFile;
                group = line[1..close];
                if (self.first_group == null) self.first_group = group;
                continue;
            }
            const equals = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidKeyFile;
            const current = group orelse return error.InvalidKeyFile;
            const key = std.mem.trimEnd(u8, line[0..equals], " \t");
            if (key.len == 0) return error.InvalidKeyFile;
            try self.entries.append(allocator, .{ .group = current, .key = key, .value = std.mem.trimStart(u8, line[equals + 1 ..], " \t") });
        }
        return self;
    }

    /// Reads and parses `path`; the key file owns the bytes.
    pub fn load(allocator: std.mem.Allocator, io: std.Io, path: []const u8, limit: usize) ?KeyFile {
        const data = @import("desktop-paths.zig").readFile(allocator, io, path, limit) catch return null;
        var file = parse(allocator, data) catch {
            allocator.free(data);
            return null;
        };
        file.data = data;
        return file;
    }

    pub fn string(self: *const KeyFile, group: []const u8, key: []const u8) ?[]const u8 {
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            const entry = self.entries.items[i];
            if (std.mem.eql(u8, entry.key, key) and std.mem.eql(u8, entry.group, group)) return entry.value;
        }
        return null;
    }

    pub fn localeString(self: *const KeyFile, group: []const u8, key: []const u8, languages: []const []const u8) ?[]const u8 {
        var name: [256]u8 = undefined;
        for (languages) |language| {
            const localized = std.fmt.bufPrint(&name, "{s}[{s}]", .{ key, language }) catch continue;
            if (self.string(group, localized)) |value| return value;
        }
        return self.string(group, key);
    }

    pub fn boolean(self: *const KeyFile, group: []const u8, key: []const u8) bool {
        const value = std.mem.trimEnd(u8, self.string(group, key) orelse return false, " \t");
        return std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
    }

    /// Splits a `;`-separated value, skipping empty items.
    pub fn list(self: *const KeyFile, group: []const u8, key: []const u8) std.mem.TokenIterator(u8, .scalar) {
        return std.mem.tokenizeScalar(u8, self.string(group, key) orelse "", ';');
    }
};

test "key files keep the last value per key and split lists" {
    const allocator = std.testing.allocator;
    var file = try KeyFile.parse(allocator,
        \\# comment
        \\[Desktop Entry]
        \\Name = Files
        \\OnlyShowIn=GNOME;;KDE;
        \\Terminal=true
        \\Name=Files Again
        \\[Other]
        \\Name=Ignored
    );
    defer file.deinit();
    try std.testing.expectEqualStrings("Files Again", file.string("Desktop Entry", "Name").?);
    try std.testing.expect(file.boolean("Desktop Entry", "Terminal"));
    var show = file.list("Desktop Entry", "OnlyShowIn");
    try std.testing.expectEqualStrings("GNOME", show.next().?);
    try std.testing.expectEqualStrings("KDE", show.next().?);
    try std.testing.expectEqual(null, show.next());
    try std.testing.expectError(error.InvalidKeyFile, KeyFile.parse(allocator, "[Desktop Entry]\nno equals\n"));
}
