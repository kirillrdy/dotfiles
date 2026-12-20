//! Content types from the shared-mime-info database, in Zig, with the
//! semantics GIO's xdgmime gives g_content_type_guess, g_content_type_is_a and
//! g_content_type_from_mime_type: weighted file name globs, magic sniffing,
//! aliases and the subclass hierarchy.
const std = @import("std");
const oom = @import("desktop-loop").oom;
const paths = @import("desktop-paths.zig");

pub const unknown = "application/octet-stream";
pub const empty = "application/x-zerosize";

pub const Database = struct {
    /// File contents the globs, aliases, subclasses and magic rules point into.
    files: std.ArrayList([]u8) = .empty,
    literals: std.ArrayList(Glob) = .empty,
    suffixes: std.ArrayList(Glob) = .empty,
    patterns: std.ArrayList(Glob) = .empty,
    aliases: std.StringHashMapUnmanaged([]const u8) = .empty,
    parents: std.StringHashMapUnmanaged(std.ArrayList([]const u8)) = .empty,
    magic: std.ArrayList(Match) = .empty,
    sniff_len: usize = 0,

    const Glob = struct { weight: u32, mime: []const u8, pattern: []const u8, case_sensitive: bool };
    const Match = struct { priority: u32, mime: []const u8, rules: []const Rule };
    const Rule = struct { indent: u32, start: usize, range: usize, value: []const u8, mask: ?[]const u8 };

    pub fn load(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, dirs: *const paths.Dirs) !Database {
        var self: Database = .{};
        errdefer self.deinit(gpa);
        var directories: std.ArrayList([]const u8) = .empty;
        defer {
            for (directories.items) |directory| gpa.free(directory);
            directories.deinit(gpa);
        }
        try paths.appendDataDirs(gpa, &directories, environ, dirs, "mime");
        for (directories.items) |directory| {
            if (self.read(gpa, io, directory, "globs2")) |data| try self.addGlobs(gpa, data);
            if (self.read(gpa, io, directory, "aliases")) |data| {
                var lines = std.mem.splitScalar(u8, data, '\n');
                while (lines.next()) |line| {
                    const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
                    const result = try self.aliases.getOrPut(gpa, line[0..space]);
                    if (!result.found_existing) result.value_ptr.* = line[space + 1 ..];
                }
            }
            if (self.read(gpa, io, directory, "subclasses")) |data| {
                var lines = std.mem.splitScalar(u8, data, '\n');
                while (lines.next()) |line| {
                    const space = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
                    const result = try self.parents.getOrPut(gpa, line[0..space]);
                    if (!result.found_existing) result.value_ptr.* = .empty;
                    try result.value_ptr.append(gpa, line[space + 1 ..]);
                }
            }
            if (self.read(gpa, io, directory, "magic")) |data| self.addMagic(gpa, data) catch {};
        }
        return self;
    }

    pub fn deinit(self: *Database, gpa: std.mem.Allocator) void {
        self.literals.deinit(gpa);
        self.suffixes.deinit(gpa);
        self.patterns.deinit(gpa);
        self.aliases.deinit(gpa);
        var parents = self.parents.valueIterator();
        while (parents.next()) |list| list.deinit(gpa);
        self.parents.deinit(gpa);
        for (self.magic.items) |match| gpa.free(match.rules);
        self.magic.deinit(gpa);
        for (self.files.items) |data| gpa.free(data);
        self.files.deinit(gpa);
    }

    /// Reads a database file and keeps it for the lifetime of the database.
    fn read(self: *Database, gpa: std.mem.Allocator, io: std.Io, directory: []const u8, name: []const u8) ?[]u8 {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ directory, name }) catch return null;
        self.files.ensureUnusedCapacity(gpa, 1) catch |err| oom(err);
        const data = paths.readFile(gpa, io, path, 64 << 20) catch return null;
        self.files.appendAssumeCapacity(data);
        return data;
    }

    fn addGlobs(self: *Database, gpa: std.mem.Allocator, data: []const u8) !void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |line| {
            if (line.len == 0 or line[0] == '#') continue;
            var fields = std.mem.splitScalar(u8, line, ':');
            const weight = std.fmt.parseInt(u32, fields.next() orelse continue, 10) catch continue;
            const mime = fields.next() orelse continue;
            const pattern = fields.next() orelse continue;
            const flags = fields.next() orelse "";
            if (std.mem.eql(u8, pattern, "__NOGLOBS__")) {
                inline for (.{ &self.literals, &self.suffixes, &self.patterns }) |list| {
                    var i: usize = 0;
                    while (i < list.items.len) if (std.mem.eql(u8, list.items[i].mime, mime)) {
                        _ = list.orderedRemove(i);
                    } else {
                        i += 1;
                    };
                }
                continue;
            }
            const glob: Glob = .{ .weight = weight, .mime = mime, .pattern = pattern, .case_sensitive = std.mem.indexOf(u8, flags, "cs") != null };
            const wild = std.mem.indexOfAny(u8, pattern, "*?[") != null;
            const list = if (!wild)
                &self.literals
            else if (pattern.len > 1 and pattern[0] == '*' and std.mem.indexOfAny(u8, pattern[1..], "*?[") == null)
                &self.suffixes
            else
                &self.patterns;
            for (list.items) |existing| {
                if (std.mem.eql(u8, existing.pattern, pattern) and std.mem.eql(u8, existing.mime, mime)) break;
            } else try list.append(gpa, glob);
        }
    }

    /// Byte-swaps word-sized values in place, so `data` must stay owned by the database.
    fn addMagic(self: *Database, gpa: std.mem.Allocator, data: []u8) !void {
        const header = "MIME-Magic\x00\n";
        if (!std.mem.startsWith(u8, data, header)) return error.InvalidMagic;
        var i: usize = header.len;
        while (i < data.len) {
            if (data[i] != '[') return error.InvalidMagic;
            const close = std.mem.indexOfScalarPos(u8, data, i, ']') orelse return error.InvalidMagic;
            const colon = std.mem.indexOfScalarPos(u8, data, i, ':') orelse return error.InvalidMagic;
            const priority = try std.fmt.parseInt(u32, data[i + 1 .. colon], 10);
            const mime = data[colon + 1 .. close];
            i = close + 2;
            var rules: std.ArrayList(Rule) = .empty;
            errdefer rules.deinit(gpa);
            while (i < data.len and data[i] != '[') {
                var rule: Rule = .{ .indent = 0, .start = 0, .range = 1, .value = "", .mask = null };
                if (data[i] != '>') {
                    const gt = std.mem.indexOfScalarPos(u8, data, i, '>') orelse return error.InvalidMagic;
                    rule.indent = try std.fmt.parseInt(u32, data[i..gt], 10);
                    i = gt;
                }
                const equals = std.mem.indexOfScalarPos(u8, data, i, '=') orelse return error.InvalidMagic;
                rule.start = try std.fmt.parseInt(usize, data[i + 1 .. equals], 10);
                i = equals + 1;
                if (i + 2 > data.len) return error.InvalidMagic;
                const len = std.mem.readInt(u16, data[i..][0..2], .big);
                i += 2;
                if (i + len > data.len) return error.InvalidMagic;
                const value = data[i .. i + len];
                rule.value = value;
                i += len;
                var mask: ?[]u8 = null;
                if (i < data.len and data[i] == '&') {
                    if (i + 1 + len > data.len) return error.InvalidMagic;
                    mask = data[i + 1 .. i + 1 + len];
                    rule.mask = mask;
                    i += 1 + len;
                }
                var word: usize = 1;
                if (i < data.len and data[i] == '~') {
                    const end = std.mem.indexOfAnyPos(u8, data, i + 1, "+\n") orelse return error.InvalidMagic;
                    word = try std.fmt.parseInt(usize, data[i + 1 .. end], 10);
                    i = end;
                }
                if (i < data.len and data[i] == '+') {
                    const end = std.mem.indexOfScalarPos(u8, data, i + 1, '\n') orelse return error.InvalidMagic;
                    rule.range = try std.fmt.parseInt(usize, data[i + 1 .. end], 10);
                    i = end;
                }
                if (i >= data.len or data[i] != '\n') return error.InvalidMagic;
                i += 1;
                if (word == 2 or word == 4) for ([_]?[]u8{ value, mask }) |bytes| if (bytes) |swapped| {
                    var k: usize = 0;
                    while (k + word <= swapped.len) : (k += word) std.mem.reverse(u8, swapped[k .. k + word]);
                };
                self.sniff_len = @max(self.sniff_len, rule.start + rule.range - 1 + rule.value.len);
                try rules.append(gpa, rule);
            }
            var at: usize = self.magic.items.len;
            for (self.magic.items, 0..) |existing, index| if (existing.priority < priority) {
                at = index;
                break;
            };
            try self.magic.ensureUnusedCapacity(gpa, 1);
            self.magic.insertAssumeCapacity(at, .{ .priority = priority, .mime = mime, .rules = try rules.toOwnedSlice(gpa) });
        }
    }

    pub fn unalias(self: *const Database, mime: []const u8) []const u8 {
        return self.aliases.get(mime) orelse mime;
    }

    pub fn isA(self: *const Database, mime: []const u8, base: []const u8) bool {
        return self.subclass(self.unalias(mime), self.unalias(base), 0);
    }

    fn subclass(self: *const Database, mime: []const u8, base: []const u8, depth: u32) bool {
        if (std.mem.eql(u8, mime, base)) return true;
        if (std.mem.endsWith(u8, base, "/*")) {
            const media = base[0 .. base.len - 1];
            if (std.mem.startsWith(u8, mime, media)) return true;
        }
        if (std.mem.eql(u8, base, "text/plain") and std.mem.startsWith(u8, mime, "text/")) return true;
        if (std.mem.eql(u8, base, unknown) and !std.mem.startsWith(u8, mime, "inode/")) return true;
        if (depth > 32) return false;
        const list = self.parents.get(mime) orelse return false;
        for (list.items) |parent| if (self.subclass(self.unalias(parent), base, depth + 1)) return true;
        return false;
    }

    pub fn ancestry(self: *const Database, allocator: std.mem.Allocator, mime: []const u8) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        errdefer list.deinit(allocator);
        try list.append(allocator, self.unalias(mime));
        var i: usize = 0;
        while (i < list.items.len) : (i += 1) {
            const parents = self.parents.get(list.items[i]) orelse continue;
            for (parents.items) |parent| {
                const value = self.unalias(parent);
                for (list.items) |existing| {
                    if (std.mem.eql(u8, existing, value)) break;
                } else try list.append(allocator, value);
            }
        }
        return list.toOwnedSlice(allocator);
    }

    fn fromName(self: *const Database, name: []const u8, out: *[10][]const u8) usize {
        var lower_buffer: [std.fs.max_name_bytes]u8 = undefined;
        if (name.len > lower_buffer.len) return 0;
        const lower = std.ascii.lowerString(&lower_buffer, name);
        for (self.literals.items) |glob| if (std.mem.eql(u8, glob.pattern, name)) {
            out[0] = glob.mime;
            return 1;
        };
        for (self.literals.items) |glob| if (!glob.case_sensitive and std.mem.eql(u8, glob.pattern, lower)) {
            out[0] = glob.mime;
            return 1;
        };
        var found: [10]Weighted = undefined;
        var count = self.suffixMatches(lower, false, &found, 0);
        if (count < 2) count = self.suffixMatches(name, true, &found, count);
        if (count < 2) for (self.patterns.items) |glob| {
            if (count == found.len) break;
            const pattern = glob.pattern;
            const fold = !glob.case_sensitive;
            var p: usize = 0;
            var n: usize = 0;
            var star_p: ?usize = null;
            var star_n: usize = 0;
            const mismatch = while (n < name.len) {
                if (p < pattern.len) switch (pattern[p]) {
                    '*' => {
                        star_p = p;
                        star_n = n;
                        p += 1;
                        continue;
                    },
                    '?' => {
                        p += 1;
                        n += 1;
                        continue;
                    },
                    '[' => if (std.mem.indexOfScalarPos(u8, pattern, p + 1, ']')) |close| {
                        var set = pattern[p + 1 .. close];
                        const negate = set.len > 0 and (set[0] == '!' or set[0] == '^');
                        if (negate) set = set[1..];
                        var hit = false;
                        var i: usize = 0;
                        while (i < set.len) : (i += 1) {
                            const low = set[i];
                            var high = low;
                            if (i + 2 < set.len and set[i + 1] == '-') {
                                high = set[i + 2];
                                i += 2;
                            }
                            const byte = name[n];
                            if ((byte >= low and byte <= high) or (fold and std.ascii.toLower(byte) >= std.ascii.toLower(low) and std.ascii.toLower(byte) <= std.ascii.toLower(high))) hit = true;
                        }
                        if (hit != negate) {
                            p = close + 1;
                            n += 1;
                            continue;
                        }
                    },
                    else => |byte| if (byte == name[n] or (fold and std.ascii.toLower(byte) == std.ascii.toLower(name[n]))) {
                        p += 1;
                        n += 1;
                        continue;
                    },
                };
                const star = star_p orelse break true;
                p = star + 1;
                star_n += 1;
                n = star_n;
            } else false;
            if (!mismatch) {
                while (p < pattern.len and pattern[p] == '*') p += 1;
                if (p == pattern.len) {
                    found[count] = .{ .mime = glob.mime, .weight = glob.weight };
                    count += 1;
                }
            }
        };
        var unique: usize = 0;
        outer: for (found[0..count]) |item| {
            for (found[0..unique]) |*kept| if (std.mem.eql(u8, kept.mime, item.mime)) {
                kept.weight = @max(kept.weight, item.weight);
                continue :outer;
            };
            found[unique] = item;
            unique += 1;
        }
        std.sort.insertion(Weighted, found[0..unique], {}, struct {
            fn heavier(_: void, left: Weighted, right: Weighted) bool {
                return left.weight > right.weight;
            }
        }.heavier);
        for (found[0..unique], 0..) |item, i| out[i] = item.mime;
        return unique;
    }

    const Weighted = struct { mime: []const u8, weight: u32 };

    fn suffixMatches(self: *const Database, name: []const u8, case_sensitive_check: bool, found: *[10]Weighted, start: usize) usize {
        var longest: usize = 0;
        for (self.suffixes.items) |glob| {
            if (!case_sensitive_check and glob.case_sensitive) continue;
            const suffix = glob.pattern[1..];
            if (suffix.len > name.len or suffix.len < longest) continue;
            if (!std.mem.eql(u8, name[name.len - suffix.len ..], suffix)) continue;
            longest = suffix.len;
        }
        if (longest == 0) return start;
        var count = start;
        for (self.suffixes.items) |glob| {
            if (count == found.len) break;
            if (!case_sensitive_check and glob.case_sensitive) continue;
            const suffix = glob.pattern[1..];
            if (suffix.len != longest or !std.mem.eql(u8, name[name.len - suffix.len ..], suffix)) continue;
            found[count] = .{ .mime = glob.mime, .weight = glob.weight };
            count += 1;
        }
        return count;
    }

    pub fn fromData(self: *const Database, data: []const u8) struct { mime: []const u8, priority: u32 } {
        if (data.len == 0) return .{ .mime = empty, .priority = 100 };
        for (self.magic.items) |match| if (level(match.rules, 0, data, 0)) return .{ .mime = match.mime, .priority = match.priority };
        return .{ .mime = unknown, .priority = 0 };
    }

    fn level(rules: []const Rule, start: usize, data: []const u8, indent: u32) bool {
        var i = start;
        while (i < rules.len and rules[i].indent == indent) {
            if (compare(rules[i], data)) {
                if (i + 1 >= rules.len or rules[i + 1].indent <= indent) return true;
                if (level(rules, i + 1, data, indent + 1)) return true;
            }
            i += 1;
            while (i < rules.len and rules[i].indent > indent) i += 1;
        }
        return false;
    }

    fn compare(rule: Rule, data: []const u8) bool {
        var offset = rule.start;
        while (offset < rule.start + rule.range) : (offset += 1) {
            if (offset + rule.value.len > data.len) return false;
            const window = data[offset..][0..rule.value.len];
            if (rule.mask) |mask| {
                for (window, rule.value, mask) |byte, want, bits| {
                    if (byte & bits != want & bits) break;
                } else return true;
            } else if (std.mem.eql(u8, window, rule.value)) return true;
        }
        return false;
    }

    pub fn guess(self: *const Database, name: ?[]const u8, data: ?[]const u8, uncertain: ?*bool) []const u8 {
        var names: [10][]const u8 = undefined;
        const count = if (name) |value| self.fromName(std.fs.path.basename(value), &names) else 0;
        if (uncertain) |flag| flag.* = false;
        if (count == 1) return names[0];
        var sniffed: []const u8 = unknown;
        var priority: u32 = 0;
        if (data) |bytes| {
            const result = self.fromData(bytes);
            sniffed = result.mime;
            priority = result.priority;
            if (std.mem.eql(u8, sniffed, unknown)) {
                // Text is valid UTF-8, allowing a sequence cut off by the sniff
                // limit, without control bytes other than whitespace and backspace.
                const valid_utf8 = std.unicode.utf8ValidateSlice(bytes);
                var valid_end = bytes.len;
                if (!valid_utf8) {
                    while (valid_end > 0 and valid_end + 4 > bytes.len and !std.unicode.utf8ValidateSlice(bytes[0..valid_end])) valid_end -= 1;
                }
                if (valid_utf8 or (valid_end + 4 > bytes.len and std.unicode.utf8ValidateSlice(bytes[0..valid_end]))) {
                    for (bytes) |byte| {
                        if (std.ascii.isControl(byte) and !std.ascii.isWhitespace(byte) and byte != 0x08) break;
                    } else sniffed = "text/plain";
                }
            }
            if (name != null and std.mem.eql(u8, sniffed, "application/x-desktop")) sniffed = "text/plain";
        }
        if (count == 0) {
            if (std.mem.eql(u8, sniffed, unknown)) if (uncertain) |flag| {
                flag.* = true;
            };
            return sniffed;
        }
        if (!std.mem.eql(u8, sniffed, unknown)) {
            if (priority >= 80) return sniffed;
            for (names[0..count]) |candidate| if (self.isA(candidate, sniffed)) return candidate;
        }
        if (uncertain) |flag| flag.* = true;
        return names[0];
    }

    pub fn forFile(self: *const Database, io: std.Io, path: []const u8) []const u8 {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch {
            const link_stat = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return unknown;
            if (link_stat.kind == .sym_link) return "inode/symlink";
            return unknown;
        };
        switch (stat.kind) {
            .directory => return "inode/directory",
            .character_device => return "inode/chardevice",
            .block_device => return "inode/blockdevice",
            .named_pipe => return "inode/fifo",
            .unix_domain_socket => return "inode/socket",
            else => {},
        }
        if (stat.size == 0) return empty;
        var uncertain = false;
        const by_name = self.guess(path, null, &uncertain);
        if (!uncertain) return by_name;
        var buffer: [4096]u8 = undefined;
        const limit = if (self.sniff_len == 0 or self.sniff_len > buffer.len) buffer.len else self.sniff_len;
        var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return by_name;
        defer file.close(io);
        var reader = file.readerStreaming(io, &.{});
        const data = buffer[0 .. reader.interface.readSliceShort(buffer[0..limit]) catch return by_name];
        return self.guess(path, data, null);
    }
};

