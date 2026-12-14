//! Local file enumeration and portal filters. No GTK widget or filter objects.
//! Directories are read in a std.Io task with the file information GIO's
//! local file enumerator reported, and results are delivered on the main loop.
const std = @import("std");
const mainloop = @import("desktop-loop");
const paths = @import("desktop-paths.zig");
const mime = @import("desktop-mime.zig");
const Resources = @import("desktop-resources.zig").Resources;

pub const Entry = struct {
    name: []const u8,
    label: []const u8,
    content_type: ?[]const u8,
    directory: bool,
    hidden: bool,
    selected: bool = false,
    size: u64 = 0,
    modified: u64 = 0,
    sort_key: []const u8 = "",
};
pub const Rule = struct { mime: bool, pattern: []const u8 };
pub fn matches(entry: Entry, rules: []const Rule, database: ?*const mime.Database) bool {
    if (entry.directory or rules.len == 0) return true;
    for (rules) |rule| {
        if (!rule.mime) {
            if (simpleMatch(rule.pattern, entry.name)) return true;
        } else if (entry.content_type) |content_type| {
            const db = database orelse continue;
            if (db.isA(content_type, rule.pattern)) return true;
        }
    }
    return false;
}

fn simpleMatch(pattern: []const u8, name: []const u8) bool {
    const view = std.unicode.Utf8View.init(name) catch return false;
    var characters: std.ArrayList(u21) = .empty;
    var buffer: [1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |point| characters.append(fixed.allocator(), point) catch return false;
    return matchFrom(pattern, characters.items);
}

fn matchFrom(pattern: []const u8, name: []const u21) bool {
    var p: usize = 0;
    var n: usize = 0;
    var star_p: ?usize = null;
    var star_n: usize = 0;
    while (n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            star_p = p;
            star_n = n;
            p += 1;
            continue;
        }
        if (p < pattern.len) {
            const length = std.unicode.utf8ByteSequenceLength(pattern[p]) catch 1;
            const point = if (pattern[p] == '?') name[n] else std.unicode.utf8Decode(pattern[p..@min(pattern.len, p + length)]) catch pattern[p];
            if (point == name[n]) {
                p += if (pattern[p] == '?') 1 else length;
                n += 1;
                continue;
            }
        }
        const star = star_p orelse return false;
        p = star + 1;
        star_n += 1;
        n = star_n;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

pub const Scan = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    resources: *Resources,
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,
    path: []const u8,
    cancelled: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    context: ?*anyopaque,
    completed: *const fn (?*anyopaque, *Scan, ?anyerror) void,

    pub fn start(allocator: std.mem.Allocator, io: std.Io, loop: *mainloop.MainLoop, resources: *Resources, path: []const u8, context: ?*anyopaque, completed: *const fn (?*anyopaque, *Scan, ?anyerror) void) !*Scan {
        const self = try allocator.create(Scan);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .resources = resources, .arena = .init(allocator), .path = undefined, .context = context, .completed = completed };
        errdefer self.arena.deinit();
        self.path = try self.arena.allocator().dupe(u8, path);
        loop.background(self, work, deliver);
        return self;
    }

    pub fn cancel(self: *Scan) void {
        self.cancelled.store(true, .release);
    }

    pub fn destroy(self: *Scan) void {
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn work(self: *Scan) void {
        self.failure = if (self.read()) |_| null else |err| err;
        if (self.cancelled.load(.acquire)) self.failure = error.DirectoryUnavailable;
        if (self.failure == null) std.mem.sort(Entry, self.entries.items, {}, less);
    }

    fn deliver(self: *Scan) void {
        self.completed(self.context, self, self.failure);
    }

    fn read(self: *Scan) !void {
        const allocator = self.arena.allocator();
        const listing = paths.list(allocator, self.io, self.path) catch return error.DirectoryUnavailable;
        const hidden_list = paths.readFile(allocator, self.io, try std.fmt.allocPrint(allocator, "{s}/.hidden", .{std.mem.trimEnd(u8, self.path, "/")}), 1 << 20) catch "";
        const db = self.resources.mimeDatabase();
        for (listing) |item| {
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            if (self.entries.items.len >= 65536) return error.DirectoryTooLarge;
            const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, self.path, "/"), item.name });
            const stat = std.Io.Dir.cwd().statFile(self.io, full, .{}) catch
                (std.Io.Dir.cwd().statFile(self.io, full, .{ .follow_symlinks = false }) catch continue);
            const label = try displayName(allocator, item.name);
            try self.entries.append(allocator, .{
                .name = item.name,
                .label = label,
                .content_type = if (db) |database| try allocator.dupe(u8, database.forFile(self.io, full)) else null,
                .directory = stat.kind == .directory,
                .hidden = item.name[0] == '.' or listed(hidden_list, item.name),
                .size = stat.size,
                .modified = @intCast(@max(0, stat.mtime.toSeconds())),
                .sort_key = try collateKeyForFilename(allocator, label),
            });
        }
    }

    fn less(_: void, left: Entry, right: Entry) bool {
        if (left.directory != right.directory) return left.directory;
        if (left.sort_key.len > 0 and right.sort_key.len > 0) return std.mem.lessThan(u8, left.sort_key, right.sort_key);
        return std.ascii.lessThanIgnoreCase(left.name, right.name);
    }
};

