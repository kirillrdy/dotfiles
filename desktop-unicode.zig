//! Unicode text operations in Zig with GLib's semantics: case folding
//! (g_utf8_casefold), NFKC normalization (g_utf8_normalize with
//! G_NORMALIZE_ALL_COMPOSE), and collation as GLib performs it in the C locale
//! the desktop runs in (g_utf8_collate_key_for_filename).
//! Tables come from the Unicode Character Database at build time.
const std = @import("std");
const tables = @import("unicode-tables");

fn find(comptime T: type, items: []const T, cp: u21) ?T {
    var low: usize = 0;
    var high: usize = items.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (items[mid].cp == cp) return items[mid];
        if (items[mid].cp < cp) low = mid + 1 else high = mid;
    }
    return null;
}

pub fn toLower(cp: u21) u21 {
    return if (find(tables.Mapping, &tables.lower, cp)) |entry| entry.to else cp;
}

pub fn toUpper(cp: u21) u21 {
    return if (find(tables.Mapping, &tables.upper, cp)) |entry| entry.to else cp;
}

pub fn combiningClass(cp: u21) u8 {
    return if (find(tables.Class, &tables.classes, cp)) |entry| entry.class else 0;
}

fn rangeValue(ranges: []const tables.Range, cp: u21) ?u32 {
    var low: usize = 0;
    var high: usize = ranges.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (cp < ranges[mid].first) high = mid else if (cp > ranges[mid].last) low = mid + 1 else return ranges[mid].value;
    }
    return null;
}

/// The ISO 15924 script code as a big-endian tag, e.g. "Latn"; "Zzzz" when unassigned.
pub fn script(cp: u21) u32 {
    return rangeValue(&tables.scripts, cp) orelse std.mem.readInt(u32, "Zzzz", .big);
}

/// The general categories text shaping distinguishes.
pub const Category = enum(u32) { other, nonspacing_mark, spacing_mark, enclosing_mark, format, space };

pub fn category(cp: u21) Category {
    return @fromBackingInt(@intCast(rangeValue(&tables.categories, cp) orelse 0));
}

pub fn isMark(cp: u21) bool {
    return switch (category(cp)) {
        .nonspacing_mark, .spacing_mark, .enclosing_mark => true,
        else => false,
    };
}

pub fn isDefaultIgnorable(cp: u21) bool {
    return rangeValue(&tables.ignorables, cp) != null;
}

/// The Bidi_Mirroring_Glyph of a character, if it has one.
pub fn mirror(cp: u21) ?u21 {
    return if (find(tables.Mapping, &tables.mirrors, cp)) |entry| entry.to else null;
}

/// The canonical decomposition of a character into two parts (or one), unless it has none.
pub fn decomposeCanonical(cp: u21) ?[]const u21 {
    if (cp >= hangul.s_base and cp < hangul.s_base + hangul.s_count) return null;
    const entry = find(tables.Expansion, &tables.decompositions, cp) orelse return null;
    if (entry.compat) return null;
    return tables.data[entry.start..][0..entry.len];
}

pub const composePair = compose;

/// Decodes UTF-8, replacing invalid sequences with U+FFFD.
fn decode(allocator: std.mem.Allocator, text: []const u8) ![]u21 {
    var out: std.ArrayList(u21) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const length = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        if (length > 0 and i + length <= text.len) {
            if (std.unicode.utf8Decode(text[i .. i + length])) |cp| {
                try out.append(allocator, cp);
                i += length;
                continue;
            } else |_| {}
        }
        try out.append(allocator, 0xFFFD);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

fn encode(allocator: std.mem.Allocator, chars: []const u21) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (chars) |cp| {
        var buffer: [4]u8 = undefined;
        const length = std.unicode.utf8Encode(cp, &buffer) catch {
            try out.appendSlice(allocator, "\u{FFFD}");
            continue;
        };
        try out.appendSlice(allocator, buffer[0..length]);
    }
    return out.toOwnedSlice(allocator);
}

/// Full case folding for caseless matching, as g_utf8_casefold.
pub fn casefold(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const chars = try decode(arena.allocator(), text);
    var out: std.ArrayList(u21) = .empty;
    for (chars) |cp| {
        if (find(tables.Expansion, &tables.folds, cp)) |fold| {
            try out.appendSlice(arena.allocator(), tables.data[fold.start..][0..fold.len]);
        } else try out.append(arena.allocator(), toLower(cp));
    }
    return encode(allocator, out.items);
}

const hangul = struct {
    const s_base = 0xAC00;
    const l_base = 0x1100;
    const v_base = 0x1161;
    const t_base = 0x11A7;
    const l_count = 19;
    const v_count = 21;
    const t_count = 28;
    const n_count = v_count * t_count;
    const s_count = l_count * n_count;
};

fn decomposeInto(allocator: std.mem.Allocator, out: *std.ArrayList(u21), cp: u21, compat: bool) !void {
    if (cp >= hangul.s_base and cp < hangul.s_base + hangul.s_count) {
        const index = cp - hangul.s_base;
        try out.append(allocator, hangul.l_base + index / hangul.n_count);
        try out.append(allocator, hangul.v_base + (index % hangul.n_count) / hangul.t_count);
        const t = index % hangul.t_count;
        if (t != 0) try out.append(allocator, hangul.t_base + t);
        return;
    }
    if (find(tables.Expansion, &tables.decompositions, cp)) |entry| if (compat or !entry.compat) {
        for (tables.data[entry.start..][0..entry.len]) |part| try decomposeInto(allocator, out, part, compat);
        return;
    };
    try out.append(allocator, cp);
}