test "globs, magic and subclasses" {
    var db: Database = .{};
    defer db.deinit(std.testing.allocator);
    try db.addGlobs(std.testing.allocator,
        \\50:application/x-compressed-tar:a*.tar.gz:cs
        \\50:text/x-makefile:[Mm]akefile:cs
        \\50:text/x-readme:README*
        \\50:text/x-csrc:?.c:cs
        \\50:text/x-x:x?:cs
        \\
    );
    try std.testing.expectEqual(5, db.patterns.items.len);
    try std.testing.expectEqualStrings("application/x-compressed-tar", db.guess("a.tar.gz", null, null));
    try std.testing.expectEqualStrings("text/x-makefile", db.guess("makefile", null, null));
    try std.testing.expectEqualStrings("text/x-readme", db.guess("readme.md", null, null));
    try std.testing.expectEqualStrings(unknown, db.guess("a.cc", null, null));
    try std.testing.expectEqualStrings(unknown, db.guess("x", null, null));
    try std.testing.expectEqualStrings("text/plain", db.guess(null, "plain\ttext\n", null));
    try std.testing.expectEqualStrings(unknown, db.guess(null, "bin\x00ary", null));
    const magic = try std.testing.allocator.dupe(u8, "MIME-Magic\x00\n[50:image/x-swapped]\n>0=\x00\x02\x01\x00~2\n");
    try db.files.append(std.testing.allocator, magic);
    try db.addMagic(std.testing.allocator, magic);
    try std.testing.expectEqualStrings("image/x-swapped", db.guess(null, "\x00\x01\x00", null));
}