/// GLib's g_utf8_collate_key_for_filename on bytes: dots sort first and digit
/// runs compare by value, so "file9" comes before "file10".
fn collateKeyForFilename(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const sentinel = "\x01\x01\x01";
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(allocator);
    var append: std.ArrayList(u8) = .empty;
    defer append.deinit(allocator);
    var prev: usize = 0;
    var p: usize = 0;
    while (p < text.len) : (p += 1) {
        switch (text[p]) {
            '.' => {
                try result.appendSlice(allocator, text[prev..p]);
                try result.appendSlice(allocator, sentinel ++ "\x01");
                prev = p + 1;
            },
            '0'...'9' => {
                try result.appendSlice(allocator, text[prev..p]);
                try result.appendSlice(allocator, sentinel ++ "\x02");
                prev = p;
                var leading_zeros: usize = undefined;
                var digits: usize = undefined;
                if (text[p] == '0') {
                    leading_zeros = 1;
                    digits = 0;
                } else {
                    leading_zeros = 0;
                    digits = 1;
                }
                while (true) {
                    p += 1;
                    if (p >= text.len) break;
                    if (text[p] == '0' and digits == 0) {
                        leading_zeros += 1;
                    } else if (std.ascii.isDigit(text[p])) {
                        digits += 1;
                    } else {
                        if (digits == 0) {
                            digits += 1;
                            leading_zeros -= 1;
                        }
                        break;
                    }
                }
                while (digits > 1) : (digits -= 1) try result.append(allocator, ':');
                if (leading_zeros > 0) {
                    try append.append(allocator, @truncate(leading_zeros));
                    prev += leading_zeros;
                }
                try result.appendSlice(allocator, text[prev..p]);
                prev = p;
                p -= 1;
            },
            else => {},
        }
    }
    try result.appendSlice(allocator, text[prev..p]);
    try result.appendSlice(allocator, append.items);
    return result.toOwnedSlice(allocator);
}

fn listed(list: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |line| if (std.mem.eql(u8, std.mem.trimEnd(u8, line, "\r"), name)) return true;
    return false;
}

fn displayName(allocator: std.mem.Allocator, name: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(name)) return allocator.dupe(u8, name);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < name.len) {
        const length = std.unicode.utf8ByteSequenceLength(name[i]) catch 0;
        if (length > 0 and i + length <= name.len and std.unicode.utf8ValidateSlice(name[i .. i + length])) {
            try out.appendSlice(allocator, name[i .. i + length]);
            i += length;
        } else {
            try out.appendSlice(allocator, "\u{FFFD}");
            i += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

test "filename keys sort digit runs by value" {
    const allocator = std.testing.allocator;
    const key9 = try collateKeyForFilename(allocator, "file9.txt");
    defer allocator.free(key9);
    const key10 = try collateKeyForFilename(allocator, "file10.txt");
    defer allocator.free(key10);
    try std.testing.expect(std.mem.order(u8, key9, key10) == .lt);
}

test "file filters preserve directories and combine glob and MIME rules" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const expect = std.testing.expect;
    var resources: Resources = .init(std.testing.allocator, std.testing.io, environ);
    defer resources.deinit();
    const db = resources.mimeDatabase();
    const entry: Entry = .{ .name = "日本語.txt", .label = "日本語.txt", .content_type = "text/plain", .directory = false, .hidden = false };
    try expect(matches(entry, &.{}, db));
    try expect(matches(entry, &.{.{ .mime = false, .pattern = "*.txt" }}, db));
    try expect(matches(entry, &.{.{ .mime = false, .pattern = "???.txt" }}, db));
    try expect(!matches(entry, &.{.{ .mime = false, .pattern = "*.png" }}, db));
    try expect(!matches(entry, &.{.{ .mime = false, .pattern = "[日]*" }}, db));
    try expect(matches(entry, &.{ .{ .mime = false, .pattern = "*.png" }, .{ .mime = true, .pattern = "text/plain" } }, db));
    var folder = entry;
    folder.directory = true;
    try expect(matches(folder, &.{.{ .mime = false, .pattern = "*.png" }}, db));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("a\u{FFFD}b", try displayName(arena.allocator(), "a\xffb"));
}

test "simple glob patterns match UTF-8 and wildcards" {
    try std.testing.expect(simpleMatch("*", "a.txt"));
    try std.testing.expect(simpleMatch("*.txt", "a.txt"));
    try std.testing.expect(!simpleMatch("*.TXT", "a.txt"));
    try std.testing.expect(simpleMatch("?.txt", "a.txt"));
    try std.testing.expect(!simpleMatch("?.txt", "ab.txt"));
    try std.testing.expect(simpleMatch("a*b*c", "aXbYc"));
    try std.testing.expect(simpleMatch("日*", "日本語.txt"));
    try std.testing.expect(simpleMatch("*語.txt", "日本語.txt"));
    try std.testing.expect(simpleMatch("[ab]*", "[ab]x"));
    try std.testing.expect(simpleMatch("", ""));
    try std.testing.expect(!simpleMatch("", "x"));
}
