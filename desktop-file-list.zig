//! Local file enumeration and portal filters.
//! Directories are read in a std.Io task and results are delivered on the main loop.
const std = @import("std");
const testing = @import("desktop-testing.zig");
const mainloop = @import("desktop-loop");
const paths = @import("desktop-paths.zig");
const mime = @import("desktop-mime.zig");
const Resources = @import("desktop-resources.zig").Resources;
const Dialog = @import("desktop-portal-file-chooser.zig").Dialog;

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
            const view = std.unicode.Utf8View.init(entry.name) catch continue;
            var characters: std.ArrayList(u21) = .empty;
            var buffer: [1024]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&buffer);
            var iterator = view.iterator();
            const decoded = while (iterator.nextCodepoint()) |point| {
                characters.append(fixed.allocator(), point) catch break false;
            } else true;
            if (decoded and matchFrom(rule.pattern, characters.items)) return true;
        } else if (entry.content_type) |content_type| {
            const db = database orelse continue;
            if (db.isA(content_type, rule.pattern)) return true;
        }
    }
    return false;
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
    entries: std.ArrayList(Entry) = .empty,
    path: []const u8,
    cancelled: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    dialog: *Dialog,

    pub fn start(allocator: std.mem.Allocator, io: std.Io, loop: *mainloop.MainLoop, resources: *Resources, path: []const u8, dialog: *Dialog) !*Scan {
        const self = try allocator.create(Scan);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .resources = resources, .path = try allocator.dupe(u8, path), .dialog = dialog };
        loop.background(self, work, deliver);
        return self;
    }

    pub fn cancel(self: *Scan) void {
        self.cancelled.store(true, .release);
    }

    pub fn destroy(self: *Scan) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.name);
            self.allocator.free(entry.label);
            if (entry.content_type) |value| self.allocator.free(value);
            self.allocator.free(entry.sort_key);
        }
        self.entries.deinit(self.allocator);
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    fn work(self: *Scan) void {
        self.failure = if (self.read()) |_| null else |err| err;
        if (self.cancelled.load(.acquire)) self.failure = error.DirectoryUnavailable;
        if (self.failure == null) std.mem.sort(Entry, self.entries.items, {}, less);
    }

    fn deliver(self: *Scan) void {
        self.dialog.scanned(self, self.failure);
    }

    fn read(self: *Scan) !void {
        const allocator = self.allocator;
        const listing = try paths.list(allocator, self.io, self.path);
        defer allocator.free(listing);
        // Each name moves into its entry; names not yet moved are freed on error.
        var index: usize = 0;
        errdefer for (listing[index..]) |item| allocator.free(item.name);
        const hidden_path = try std.fmt.allocPrint(allocator, "{s}/.hidden", .{std.mem.trimEnd(u8, self.path, "/")});
        defer allocator.free(hidden_path);
        const hidden_list = paths.readFile(allocator, self.io, hidden_path, 1 << 20) catch null;
        defer if (hidden_list) |list| allocator.free(list);
        const db = self.resources.mimeDatabase();
        while (index < listing.len) : (index += 1) {
            const item = listing[index];
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            if (self.entries.items.len >= 65536) return error.DirectoryTooLarge;
            const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, self.path, "/"), item.name });
            defer allocator.free(full);
            const stat = std.Io.Dir.cwd().statFile(self.io, full, .{}) catch
                (std.Io.Dir.cwd().statFile(self.io, full, .{ .follow_symlinks = false }) catch {
                    allocator.free(item.name);
                    continue;
                });
            const label = try displayName(allocator, item.name);
            errdefer allocator.free(label);
            // GLib's g_utf8_collate_key_for_filename on bytes: dots sort first and
            // digit runs compare by value, so "file9" comes before "file10".
            const sentinel = "\x01\x01\x01";
            var key: std.ArrayList(u8) = .empty;
            defer key.deinit(allocator);
            var zero_counts: std.ArrayList(u8) = .empty;
            defer zero_counts.deinit(allocator);
            var prev: usize = 0;
            var p: usize = 0;
            while (p < label.len) : (p += 1) {
                switch (label[p]) {
                    '.' => {
                        try key.appendSlice(allocator, label[prev..p]);
                        try key.appendSlice(allocator, sentinel ++ "\x01");
                        prev = p + 1;
                    },
                    '0'...'9' => {
                        try key.appendSlice(allocator, label[prev..p]);
                        try key.appendSlice(allocator, sentinel ++ "\x02");
                        prev = p;
                        var leading_zeros: usize = undefined;
                        var digits: usize = undefined;
                        if (label[p] == '0') {
                            leading_zeros = 1;
                            digits = 0;
                        } else {
                            leading_zeros = 0;
                            digits = 1;
                        }
                        while (true) {
                            p += 1;
                            if (p >= label.len) break;
                            if (label[p] == '0' and digits == 0) {
                                leading_zeros += 1;
                            } else if (std.ascii.isDigit(label[p])) {
                                digits += 1;
                            } else {
                                if (digits == 0) {
                                    digits += 1;
                                    leading_zeros -= 1;
                                }
                                break;
                            }
                        }
                        while (digits > 1) : (digits -= 1) try key.append(allocator, ':');
                        if (leading_zeros > 0) {
                            try zero_counts.append(allocator, @truncate(leading_zeros));
                            prev += leading_zeros;
                        }
                        try key.appendSlice(allocator, label[prev..p]);
                        prev = p;
                        p -= 1;
                    },
                    else => {},
                }
            }
            try key.appendSlice(allocator, label[prev..p]);
            try key.appendSlice(allocator, zero_counts.items);
            const content_type = if (db) |database| try allocator.dupe(u8, database.forFile(self.io, full)) else null;
            errdefer if (content_type) |value| allocator.free(value);
            const sort_key = try key.toOwnedSlice(allocator);
            errdefer allocator.free(sort_key);
            try self.entries.append(allocator, .{
                .name = item.name,
                .label = label,
                .content_type = content_type,
                .directory = stat.kind == .directory,
                .hidden = item.name[0] == '.' or listed(hidden_list orelse "", item.name),
                .size = stat.size,
                .modified = @intCast(@max(0, stat.mtime.toSeconds())),
                .sort_key = sort_key,
            });
        }
    }

    fn less(_: void, left: Entry, right: Entry) bool {
        if (left.directory != right.directory) return left.directory;
        if (left.sort_key.len > 0 and right.sort_key.len > 0) return std.mem.lessThan(u8, left.sort_key, right.sort_key);
        return std.ascii.lessThanIgnoreCase(left.name, right.name);
    }
};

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

