//! OpenType shaping for the desktop's own English text, left to right with the
//! Latin script. Characters map through cmap; GSUB applies the ligature and
//! contextual alternate features (rlig, liga, clig, calt) with single,
//! ligature and contextual lookups; glyphs advance by hmtx with HVAR deltas;
//! GPOS pair kerning (kern) adjusts them, including variation-store deltas
//! for variable fonts; MVAR adjusts line metrics. Marks, cursive attachment,
//! feature variations and right-to-left text are not handled.
const std = @import("std");
const opentype = @import("desktop-opentype.zig");

const Bytes = opentype.Bytes;
const Error = opentype.Error;
const tag = opentype.tag;

pub const Glyph = struct {
    id: u32,
    cluster: u32,
    x_advance: i32 = 0,
    x_offset: i32 = 0,
    y_offset: i32 = 0,
};

pub const Face = struct {
    allocator: std.mem.Allocator,
    font: *const opentype.Font,
    hmtx: ?Bytes = null,
    metrics_count: u16 = 0,
    hhea: ?Bytes = null,
    os2: ?Bytes = null,
    hvar: ?Bytes = null,
    mvar: ?Bytes = null,
    /// GDEF's item variation store, which GPOS device offsets index into.
    variations: ?Bytes = null,
    gsub: ?Layout = null,
    gpos: ?Layout = null,
    plan: ?Plan = null,

    pub fn init(allocator: std.mem.Allocator, font: *const opentype.Font) Face {
        var self: Face = .{ .allocator = allocator, .font = font };
        self.hhea = font.findTable(tag("hhea"));
        self.hmtx = font.findTable(tag("hmtx"));
        if (self.hhea) |hhea| self.metrics_count = hhea.u16At(34) catch 0;
        self.os2 = font.findTable(tag("OS/2"));
        self.hvar = font.findTable(tag("HVAR"));
        self.mvar = font.findTable(tag("MVAR"));
        if (font.findTable(tag("GDEF"))) |gdef| if ((gdef.u16At(2) catch 0) >= 3) {
            const store = gdef.u32At(14) catch 0;
            if (store != 0) self.variations = gdef.from(store) catch null;
        };
        self.gsub = Layout.init(font.findTable(tag("GSUB")));
        self.gpos = Layout.init(font.findTable(tag("GPOS")));
        return self;
    }

    pub fn deinit(self: *Face) void {
        if (self.plan) |plan| plan.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn extents(self: *const Face, coords: []const f32, scale: f64) [2]i32 {
        const upem: f64 = @floatFromInt(self.font.units_per_em);
        var result: [2]i32 = .{ 0, 0 };
        for ([_]u32{ tag("hasc"), tag("hdsc") }, 0..) |metric, i| {
            var value: ?f32 = null;
            if (self.os2) |os2| if ((os2.u16At(62) catch 0) & 0x80 != 0) {
                if (os2.i16At(68 + 2 * i) catch null) |typo| value = @floatFromInt(typo);
            };
            if (value == null) if (self.hhea) |hhea| {
                value = @floatFromInt(hhea.i16At(4 + 2 * i) catch 0);
            };
            var v = value orelse continue;
            v += self.metricDelta(metric, coords);
            v = if (i == 0) @abs(v) else -@abs(v);
            result[i] = @intFromFloat(std.math.clamp(@round(v * scale / upem), -1e9, 1e9));
        }
        return result;
    }

    fn metricDelta(self: *const Face, metric: u32, coords: []const f32) f32 {
        const mvar = self.mvar orelse return 0;
        if (!nonzero(coords)) return 0;
        const record_size = mvar.u16At(6) catch return 0;
        const count = mvar.u16At(8) catch return 0;
        const store_offset = mvar.u16At(10) catch return 0;
        if (store_offset == 0 or record_size < 8) return 0;
        const store = mvar.from(store_offset) catch return 0;
        for (0..count) |i| {
            const at = 12 + @as(usize, record_size) * i;
            if ((mvar.u32At(at) catch return 0) != metric) continue;
            return varDelta(store, mvar.u16At(at + 4) catch return 0, mvar.u16At(at + 6) catch return 0, coords);
        }
        return 0;
    }

    fn advance(self: *const Face, glyph: u32, coords: []const f32) f32 {
        const hmtx = self.hmtx orelse return 0;
        if (self.metrics_count == 0) return 0;
        const index = @min(glyph, self.metrics_count - 1);
        var value: f32 = @floatFromInt(hmtx.u16At(4 * @as(usize, index)) catch 0);
        if (self.hvar) |hvar| if (nonzero(coords)) {
            value += @round(hvarDelta(hvar, glyph, coords) catch 0);
        };
        return std.math.clamp(value, 0, 65535);
    }

    fn planned(self: *Face) !*const Plan {
        if (self.plan == null) self.plan = try Plan.init(self);
        return &self.plan.?;
    }
};

fn nonzero(coords: []const f32) bool {
    for (coords) |c| if (c != 0) return true;
    return false;
}

fn hvarDelta(hvar: Bytes, glyph: u32, coords: []const f32) Error!f32 {
    const store = try hvar.from(try hvar.u32At(4));
    const map_offset = try hvar.u32At(8);
    var outer: u32 = 0;
    var inner: u32 = glyph;
    if (map_offset != 0) {
        const map = try hvar.from(map_offset);
        const format = try map.u8At(0);
        const entry = try map.u8At(1);
        const count: u32 = if (format == 0) try map.u16At(2) else try map.u32At(2);
        if (count == 0) return 0;
        const data: usize = if (format == 0) 4 else 6;
        const size: usize = ((entry >> 4) & 3) + 1;
        const inner_bits: u5 = @intCast((entry & 0x0f) + 1);
        const at = data + size * @min(glyph, count - 1);
        var value: u32 = 0;
        for (0..size) |k| value = (value << 8) | try map.u8At(at + k);
        outer = value >> inner_bits;
        inner = value & ((@as(u32, 1) << inner_bits) - 1);
    }
    return varDelta(store, std.math.cast(u16, outer) orelse return 0, std.math.cast(u16, inner) orelse return 0, coords);
}

fn varDelta(store: Bytes, outer: u16, inner: u16, coords: []const f32) f32 {
    return varDeltaChecked(store, outer, inner, coords) catch 0;
}

fn varDeltaChecked(store: Bytes, outer: u16, inner: u16, coords: []const f32) Error!f32 {
    if (outer == 0xffff and inner == 0xffff) return 0;
    const regions = try store.from(try store.u32At(2));
    if (outer >= try store.u16At(6)) return 0;
    const data = try store.from(try store.u32At(8 + 4 * @as(usize, outer)));
    const item_count = try data.u16At(0);
    const word_field = try data.u16At(2);
    const long = word_field & 0x8000 != 0;
    const words: usize = word_field & 0x7fff;
    const region_count: usize = try data.u16At(4);
    if (inner >= item_count or words > region_count) return 0;
    const row_size = if (long) words * 4 + (region_count - words) * 2 else words * 2 + (region_count - words);
    const row = 6 + 2 * region_count + @as(usize, inner) * row_size;
    const axis_count: usize = try regions.u16At(0);
    const list_count = try regions.u16At(2);
    var sum: f32 = 0;
    var at = row;
    for (0..region_count) |r| {
        var delta: f32 = undefined;
        if (r < words) {
            delta = if (long) @floatFromInt(@as(i32, @bitCast(try data.u32At(at)))) else @floatFromInt(try data.i16At(at));
            at += if (long) 4 else 2;
        } else {
            delta = if (long) @floatFromInt(try data.i16At(at)) else @floatFromInt(@as(i8, @bitCast(try data.u8At(at))));
            at += if (long) 2 else 1;
        }
        const region = try data.u16At(6 + 2 * r);
        if (region >= list_count) return error.InvalidFont;
        var scalar: f32 = 1;
        for (0..axis_count) |axis| {
            const base = 4 + (@as(usize, region) * axis_count + axis) * 6;
            const start = try regions.f2dot14(base);
            const peak = try regions.f2dot14(base + 2);
            const end = try regions.f2dot14(base + 4);
            const c = if (axis < coords.len) coords[axis] else 0;
            if (start > peak or peak > end) continue;
            if (start < 0 and end > 0 and peak != 0) continue;
            if (peak == 0 or c == peak) continue;
            if (c <= start or end <= c) {
                scalar = 0;
                break;
            }
            scalar *= if (c < peak) (c - start) / (peak - start) else (end - c) / (end - peak);
        }
        sum += scalar * delta;
    }
    return sum;
}

fn coverage(table: Bytes, glyph: u32) ?u16 {
    return coverageChecked(table, glyph) catch null;
}

fn coverageChecked(table: Bytes, glyph: u32) Error!?u16 {
    const format = try table.u16At(0);
    const count = try table.u16At(2);
    var low: usize = 0;
    var high: usize = count;
    switch (format) {
        1 => while (low < high) {
            const mid = low + (high - low) / 2;
            const value = try table.u16At(4 + 2 * mid);
            if (value == glyph) return @intCast(mid);
            if (value < glyph) low = mid + 1 else high = mid;
        },
        2 => while (low < high) {
            const mid = low + (high - low) / 2;
            const at = 4 + 6 * mid;
            const start = try table.u16At(at);
            const end = try table.u16At(at + 2);
            if (glyph < start) high = mid else if (glyph > end) low = mid + 1 else return std.math.cast(u16, @as(u32, try table.u16At(at + 4)) + glyph - start);
        },
        else => {},
    }
    return null;
}

fn classOf(table: Bytes, glyph: u32) u16 {
    return classChecked(table, glyph) catch 0;
}

fn classChecked(table: Bytes, glyph: u32) Error!u16 {
    switch (try table.u16At(0)) {
        1 => {
            const start = try table.u16At(2);
            const count = try table.u16At(4);
            if (glyph < start or glyph - start >= count) return 0;
            return table.u16At(6 + 2 * (glyph - start));
        },
        2 => {
            var low: usize = 0;
            var high: usize = try table.u16At(2);
            while (low < high) {
                const mid = low + (high - low) / 2;
                const at = 4 + 6 * mid;
                const start = try table.u16At(at);
                const end = try table.u16At(at + 2);
                if (glyph < start) high = mid else if (glyph > end) low = mid + 1 else return table.u16At(at + 4);
            }
            return 0;
        },
        else => return 0,
    }
}

fn offset16(table: Bytes, at: usize) ?Bytes {
    const value = table.u16At(at) catch return null;
    if (value == 0) return null;
    return table.from(value) catch null;
}

const Layout = struct {
    scripts: Bytes,
    features: Bytes,
    lookups: Bytes,

    fn init(table: ?Bytes) ?Layout {
        const t = table orelse return null;
        if ((t.u16At(0) catch return null) != 1) return null;
        return .{
            .scripts = offset16(t, 4) orelse return null,
            .features = offset16(t, 6) orelse return null,
            .lookups = offset16(t, 8) orelse return null,
        };
    }

    /// The default language system of the Latin script, or of the font's
    /// default script.
    fn langSys(self: Layout) ?Bytes {
        const count = self.scripts.u16At(0) catch return null;
        for ([_]u32{ tag("latn"), tag("DFLT"), tag("dflt") }) |candidate| {
            for (0..count) |i| {
                if ((self.scripts.u32At(2 + 6 * i) catch return null) != candidate) continue;
                const script = offset16(self.scripts, 2 + 6 * i + 4) orelse return null;
                return offset16(script, 0);
            }
        }
        return null;
    }

    fn featureTag(self: Layout, index: u16) u32 {
        return self.features.u32At(2 + 6 * @as(usize, index)) catch 0;
    }

    fn feature(self: Layout, index: u16) ?Bytes {
        if (index >= (self.features.u16At(0) catch return null)) return null;
        return offset16(self.features, 2 + 6 * @as(usize, index) + 4);
    }

    fn lookup(self: Layout, index: u16) ?Bytes {
        if (index >= (self.lookups.u16At(0) catch return null)) return null;
        return offset16(self.lookups, 2 + 2 * @as(usize, index));
    }

    /// The lookups of the required feature and of `features`, in lookup order.
    fn collect(self: Layout, allocator: std.mem.Allocator, features: []const *const [4]u8) ![]u16 {
        var indices: std.ArrayList(u16) = .empty;
        defer indices.deinit(allocator);
        const lang = self.langSys() orelse return allocator.alloc(u16, 0);
        const required = lang.u16At(2) catch 0xffff;
        if (required != 0xffff) try self.appendFeature(allocator, &indices, required);
        const count = lang.u16At(4) catch 0;
        for (0..count) |i| {
            const index = lang.u16At(6 + 2 * i) catch break;
            for (features) |name| if (self.featureTag(index) == tag(name)) {
                try self.appendFeature(allocator, &indices, index);
                break;
            };
        }
        std.mem.sort(u16, indices.items, {}, std.sort.asc(u16));
        var unique: usize = 0;
        for (indices.items) |index| {
            if (unique > 0 and indices.items[unique - 1] == index) continue;
            indices.items[unique] = index;
            unique += 1;
        }
        return allocator.dupe(u16, indices.items[0..unique]);
    }

    fn appendFeature(self: Layout, allocator: std.mem.Allocator, indices: *std.ArrayList(u16), index: u16) !void {
        const table = self.feature(index) orelse return;
        const count = table.u16At(2) catch return;
        for (0..count) |k| try indices.append(allocator, table.u16At(4 + 2 * k) catch return);
    }
};

const Plan = struct {
    gsub: []u16 = &.{},
    gpos: []u16 = &.{},

    fn init(face: *const Face) !Plan {
        var self: Plan = .{};
        if (face.gsub) |layout| self.gsub = try layout.collect(face.allocator, &.{ "rlig", "liga", "clig", "calt" });
        errdefer face.allocator.free(self.gsub);
        if (face.gpos) |layout| self.gpos = try layout.collect(face.allocator, &.{"kern"});
        return self;
    }

    fn deinit(self: Plan, allocator: std.mem.Allocator) void {
        allocator.free(self.gsub);
        allocator.free(self.gpos);
    }
};

const Space = enum(u8) { none, em, em_2, em_3, em_4, em_5, em_6, em_16, em_4_18, figure, punctuation, narrow, space };

const Info = struct {
    glyph: u32 = 0,
    cp: u21 = 0,
    cluster: u32 = 0,
    ignorable: bool = false,
    substituted: bool = false,
    space: Space = .none,
    x_advance: i32 = 0,
    x_offset: i32 = 0,
    y_offset: i32 = 0,

    fn ignored(self: Info) bool {
        return self.ignorable and !self.substituted;
    }
};

const max_context = 64;
const max_nesting = 6;

const Shaper = struct {
    allocator: std.mem.Allocator,
    face: *const Face,
    coords: []const f32,
    mult: i64,
    multf: f32,
    buffer: std.ArrayList(Info) = .empty,
    layout: Layout = undefined,
    nesting: u8 = 0,

    fn em(self: *const Shaper, value: i32) i32 {
        return @intCast((@as(i64, value) * self.mult + 32768) >> 16);
    }

    fn nominal(self: *const Shaper, cp: u21) u32 {
        return self.face.font.glyphIndex(cp);
    }

    /// The next glyph after `from` that lookups see: ignorable characters
    /// are skipped.
    fn next(self: *Shaper, from: usize) ?usize {
        var j = from + 1;
        while (j < self.buffer.items.len) : (j += 1) if (!self.buffer.items[j].ignored()) return j;
        return null;
    }

    fn step(self: *Shaper, from: usize, forward: bool, seq: Sequence, k: usize) ?usize {
        var j = from;
        while (true) {
            if (forward) {
                j += 1;
                if (j >= self.buffer.items.len) return null;
            } else {
                if (j == 0) return null;
                j -= 1;
            }
            const item = self.buffer.items[j];
            if (seq.matches(k, item.glyph)) return j;
            if (!item.ignored()) return null;
        }
    }

    fn matchInput(self: *Shaper, i: usize, rest: Sequence, count: usize, positions: *[max_context]usize) bool {
        if (count == 0 or count > max_context) return false;
        positions[0] = i;
        var p = i;
        for (1..count) |k| {
            p = self.step(p, true, rest, k - 1) orelse return false;
            positions[k] = p;
        }
        return true;
    }

    fn matchBacktrack(self: *Shaper, i: usize, seq: Sequence, count: usize) bool {
        var p = i;
        for (0..count) |k| p = self.step(p, false, seq, k) orelse return false;
        return true;
    }

    fn matchLookahead(self: *Shaper, last: usize, seq: Sequence, count: usize) bool {
        var p = last;
        for (0..count) |k| p = self.step(p, true, seq, k) orelse return false;
        return true;
    }

    fn applyLookups(self: *Shaper, layout: Layout, indices: []const u16, gpos: bool) void {
        self.layout = layout;
        for (indices) |index| {
            const lookup = layout.lookup(index) orelse continue;
            var budget = 64 * self.buffer.items.len + 1024;
            var i: usize = 0;
            while (i < self.buffer.items.len) {
                if (self.applyAt(lookup, i, gpos)) |resume_at| {
                    budget -|= 1;
                    if (budget == 0) break;
                    i = resume_at;
                    continue;
                }
                i += 1;
            }
        }
    }

    fn applyAt(self: *Shaper, lookup: Bytes, i: usize, gpos: bool) ?usize {
        const kind = lookup.u16At(0) catch return null;
        const count = lookup.u16At(4) catch return null;
        for (0..count) |k| {
            const sub = offset16(lookup, 6 + 2 * k) orelse continue;
            const result = (if (gpos) self.position(kind, sub, i) else self.substitute(kind, sub, i)) catch null;
            if (result) |value| return value;
        }
        return null;
    }

    fn applyNested(self: *Shaper, index: u16, i: usize) bool {
        if (self.nesting >= max_nesting) return false;
        const lookup = self.layout.lookup(index) orelse return false;
        self.nesting += 1;
        defer self.nesting -= 1;
        return self.applyAt(lookup, i, false) != null;
    }

    fn setGlyph(item: *Info, glyph: u32) void {
        item.glyph = glyph;
        item.substituted = true;
    }

    fn substitute(self: *Shaper, kind: u16, sub: Bytes, i: usize) Error!?usize {
        const glyph = self.buffer.items[i].glyph;
        switch (kind) {
            1 => {
                const index = coverage(offset16(sub, 2) orelse return null, glyph) orelse return null;
                const replacement: u32 = switch (try sub.u16At(0)) {
                    1 => @as(u16, @truncate(glyph +% @as(u32, @bitCast(@as(i32, try sub.i16At(4)))))),
                    2 => blk: {
                        if (index >= try sub.u16At(4)) return null;
                        break :blk try sub.u16At(6 + 2 * @as(usize, index));
                    },
                    else => return null,
                };
                setGlyph(&self.buffer.items[i], replacement);
                return i + 1;
            },
            4 => {
                if (try sub.u16At(0) != 1) return null;
                const index = coverage(offset16(sub, 2) orelse return null, glyph) orelse return null;
                if (index >= try sub.u16At(4)) return null;
                const set = offset16(sub, 6 + 2 * @as(usize, index)) orelse return null;
                const count = try set.u16At(0);
                for (0..count) |k| {
                    const ligature = offset16(set, 2 + 2 * k) orelse continue;
                    const components = try ligature.u16At(2);
                    if (components == 0) continue;
                    var positions: [max_context]usize = undefined;
                    const rest: Sequence = .{ .kind = .glyphs, .data = try ligature.from(4) };
                    if (!self.matchInput(i, rest, components, &positions)) continue;
                    self.ligate(positions[0..components], try ligature.u16At(0));
                    return i + 1;
                }
                return null;
            },
            5, 6 => return self.contextual(kind == 6, sub, i),
            7 => {
                if (try sub.u16At(0) != 1) return null;
                const inner = try sub.u16At(2);
                if (inner == 7) return null;
                return self.substitute(inner, try sub.from(try sub.u32At(4)), i);
            },
            else => return null,
        }
    }

    fn ligate(self: *Shaper, positions: []const usize, glyph: u32) void {
        const items = self.buffer.items;
        const first = positions[0];
        if (positions.len > 1) self.mergeClusters(first, positions[positions.len - 1] + 1);
        setGlyph(&items[first], glyph);
        var k = positions.len;
        while (k > 1) {
            k -= 1;
            _ = self.buffer.orderedRemove(positions[k]);
        }
    }

    fn mergeClusters(self: *Shaper, start_in: usize, end_in: usize) void {
        const items = self.buffer.items;
        var start = start_in;
        var end = end_in;
        var cluster = items[start].cluster;
        for (items[start..end]) |item| cluster = @min(cluster, item.cluster);
        while (end < items.len and items[end - 1].cluster == items[end].cluster) end += 1;
        while (start > 0 and items[start - 1].cluster == items[start].cluster) start -= 1;
        for (items[start..end]) |*item| item.cluster = cluster;
    }

    fn contextual(self: *Shaper, chained: bool, sub: Bytes, i: usize) Error!?usize {
        const glyph = self.buffer.items[i].glyph;
        const format = try sub.u16At(0);
        var positions: [max_context]usize = undefined;
        switch (format) {
            1, 2 => {
                const index = coverage(offset16(sub, 2) orelse return null, glyph) orelse return null;
                var backtrack_classes: ?Bytes = null;
                var input_classes: ?Bytes = null;
                var lookahead_classes: ?Bytes = null;
                var set_index: usize = index;
                var sets_at: usize = 4;
                if (format == 2) {
                    if (chained) {
                        backtrack_classes = offset16(sub, 4);
                        input_classes = offset16(sub, 6);
                        lookahead_classes = offset16(sub, 8);
                        sets_at = 10;
                    } else {
                        input_classes = offset16(sub, 4);
                        sets_at = 6;
                    }
                    set_index = classOf(input_classes orelse return null, glyph);
                }
                if (set_index >= try sub.u16At(sets_at)) return null;
                const set = offset16(sub, sets_at + 2 + 2 * set_index) orelse return null;
                const kind: Sequence.Kind = if (format == 2) .classes else .glyphs;
                const rules = try set.u16At(0);
                for (0..rules) |r| {
                    const rule = offset16(set, 2 + 2 * r) orelse continue;
                    var at: usize = 0;
                    var backtrack: usize = 0;
                    var backtrack_data: Bytes = rule;
                    if (chained) {
                        backtrack = try rule.u16At(0);
                        backtrack_data = try rule.from(2);
                        at = 2 + 2 * backtrack;
                    }
                    const input = try rule.u16At(at);
                    if (input == 0) continue;
                    var lookahead: usize = 0;
                    var lookahead_data: Bytes = rule;
                    var records_count: usize = undefined;
                    var records: Bytes = undefined;
                    if (chained) {
                        const lookahead_at = at + 2 + 2 * (@as(usize, input) - 1);
                        lookahead = try rule.u16At(lookahead_at);
                        lookahead_data = try rule.from(lookahead_at + 2);
                        const records_at = lookahead_at + 2 + 2 * lookahead;
                        records_count = try rule.u16At(records_at);
                        records = try rule.from(records_at + 2);
                    } else {
                        records_count = try rule.u16At(at + 2);
                        records = try rule.from(at + 4 + 2 * (@as(usize, input) - 1));
                    }
                    const input_data = try rule.from(at + if (chained) @as(usize, 2) else 4);
                    if (!self.matchInput(i, .{ .kind = kind, .data = input_data, .classes = input_classes }, input, &positions)) continue;
                    if (!self.matchBacktrack(i, .{ .kind = kind, .data = backtrack_data, .classes = backtrack_classes }, backtrack)) continue;
                    if (!self.matchLookahead(positions[input - 1], .{ .kind = kind, .data = lookahead_data, .classes = lookahead_classes }, lookahead)) continue;
                    return self.applyRecords(&positions, input, records, records_count);
                }
                return null;
            },
            3 => {
                if (!chained) {
                    const input = try sub.u16At(2);
                    const records_count = try sub.u16At(4);
                    if (input == 0) return null;
                    if (coverage(offset16(sub, 6) orelse return null, glyph) == null) return null;
                    if (!self.matchInput(i, .{ .kind = .coverages, .data = try sub.from(8), .base = sub }, input, &positions)) return null;
                    return self.applyRecords(&positions, input, try sub.from(6 + 2 * @as(usize, input)), records_count);
                }
                const backtrack = try sub.u16At(2);
                const input_at = 4 + 2 * @as(usize, backtrack);
                const input = try sub.u16At(input_at);
                if (input == 0) return null;
                const lookahead_at = input_at + 2 + 2 * @as(usize, input);
                const lookahead = try sub.u16At(lookahead_at);
                const records_at = lookahead_at + 2 + 2 * @as(usize, lookahead);
                if (coverage(offset16(sub, input_at + 2) orelse return null, glyph) == null) return null;
                if (!self.matchInput(i, .{ .kind = .coverages, .data = try sub.from(input_at + 4), .base = sub }, input, &positions)) return null;
                if (!self.matchBacktrack(i, .{ .kind = .coverages, .data = try sub.from(4), .base = sub }, backtrack)) return null;
                if (!self.matchLookahead(positions[input - 1], .{ .kind = .coverages, .data = try sub.from(lookahead_at + 2), .base = sub }, lookahead)) return null;
                return self.applyRecords(&positions, input, try sub.from(records_at + 2), try sub.u16At(records_at));
            },
            else => return null,
        }
    }

    /// Applies a contextual rule's nested lookups at their input positions,
    /// keeping the positions in step when a ligature shortens the buffer.
    fn applyRecords(self: *Shaper, positions: *[max_context]usize, matched: usize, records: Bytes, record_count: usize) Error!?usize {
        var count: isize = @intCast(matched);
        var end: isize = @intCast(positions[matched - 1] + 1);
        for (0..record_count) |r| {
            const index: isize = try records.u16At(4 * r);
            const lookup = try records.u16At(4 * r + 2);
            if (index >= count) continue;
            const at = positions[@intCast(index)];
            if (at >= self.buffer.items.len) continue;
            const before: isize = @intCast(self.buffer.items.len);
            if (!self.applyNested(lookup, at)) continue;
            var delta: isize = @as(isize, @intCast(self.buffer.items.len)) - before;
            if (delta == 0) continue;
            end += delta;
            if (end <= @as(isize, @intCast(at))) {
                delta += @as(isize, @intCast(at)) - end;
                end = @intCast(at);
            }
            var following = index + 1;
            if (delta > 0) {
                if (delta + count > max_context) break;
            } else {
                delta = @max(delta, following - count);
                following -= delta;
            }
            const tail: usize = @intCast(count - following);
            const from: usize = @intCast(following);
            const to: usize = @intCast(following + delta);
            if (to > from) {
                std.mem.copyBackwards(usize, positions[to..][0..tail], positions[from..][0..tail]);
            } else {
                std.mem.copyForwards(usize, positions[to..][0..tail], positions[from..][0..tail]);
            }
            following += delta;
            count += delta;
            var j: usize = @intCast(index + 1);
            while (j < following) : (j += 1) positions[j] = positions[j - 1] + 1;
            while (following < count) : (following += 1) {
                const k: usize = @intCast(following);
                positions[k] = @intCast(@as(isize, @intCast(positions[k])) + delta);
            }
        }
        return @intCast(@max(end, 0));
    }

    /// A device offset's variation delta from GDEF's store; hinting device
    /// tables for specific sizes are ignored.
    fn deviceDelta(self: *const Shaper, table: Bytes, offset: u16) i32 {
        if (offset == 0) return 0;
        const device = table.from(offset) catch return 0;
        if ((device.u16At(4) catch return 0) != 0x8000) return 0;
        const store = self.face.variations orelse return 0;
        if (!nonzero(self.coords)) return 0;
        const delta = varDelta(store, device.u16At(0) catch return 0, device.u16At(2) catch return 0, self.coords);
        return @intFromFloat(std.math.clamp(@round(delta * self.multf), -1e9, 1e9));
    }

    fn valueSize(format: u16) usize {
        return 2 * @as(usize, @popCount(format & 0xff));
    }

    fn applyValue(self: *Shaper, base: Bytes, format: u16, record: Bytes, item: *Info) Error!void {
        var at: usize = 0;
        if (format & 0x01 != 0) {
            item.x_offset +|= self.em(try record.i16At(at));
            at += 2;
        }
        if (format & 0x02 != 0) {
            item.y_offset +|= self.em(try record.i16At(at));
            at += 2;
        }
        if (format & 0x04 != 0) {
            item.x_advance +|= self.em(try record.i16At(at));
            at += 2;
        }
        if (format & 0x08 != 0) at += 2;
        if (format & 0x10 != 0) {
            item.x_offset +|= self.deviceDelta(base, try record.u16At(at));
            at += 2;
        }
        if (format & 0x20 != 0) {
            item.y_offset +|= self.deviceDelta(base, try record.u16At(at));
            at += 2;
        }
        if (format & 0x40 != 0) item.x_advance +|= self.deviceDelta(base, try record.u16At(at));
    }

    fn position(self: *Shaper, kind: u16, sub: Bytes, i: usize) Error!?usize {
        const items = self.buffer.items;
        const glyph = items[i].glyph;
        switch (kind) {
            2 => {
                const index = coverage(offset16(sub, 2) orelse return null, glyph) orelse return null;
                const format1 = try sub.u16At(4);
                const format2 = try sub.u16At(6);
                const j = self.next(i) orelse return null;
                const second = items[j].glyph;
                const size1 = valueSize(format1);
                const size2 = valueSize(format2);
                switch (try sub.u16At(0)) {
                    1 => {
                        if (index >= try sub.u16At(8)) return null;
                        const set = offset16(sub, 10 + 2 * @as(usize, index)) orelse return null;
                        const record_size = 2 + size1 + size2;
                        var low: usize = 0;
                        var high: usize = try set.u16At(0);
                        while (low < high) {
                            const mid = low + (high - low) / 2;
                            const at = 2 + record_size * mid;
                            const value = try set.u16At(at);
                            if (value < second) {
                                low = mid + 1;
                            } else if (value > second) {
                                high = mid;
                            } else {
                                try self.applyValue(set, format1, try set.from(at + 2), &items[i]);
                                try self.applyValue(set, format2, try set.from(at + 2 + size1), &items[j]);
                                return if (format2 != 0) j + 1 else j;
                            }
                        }
                        return null;
                    },
                    2 => {
                        const class1 = classOf(offset16(sub, 8) orelse return null, glyph);
                        const class2 = classOf(offset16(sub, 10) orelse return null, second);
                        const count1 = try sub.u16At(12);
                        const count2 = try sub.u16At(14);
                        if (class1 >= count1 or class2 >= count2) return null;
                        const at = 16 + (size1 + size2) * (@as(usize, class1) * count2 + class2);
                        try self.applyValue(sub, format1, try sub.from(at), &items[i]);
                        try self.applyValue(sub, format2, try sub.from(at + size1), &items[j]);
                        return if (format2 != 0) j + 1 else j;
                    },
                    else => return null,
                }
            },
            9 => {
                if (try sub.u16At(0) != 1) return null;
                const inner = try sub.u16At(2);
                if (inner == 9) return null;
                return self.position(inner, try sub.from(try sub.u32At(4)), i);
            },
            else => return null,
        }
    }

    fn spaceType(cp: u21) Space {
        return switch (cp) {
            0x00A0, 0x1680 => .space,
            0x2000, 0x2002 => .em_2,
            0x2001, 0x2003, 0x3000 => .em,
            0x2004 => .em_3,
            0x2005 => .em_4,
            0x2006 => .em_6,
            0x2007 => .figure,
            0x2008 => .punctuation,
            0x2009 => .em_5,
            0x200A => .em_16,
            0x202F => .narrow,
            0x205F => .em_4_18,
            else => .none,
        };
    }

    /// Characters the font lacks fall back like HarfBuzz: Unicode spaces
    /// become the space glyph at their own width, and a non-breaking hyphen
    /// becomes a hyphen.
    fn mapCharacters(self: *Shaper) void {
        const has_space = self.nominal(' ') != 0;
        for (self.buffer.items) |*item| {
            if (self.nominal(item.cp) != 0) continue;
            const space = spaceType(item.cp);
            if (space != .none and has_space) {
                item.space = space;
            } else if (item.cp == 0x2011 and self.nominal(0x2010) != 0) {
                item.cp = 0x2010;
            }
        }
    }
};

const Sequence = struct {
    const Kind = enum { glyphs, classes, coverages };
    kind: Kind,
    data: Bytes,
    classes: ?Bytes = null,
    base: Bytes = .{ .data = &.{} },

    fn matches(self: Sequence, k: usize, glyph: u32) bool {
        const value = self.data.u16At(2 * k) catch return false;
        return switch (self.kind) {
            .glyphs => glyph == value,
            .classes => if (self.classes) |table| classOf(table, glyph) == value else value == 0,
            .coverages => coverage(self.base.from(value) catch return false, glyph) != null,
        };
    }
};

/// Default_Ignorable_Code_Point characters a desktop string can carry: soft
/// hyphen, zero-width and bidi controls, variation selectors and tags.
fn isDefaultIgnorable(cp: u21) bool {
    return switch (cp) {
        0x00AD, 0x034F, 0x061C, 0x115F, 0x1160, 0x17B4, 0x17B5, 0x180B...0x180F, 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x206F, 0x3164, 0xFE00...0xFE0F, 0xFEFF, 0xFFA0, 0xFFF0...0xFFF8, 0x1BCA0...0x1BCA3, 0x1D173...0x1D17A, 0xE0000...0xE0FFF => true,
        else => false,
    };
}

pub fn shape(allocator: std.mem.Allocator, face: *Face, coords: []const f32, size: f64, text: []const u8, start: usize, end: usize) ![]Glyph {
    if (!std.math.isFinite(size) or size <= 0 or size > 16384 or end > text.len) return error.InvalidText;
    if (start >= end) return allocator.alloc(Glyph, 0);
    const scale: i32 = @intFromFloat(@round(size * 64));
    const upem = face.font.units_per_em;
    var s: Shaper = .{
        .allocator = allocator,
        .face = face,
        .coords = coords,
        .mult = @divTrunc(@as(i64, scale) << 16, upem),
        .multf = @as(f32, @floatFromInt(scale)) / @as(f32, @floatFromInt(upem)),
    };
    defer s.buffer.deinit(allocator);

    var view = std.unicode.Utf8View.initUnchecked(text[start..end]).iterator();
    var offset: usize = start;
    while (view.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch 0xFFFD;
        try s.buffer.append(allocator, .{ .cp = cp, .cluster = @intCast(offset), .ignorable = isDefaultIgnorable(cp) });
        offset += slice.len;
    }
    s.mapCharacters();
    const plan = try face.planned();

    const space_glyph = s.nominal(' ');
    for (s.buffer.items) |*item| item.glyph = if (item.space != .none) space_glyph else s.nominal(item.cp);
    if (face.gsub) |layout| s.applyLookups(layout, plan.gsub, false);

    var i: usize = 0;
    while (i < s.buffer.items.len) {
        const item = &s.buffer.items[i];
        if (item.ignored()) {
            if (space_glyph == 0) {
                _ = s.buffer.orderedRemove(i);
                continue;
            }
            item.glyph = space_glyph;
        }
        i += 1;
    }

    for (s.buffer.items) |*item| {
        item.x_advance = s.em(@intFromFloat(face.advance(item.glyph, coords)));
        switch (item.space) {
            .none, .space => {},
            .em, .em_2, .em_3, .em_4, .em_5, .em_6, .em_16 => {
                const n: i32 = switch (item.space) {
                    .em => 1,
                    .em_2 => 2,
                    .em_3 => 3,
                    .em_4 => 4,
                    .em_5 => 5,
                    .em_6 => 6,
                    else => 16,
                };
                item.x_advance = @divTrunc(scale + @divTrunc(n, 2), n);
            },
            .em_4_18 => item.x_advance = @intCast(@divTrunc(@as(i64, scale) * 4, 18)),
            .figure => for ('0'..'9' + 1) |digit| {
                const g = s.nominal(@intCast(digit));
                if (g != 0) {
                    item.x_advance = s.em(@intFromFloat(face.advance(g, coords)));
                    break;
                }
            },
            .punctuation => {
                const g = if (s.nominal('.') != 0) s.nominal('.') else s.nominal(',');
                if (g != 0) item.x_advance = s.em(@intFromFloat(face.advance(g, coords)));
            },
            .narrow => item.x_advance = @divTrunc(item.x_advance, 2),
        }
    }
    if (face.gpos) |layout| s.applyLookups(layout, plan.gpos, true);

    const glyphs = try allocator.alloc(Glyph, s.buffer.items.len);
    for (s.buffer.items, glyphs) |item, *glyph| glyph.* = if (item.ignored())
        .{ .id = item.glyph, .cluster = item.cluster }
    else
        .{ .id = item.glyph, .cluster = item.cluster, .x_advance = item.x_advance, .x_offset = item.x_offset, .y_offset = item.y_offset };
    return glyphs;
}

test "coverage and class definitions in both formats" {
    const list = [_]u8{ 0, 1, 0, 3, 0, 5, 0, 9, 0, 20 };
    try std.testing.expectEqual(@as(?u16, 1), coverage(.{ .data = &list }, 9));
    try std.testing.expectEqual(@as(?u16, null), coverage(.{ .data = &list }, 10));
    const ranges = [_]u8{ 0, 2, 0, 2, 0, 10, 0, 19, 0, 0, 0, 30, 0, 31, 0, 10 };
    try std.testing.expectEqual(@as(?u16, 5), coverage(.{ .data = &ranges }, 15));
    try std.testing.expectEqual(@as(?u16, 11), coverage(.{ .data = &ranges }, 31));
    try std.testing.expectEqual(@as(?u16, null), coverage(.{ .data = &ranges }, 25));
    const classes1 = [_]u8{ 0, 1, 0, 4, 0, 2, 0, 7, 0, 8 };
    try std.testing.expectEqual(@as(u16, 8), classOf(.{ .data = &classes1 }, 5));
    try std.testing.expectEqual(@as(u16, 0), classOf(.{ .data = &classes1 }, 6));
    const classes2 = [_]u8{ 0, 2, 0, 1, 0, 10, 0, 20, 0, 3 };
    try std.testing.expectEqual(@as(u16, 3), classOf(.{ .data = &classes2 }, 20));
    try std.testing.expectEqual(@as(u16, 0), classOf(.{ .data = &classes2 }, 21));
}