/// Stable reordering of combining marks by class, as the canonical ordering algorithm.
fn canonicalOrder(chars: []u21) void {
    var i: usize = 0;
    while (i < chars.len) {
        if (combiningClass(chars[i]) == 0) {
            i += 1;
            continue;
        }
        var end = i;
        while (end < chars.len and combiningClass(chars[end]) != 0) end += 1;
        std.sort.insertion(u21, chars[i..end], {}, struct {
            fn less(_: void, x: u21, y: u21) bool {
                return combiningClass(x) < combiningClass(y);
            }
        }.less);
        i = end;
    }
}

fn compose(first: u21, second: u21) ?u21 {
    // Hangul LV and LVT syllables compose algorithmically.
    if (first >= hangul.l_base and first < hangul.l_base + hangul.l_count and second >= hangul.v_base and second < hangul.v_base + hangul.v_count)
        return hangul.s_base + ((first - hangul.l_base) * hangul.v_count + (second - hangul.v_base)) * hangul.t_count;
    if (first >= hangul.s_base and first < hangul.s_base + hangul.s_count and (first - hangul.s_base) % hangul.t_count == 0 and second > hangul.t_base and second < hangul.t_base + hangul.t_count)
        return first + (second - hangul.t_base);
    var low: usize = 0;
    var high: usize = tables.compositions.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const entry = tables.compositions[mid];
        if (entry.first == first and entry.second == second) return entry.composed;
        if (entry.first < first or (entry.first == first and entry.second < second)) low = mid + 1 else high = mid;
    }
    return null;
}

/// NFKC, as g_utf8_normalize with G_NORMALIZE_ALL_COMPOSE.
pub fn normalize(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    return encode(allocator, try nfkc(arena.allocator(), try decode(arena.allocator(), text)));
}

fn nfkc(allocator: std.mem.Allocator, chars: []const u21) ![]u21 {
    var decomposed: std.ArrayList(u21) = .empty;
    for (chars) |cp| try decomposeInto(allocator, &decomposed, cp, true);
    const buffer = decomposed.items;
    canonicalOrder(buffer);
    // GLib's composition: a character joins the last starter unless a mark
    // of the same or higher class lies between them.
    var n = buffer.len;
    var last_start: usize = 0;
    var last_class: u8 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const class = combiningClass(buffer[i]);
        if (i > 0 and (last_class == 0 or last_class < class)) if (compose(buffer[last_start], buffer[i])) |composed| {
            buffer[last_start] = composed;
            std.mem.copyForwards(u21, buffer[i .. n - 1], buffer[i + 1 .. n]);
            n -= 1;
            i -= 1;
            last_class = if (i == last_start) 0 else combiningClass(buffer[i]);
            continue;
        };
        if (class == 0) last_start = i;
        last_class = class;
    }
    return buffer[0..n];
}

/// Whether `needle` occurs in `haystack` ignoring case, comparing their case foldings.
/// `a` holds the foldings while comparing.
pub fn containsCaseless(allocator: std.mem.Allocator, haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    const folded_haystack = casefold(allocator, haystack) catch return false;
    defer allocator.free(folded_haystack);
    const folded_needle = casefold(allocator, needle) catch return false;
    defer allocator.free(folded_needle);
    return std.mem.indexOf(u8, folded_haystack, folded_needle) != null;
}

/// g_utf8_collate_key_for_filename: dots sort first and digit runs sort by
/// value, so "file10" follows "file9"; leading zeros break ties at the end.
pub fn collateKeyForFilename(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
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
                if (prev != p) try appendKey(allocator, &result, text[prev..p]);
                try result.appendSlice(allocator, sentinel ++ "\x01");
                prev = p + 1;
            },
            '0'...'9' => {
                if (prev != p) try appendKey(allocator, &result, text[prev..p]);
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
                        // An all-zero run counts as one digit plus leading zeros.
                        if (digits == 0) {
                            digits += 1;
                            leading_zeros -= 1;
                        }
                        break;
                    }
                }
                while (digits > 1) : (digits -= 1) try result.append(allocator, ':');
                // The count of leading zeros breaks ties after everything else.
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
    if (prev != p) try appendKey(allocator, &result, text[prev..p]);
    try result.appendSlice(allocator, append.items);
    return result.toOwnedSlice(allocator);
}

fn appendKey(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    const key = try normalize(allocator, text);
    defer allocator.free(key);
    try out.appendSlice(allocator, key);
}

test "case folding, NFKC normalization, and natural filename collation" {
    const allocator = std.testing.allocator;
    const folded = try casefold(allocator, "Straße");
    defer allocator.free(folded);
    try std.testing.expectEqualStrings("strasse", folded);
    const composed = try normalize(allocator, "Cafe\u{301}");
    defer allocator.free(composed);
    try std.testing.expectEqualStrings("Café", composed);
    const compat = try normalize(allocator, "ﬁle １２３");
    defer allocator.free(compat);
    try std.testing.expectEqualStrings("file 123", compat);
    const key9 = try collateKeyForFilename(allocator, "file9.txt");
    defer allocator.free(key9);
    const key10 = try collateKeyForFilename(allocator, "file10.txt");
    defer allocator.free(key10);
    try std.testing.expect(std.mem.order(u8, key9, key10) == .lt);
}