test "directory scans sort digit runs by value" {
    const io = std.testing.io;
    var env: testing.Env = undefined;
    try env.init();
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "file10.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "file9.txt", .data = "" });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const scan = try std.testing.allocator.create(Scan);
    scan.* = .{ .allocator = std.testing.allocator, .io = io, .resources = &env.resources, .path = undefined, .dialog = undefined };
    scan.path = std.testing.allocator.dupe(u8, buffer[0..try tmp.dir.realPath(io, &buffer)]) catch |err| {
        std.testing.allocator.destroy(scan);
        return err;
    };
    defer scan.destroy();
    scan.work();
    try std.testing.expect(scan.failure == null);
    try std.testing.expectEqual(2, scan.entries.items.len);
    try std.testing.expectEqualStrings("file9.txt", scan.entries.items[0].name);
    try std.testing.expectEqualStrings("file10.txt", scan.entries.items[1].name);
}

test "file filters preserve directories and combine glob and MIME rules" {
    var env: testing.Env = undefined;
    try env.init();
    defer env.deinit();
    const expect = std.testing.expect;
    const db = env.resources.mimeDatabase();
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
    const replaced = try displayName(std.testing.allocator, "a\xffb");
    defer std.testing.allocator.free(replaced);
    try std.testing.expectEqualStrings("a\u{FFFD}b", replaced);
}

test "simple glob patterns match UTF-8 and wildcards" {
    const glob = struct {
        fn match(pattern: []const u8, name: []const u8) bool {
            return matches(.{ .name = name, .label = name, .content_type = null, .directory = false, .hidden = false }, &.{.{ .mime = false, .pattern = pattern }}, null);
        }
    }.match;
    try std.testing.expect(glob("*", "a.txt"));
    try std.testing.expect(glob("*.txt", "a.txt"));
    try std.testing.expect(!glob("*.TXT", "a.txt"));
    try std.testing.expect(glob("?.txt", "a.txt"));
    try std.testing.expect(!glob("?.txt", "ab.txt"));
    try std.testing.expect(glob("a*b*c", "aXbYc"));
    try std.testing.expect(glob("日*", "日本語.txt"));
    try std.testing.expect(glob("*語.txt", "日本語.txt"));
    try std.testing.expect(glob("[ab]*", "[ab]x"));
    try std.testing.expect(glob("", ""));
    try std.testing.expect(!glob("", "x"));
}
