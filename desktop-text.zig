//! Text layout into grayscale glyph masks. desktop-fonts.zig selects fonts and
//! fallbacks, desktop-shape.zig shapes, desktop-opentype.zig reads outlines and
//! desktop-path.zig rasterizes them; markup, bidi ordering, line breaking,
//! ellipsis and alignment are handled here, without Pango.
const std = @import("std");
const fonts = @import("desktop-fonts.zig");
const opentype = @import("desktop-opentype.zig");
const shaper = @import("desktop-shape.zig");
const Resources = @import("desktop-resources.zig").Resources;

pub const Mask = struct {
    pixels: []u8,
    width: u32,
    height: u32,
    left: i32,
    top: i32, // Relative to the requested baseline, in physical pixels.
    logical_height: u32 = 0,
    logical_width: u32 = 0,
    ellipsized: bool = false,

    pub fn deinit(self: Mask, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
    }
    pub fn paint(self: Mask, canvas: @import("desktop-raster.zig").Canvas, x: f64, y: f64, color: @import("desktop-raster.zig").Color) void {
        @import("desktop-raster.zig").mask(canvas.target, .{
            .x = @as(i32, @intFromFloat((x + canvas.origin.x) * canvas.scale)) + self.left,
            .y = @as(i32, @intFromFloat((y + canvas.origin.y) * canvas.scale)) + self.top,
            .width = self.width,
            .height = self.height,
        }, self.pixels, color);
    }
    pub fn paintCentered(self: Mask, canvas: @import("desktop-raster.zig").Canvas, bounds: @import("desktop-raster.zig").Rect, centered: bool, color: @import("desktop-raster.zig").Color) void {
        const w: f64 = @as(f64, @floatFromInt(self.logical_width)) / canvas.scale;
        const h: f64 = @as(f64, @floatFromInt(self.logical_height)) / canvas.scale;
        self.paint(canvas, bounds.x + (if (centered) (bounds.width - w) / 2 else 0), bounds.y + (bounds.height - h) / 2, color);
    }
};

pub fn paintMask(canvas: @import("desktop-raster.zig").Canvas, value: ?Mask, x: f64, y: f64, color: @import("desktop-raster.zig").Color) void {
    if (value) |mask| mask.paint(canvas, x, y, color);
}

/// A loaded face from a font match: the mapped file, its Zig outline reader
/// and its shaping tables.
const Face = struct {
    file: opentype.Mapped,
    font: opentype.Font,
    shaping: shaper.Face,
    embolden: bool,
    /// Design coordinates per axis, and the normalized ones outlines use.
    design: [opentype.max_axes]f32 = @splat(0),
    coords: [opentype.max_axes]f32 = @splat(0),
    size: f64 = 0,
    points: f64 = 0,
    weight: f64 = 0,

    fn has(self: *const Face, codepoint: u21) bool {
        return self.font.glyphIndex(codepoint) != 0;
    }

    /// Sets the pixel size, optical size and weight used for shaping and rendering.
    fn configure(self: *Face, size: f64, points: f64, weight: f64) void {
        if (self.size == size and self.points == points and self.weight == weight) return;
        self.size = size;
        self.points = points;
        self.weight = weight;
        const count = self.font.axis_count;
        if (count > 0) {
            for (self.font.axes[0..count], self.design[0..count]) |axis, *value| {
                value.* = axis.default;
                if (axis.tag == opentype.tag("opsz")) value.* = @floatCast(points);
                if (axis.tag == opentype.tag("wght")) value.* = @floatCast(weight);
            }
            self.font.normalize(self.design[0..count], &self.coords);
        }
    }

    /// Ascent and descent at 1/1024 pixel precision, matching Pango's units.
    fn extents(self: *Face) [2]f64 {
        const value = self.shaping.extents(self.coords[0..self.font.axis_count], @round(self.size * 1024));
        return .{ @as(f64, @floatFromInt(value[0])) / 1024, @as(f64, @floatFromInt(-value[1])) / 1024 };
    }

    /// Shapes `text[start..end]` at the configured size and variation.
    fn shape(self: *Face, allocator: std.mem.Allocator, text: []const u8, start: usize, end: usize, rtl: bool) ![]shaper.Glyph {
        return shaper.shape(allocator, &self.shaping, self.coords[0..self.font.axis_count], self.size, text, start, end, if (rtl) .rtl else .ltr);
    }

    fn destroy(self: *Face) void {
        self.shaping.deinit();
        self.file.close();
    }
};

/// The fallback list for one family, weight and slant.
const Family = struct {
    matches: []const fonts.Match,
    faces: []?*Face,
    /// Faces that failed to load are not retried.
    failed: []bool,
    weight: f64,

    fn destroy(self: *Family, allocator: std.mem.Allocator) void {
        for (self.faces) |entry| if (entry) |loaded| {
            loaded.destroy();
            allocator.destroy(loaded);
        };
        allocator.free(self.faces);
        allocator.free(self.failed);
        allocator.free(self.matches);
        allocator.destroy(self);
    }
};

const Bitmap = opentype.Bitmap;
const GlyphKey = struct { face: *Face, glyph: u32, size: u32, points: u32, weight: u32 };

pub const Renderer = struct {
    /// The font catalog to match families against. Its allocator owns the
    /// caches below, which outlive the layouts that fill them.
    resources: *Resources,
    families: std.StringHashMapUnmanaged(*Family) = .empty,
    glyphs: std.AutoHashMapUnmanaged(GlyphKey, Bitmap) = .empty,

    pub fn deinit(self: *Renderer) void {
        const allocator = self.resources.allocator;
        var families = self.families.iterator();
        while (families.next()) |entry| {
            entry.value_ptr.*.destroy(allocator);
            allocator.free(entry.key_ptr.*);
        }
        self.families.deinit(allocator);
        var glyphs = self.glyphs.valueIterator();
        while (glyphs.next()) |bitmap| allocator.free(bitmap.pixels);
        self.glyphs.deinit(allocator);
        self.* = .{ .resources = self.resources };
    }

    pub fn render(self: *Renderer, allocator: std.mem.Allocator, font: []const u8, size: u32, value: []const u8) !Mask {
        return self.renderLayout(allocator, value, .{ .font = font, .size = @floatFromInt(size) });
    }

    pub const Options = struct {
        font: []const u8 = "Adwaita Sans",
        size: f64,
        dpi: f64 = 96,
        line_height: ?u32 = null,
        width: ?u32 = null,
        alignment: enum(c_uint) { left, center, right } = .left,
        ellipsize: bool = false,
        origin: enum { baseline, top } = .baseline,
        lines: ?u32 = null,
        markup: bool = false,
    };

    fn family(self: *Renderer, description: Description) !*Family {
        const allocator = self.resources.allocator;
        // Looked up for every rendered character: only a new family keeps its key.
        var buffer: [512]u8 = undefined;
        const lookup = std.fmt.bufPrint(&buffer, "{s}|{d}|{}", .{ description.family, description.weight, description.italic }) catch return error.FontMap;
        if (self.families.get(lookup)) |existing| return existing;
        try self.families.ensureUnusedCapacity(allocator, 1);
        const key = try allocator.dupe(u8, lookup);
        errdefer allocator.free(key);
        const matches = try fonts.sort(allocator, self.resources.fontCatalog(), description.family, description.weight, description.italic);
        errdefer allocator.free(matches);
        if (matches.len == 0) return error.FontMap;
        const faces = try allocator.alloc(?*Face, matches.len);
        errdefer allocator.free(faces);
        const failed = try allocator.alloc(bool, matches.len);
        errdefer allocator.free(failed);
        const value = try allocator.create(Family);
        @memset(faces, null);
        @memset(failed, false);
        value.* = .{ .matches = matches, .faces = faces, .failed = failed, .weight = description.weight };
        self.families.putAssumeCapacity(key, value);
        return value;
    }

    fn face(self: *Renderer, owner: *Family, index: usize) ?*Face {
        if (owner.faces[index]) |existing| return existing;
        if (owner.failed[index]) return null;
        owner.failed[index] = true;
        const match = owner.matches[index];
        const file = opentype.Mapped.open(self.resources.io, match.font.path) orelse return null;
        const font = opentype.Font.init(file.bytes, @intCast(match.font.index)) catch {
            file.close();
            return null;
        };
        const value = self.resources.allocator.create(Face) catch {
            file.close();
            return null;
        };
        value.* = .{ .file = file, .font = font, .shaping = undefined, .embolden = match.embolden };
        // Shaping reads tables through the face's own Font, at its final address. Its
        // cached plans outlive layouts and are freed when the renderer destroys the face.
        value.shaping = shaper.Face.init(self.resources.allocator, &value.font);
        owner.faces[index] = value;
        return value;
    }

    /// The first face in the fallback list covering `codepoint`.
    fn pick(self: *Renderer, owner: *Family, codepoint: u21) ?*Face {
        for (0..owner.faces.len) |i| {
            const candidate = self.face(owner, i) orelse continue;
            if (candidate.has(codepoint)) return candidate;
        }
        return self.face(owner, 0) orelse for (0..owner.faces.len) |i| {
            if (self.face(owner, i)) |candidate| break candidate;
        } else null;
    }

    fn glyph(self: *Renderer, owner: *Face, id: u32) ?Bitmap {
        const key: GlyphKey = .{ .face = owner, .glyph = id, .size = @intFromFloat(owner.size * 64), .points = @intFromFloat(owner.points * 64), .weight = @intFromFloat(owner.weight) };
        if (self.glyphs.get(key)) |cached| return cached;
        // Outlines are rendered unhinted; faces without outlines (bitmap emoji) draw nothing.
        const allocator = self.resources.allocator;
        const rendered = opentype.render(allocator, &owner.font, id, owner.coords[0..owner.font.axis_count], owner.size, owner.embolden) catch return null;
        // The cache owns the pixels: a glyph that cannot be cached is not drawn.
        self.glyphs.put(allocator, key, rendered) catch {
            allocator.free(rendered.pixels);
            return null;
        };
        return rendered;
    }

    /// The returned mask belongs to `allocator`; scratch for the layout comes
    /// from it too.
    pub fn renderLayout(self: *Renderer, allocator: std.mem.Allocator, value: []const u8, options: Options) !Mask {
        if (!std.math.isFinite(options.size) or options.size <= 0 or options.size > 1024 or !std.math.isFinite(options.dpi) or options.dpi <= 0 or options.dpi > 1536 or value.len > 4096 or !std.unicode.utf8ValidateSlice(value)) return error.InvalidText;
        if (options.width) |limit| if (limit == 0 or limit > 32768) return error.InvalidText;
        if (options.lines) |lines| if (lines == 0 or lines > 64) return error.InvalidText;
        if (options.line_height) |height| if (height == 0 or height > 4096) return error.InvalidText;
        // Match GTK labels: malformed markup is displayed literally.
        const parsed: ?Markup = if (options.markup) parseMarkup(allocator, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        } else null;
        defer if (parsed) |markup| markup.deinit(allocator);
        var layout: Layout = .{
            .renderer = self,
            .allocator = allocator,
            .text = if (parsed) |markup| markup.text else value,
            .spans = if (parsed) |markup| markup.spans else &.{},
            .options = options,
            .base = parseDescription(options.font),
        };
        defer layout.deinit();
        try layout.run();
        return layout.mask();
    }
};

// ---------------------------------------------------------------- Fonts

const Description = struct { family: []const u8, weight: f64 = 400, italic: bool = false };

/// Parses Pango-style descriptions such as "Adwaita Sans Bold Italic 11".
fn parseDescription(text: []const u8) Description {
    var result: Description = .{ .family = std.mem.trim(u8, text, " ") };
    const styles = [_]struct { word: []const u8, weight: ?f64 = null, italic: bool = false }{
        .{ .word = "Thin", .weight = 100 },      .{ .word = "Ultra-Light", .weight = 200 }, .{ .word = "Extra-Light", .weight = 200 },
        .{ .word = "Light", .weight = 300 },     .{ .word = "Semi-Light", .weight = 350 },  .{ .word = "Book", .weight = 380 },
        .{ .word = "Regular", .weight = 400 },   .{ .word = "Normal", .weight = 400 },      .{ .word = "Medium", .weight = 500 },
        .{ .word = "Semi-Bold", .weight = 600 }, .{ .word = "Semibold", .weight = 600 },    .{ .word = "Demi-Bold", .weight = 600 },
        .{ .word = "Bold", .weight = 700 },      .{ .word = "Ultra-Bold", .weight = 800 },  .{ .word = "Extra-Bold", .weight = 800 },
        .{ .word = "Heavy", .weight = 900 },     .{ .word = "Black", .weight = 900 },       .{ .word = "Italic", .italic = true },
        .{ .word = "Oblique", .italic = true },
    };
    while (true) {
        const space = std.mem.lastIndexOfScalar(u8, result.family, ' ') orelse break;
        const word = result.family[space + 1 ..];
        var matched = false;
        if (std.fmt.parseFloat(f64, word)) |_| {
            matched = true;
        } else |_| for (styles) |style| if (std.ascii.eqlIgnoreCase(word, style.word)) {
            if (style.weight) |weight| result.weight = weight;
            if (style.italic) result.italic = true;
            matched = true;
            break;
        };
        if (!matched) break;
        result.family = std.mem.trimEnd(u8, result.family[0..space], " ,");
    }
    if (result.family.len == 0) result.family = "Sans";
    return result;
}

// ---------------------------------------------------------------- Markup

const Style = struct {
    weight: ?f64 = null,
    italic: ?bool = null,
    scale: f64 = 1,
    underline: bool = false,
    strike: bool = false,
    family: ?[]const u8 = null,
};
const Span = struct { start: usize, end: usize, style: Style };
/// Text with its markup removed and the styled spans; both owned.
const Markup = struct {
    text: []const u8,
    spans: []const Span,

    fn deinit(self: Markup, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.spans);
    }
};

/// Pango markup: b, i, u, s, tt, big, small, sub, sup and span attributes.
fn parseMarkup(allocator: std.mem.Allocator, value: []const u8) !Markup {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(allocator);
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(allocator);
    const Open = struct { name: []const u8, style: Style, start: usize };
    var stack: std.ArrayList(Open) = .empty;
    defer stack.deinit(allocator);
    var i: usize = 0;
    while (i < value.len) {
        const c = value[i];
        if (c == '&') {
            const end = std.mem.indexOfScalarPos(u8, value, i, ';') orelse return error.InvalidMarkup;
            const name = value[i + 1 .. end];
            if (std.mem.eql(u8, name, "amp")) try text.append(allocator, '&') else if (std.mem.eql(u8, name, "lt")) try text.append(allocator, '<') else if (std.mem.eql(u8, name, "gt")) try text.append(allocator, '>') else if (std.mem.eql(u8, name, "quot")) try text.append(allocator, '"') else if (std.mem.eql(u8, name, "apos")) try text.append(allocator, '\'') else if (name.len > 1 and name[0] == '#') {
                const code = (if (name[1] == 'x') std.fmt.parseInt(u21, name[2..], 16) else std.fmt.parseInt(u21, name[1..], 10)) catch return error.InvalidMarkup;
                var buffer: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(code, &buffer) catch return error.InvalidMarkup;
                try text.appendSlice(allocator, buffer[0..n]);
            } else return error.InvalidMarkup;
            i = end + 1;
            continue;
        }
        if (c != '<') {
            try text.append(allocator, c);
            i += 1;
            continue;
        }
        const end = std.mem.indexOfScalarPos(u8, value, i, '>') orelse return error.InvalidMarkup;
        const inner = std.mem.trim(u8, value[i + 1 .. end], " \t\n");
        i = end + 1;
        if (inner.len == 0) return error.InvalidMarkup;
        if (inner[0] == '/') {
            const open = stack.pop() orelse return error.InvalidMarkup;
            if (!std.mem.eql(u8, std.mem.trim(u8, inner[1..], " "), open.name)) return error.InvalidMarkup;
            if (text.items.len > open.start) try spans.append(allocator, .{ .start = open.start, .end = text.items.len, .style = open.style });
            continue;
        }
        const self_closing = inner[inner.len - 1] == '/';
        const body = if (self_closing) inner[0 .. inner.len - 1] else inner;
        const name_end = std.mem.indexOfAny(u8, body, " \t\n") orelse body.len;
        const name = body[0..name_end];
        var style: Style = .{};
        const eql = std.mem.eql;
        if (eql(u8, name, "b")) {
            style.weight = 700;
        } else if (eql(u8, name, "i")) {
            style.italic = true;
        } else if (eql(u8, name, "u")) {
            style.underline = true;
        } else if (eql(u8, name, "s")) {
            style.strike = true;
        } else if (eql(u8, name, "tt")) {
            style.family = "monospace";
        } else if (eql(u8, name, "big")) {
            style.scale = 1.2;
        } else if (eql(u8, name, "small") or eql(u8, name, "sub") or eql(u8, name, "sup")) {
            style.scale = 1.0 / 1.2;
        } else if (eql(u8, name, "span")) {
            try spanAttributes(body[name_end..], &style);
        } else return error.InvalidMarkup;
        if (!self_closing) try stack.append(allocator, .{ .name = name, .style = style, .start = text.items.len });
    }
    if (stack.items.len != 0) return error.InvalidMarkup;
    const owned_spans = try spans.toOwnedSlice(allocator);
    errdefer allocator.free(owned_spans);
    return .{ .text = try text.toOwnedSlice(allocator), .spans = owned_spans };
}

fn spanAttributes(text: []const u8, style: *Style) !void {
    var rest = std.mem.trim(u8, text, " \t\n");
    while (rest.len > 0) {
        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return error.InvalidMarkup;
        const name = std.mem.trim(u8, rest[0..eq], " \t\n");
        rest = std.mem.trimStart(u8, rest[eq + 1 ..], " \t\n");
        if (rest.len == 0 or (rest[0] != '"' and rest[0] != '\'')) return error.InvalidMarkup;
        const close = std.mem.indexOfScalarPos(u8, rest, 1, rest[0]) orelse return error.InvalidMarkup;
        const value = rest[1..close];
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t\n");
        const eql = std.mem.eql;
        if (eql(u8, name, "weight") or eql(u8, name, "font_weight")) {
            const number = std.fmt.parseFloat(f64, value) catch 400;
            // CSS weights run from 1 to 1000; anything else (or NaN) is normal.
            style.weight = if (eql(u8, value, "bold")) 700 else if (eql(u8, value, "normal")) 400 else if (eql(u8, value, "light")) 300 else if (eql(u8, value, "heavy")) 900 else if (eql(u8, value, "semibold")) 600 else if (number >= 1 and number <= 1000) number else 400;
        } else if (eql(u8, name, "style") or eql(u8, name, "font_style")) {
            style.italic = !eql(u8, value, "normal");
        } else if (eql(u8, name, "underline")) {
            style.underline = !eql(u8, value, "none");
        } else if (eql(u8, name, "strikethrough")) {
            style.strike = eql(u8, value, "true");
        } else if (eql(u8, name, "size") or eql(u8, name, "font_size")) {
            style.scale = if (eql(u8, value, "larger")) 1.2 else if (eql(u8, value, "smaller")) 1.0 / 1.2 else if (eql(u8, value, "large")) 1.2 else if (eql(u8, value, "small")) 1.0 / 1.2 else if (eql(u8, value, "x-large")) 1.44 else if (eql(u8, value, "x-small")) 1.0 / 1.44 else 1;
        } else if (eql(u8, name, "face") or eql(u8, name, "font_family")) {
            style.family = value;
        } else if (eql(u8, name, "foreground") or eql(u8, name, "fgcolor") or eql(u8, name, "color") or eql(u8, name, "background") or eql(u8, name, "bgcolor") or eql(u8, name, "alpha") or eql(u8, name, "fgalpha") or eql(u8, name, "lang") or eql(u8, name, "font") or eql(u8, name, "font_desc") or eql(u8, name, "rise") or eql(u8, name, "letter_spacing") or eql(u8, name, "stretch") or eql(u8, name, "variant")) {
            // Colors do not apply to grayscale masks; other attributes are accepted and ignored.
        } else return error.InvalidMarkup;
    }
}

// ---------------------------------------------------------------- Bidi

const Class = enum { l, r, en, an, neutral, mark };

fn classify(c: u21) Class {
    // Checked in order: numbers and marks before the right-to-left blocks containing them.
    return switch (c) {
        '0'...'9', 0x06F0...0x06F9 => .en,
        0x0660...0x0669, 0x066B, 0x066C => .an,
        0x0300...0x036F, 0x0483...0x0489, 0x0591...0x05BD, 0x05BF, 0x05C1, 0x05C2, 0x05C4, 0x05C5, 0x05C7, 0x0610...0x061A, 0x064B...0x065F, 0x0670, 0x06D6...0x06DC, 0x06DF...0x06E4, 0x06E7, 0x06E8, 0x06EA...0x06ED, 0x200C, 0x200D, 0xFE00...0xFE0F, 0x20D0...0x20FF => .mark,
        0x200E => .l,
        0x200F => .r,
        0...0x2F, 0x3A...0x40, 0x5B...0x60, 0x7B...0xBF, 0xD7, 0xF7, 0x2000...0x200B, 0x2010...0x206F, 0x2070...0x20CF, 0x2100...0x2BFF, 0x3000...0x303F, 0xFE30...0xFE4F, 0xFF00...0xFF20, 0x1F000...0x1FAFF => .neutral,
        else => if ((c >= 0x0590 and c <= 0x08FF) or (c >= 0xFB1D and c <= 0xFDFF) or (c >= 0xFE70 and c <= 0xFEFF) or (c >= 0x10800 and c <= 0x10FFF) or (c >= 0x1E800 and c <= 0x1EFFF)) .r else .l,
    };
}

/// Resolves embedding levels for one paragraph with a simplified UBA:
/// strong types, numbers after right-to-left text, neutrals between equal
/// strong types and marks following their base.
fn resolveLevels(classes: []const Class, levels: []u8, base: u8) void {
    var last_strong: Class = if (base == 1) .r else .l;
    for (classes, levels) |class, *level| {
        level.* = switch (class) {
            .l => if (base == 1) 2 else 0,
            .r => 1,
            .an => 2,
            .en => if (base == 1 or last_strong == .r) 2 else 0,
            .neutral, .mark => 255,
        };
        if (class == .l or class == .r) last_strong = class;
    }
    var i: usize = 0;
    while (i < classes.len) {
        if (levels[i] != 255) {
            i += 1;
            continue;
        }
        var j = i;
        while (j < classes.len and levels[j] == 255) j += 1;
        // Marks attach to the preceding character.
        const before: ?u8 = if (i > 0) levels[i - 1] else null;
        const after: ?u8 = if (j < classes.len) levels[j] else null;
        const rtl = struct {
            fn f(level: ?u8) ?bool {
                return if (level) |l| l % 2 == 1 or l == 2 else null;
            }
        }.f;
        const left = rtl(before);
        const right = rtl(after);
        const resolved: u8 = if (left != null and right != null and left.? == right.?) (if (left.?) @max(1, base) else base) else base;
        for (i..j) |k| levels[k] = if (classes[k] == .mark and k > 0 and levels[k - 1] != 255) levels[k - 1] else resolved;
        i = j;
    }
}

// ---------------------------------------------------------------- Layout

const Item = struct {
    start: usize,
    end: usize,
    face: *Face,
    size: f64,
    weight: f64,
    level: u8,
    style: Style,
};

/// Glyph positions snap to whole pixels, as with Pango's default rounding.
fn snap(value: i32) f64 {
    return @round(@as(f64, @floatFromInt(value)) / 64);
}

const Glyph = struct { face: *Face, id: u32, x: f64, y: f64, size: f64, weight: f64, points: f64 };
const Decoration = struct { x: f64, width: f64, y: f64, thickness: f64 };

/// Pango marks intra-word breaks with U+2010 HYPHEN.
const hyphen_symbol = "\u{2010}";

const Line = struct {
    start: usize,
    end: usize,
    ellipsis: bool = false,
    hyphen: bool = false,
};

/// One renderLayout call. Text and spans are borrowed; the rest is owned and
/// freed by deinit.
const Layout = struct {
    renderer: *Renderer,
    allocator: std.mem.Allocator,
    text: []const u8,
    spans: []const Span,
    options: Renderer.Options,
    base: Description,
    items: std.ArrayList(Item) = .empty,
    /// Advance per byte offset; glyph advances accumulate on their cluster.
    advances: []f64 = &.{},
    levels: []u8 = &.{},
    paragraph_rtl: []bool = &.{},
    glyphs: std.ArrayList(Glyph) = .empty,
    decorations: std.ArrayList(Decoration) = .empty,
    logical_width: f64 = 0,
    logical_left: f64 = std.math.inf(f64),
    logical_height: f64 = 0,
    baseline: f64 = 0,
    ellipsized: bool = false,

    fn deinit(self: *Layout) void {
        self.items.deinit(self.allocator);
        self.allocator.free(self.advances);
        self.allocator.free(self.levels);
        self.allocator.free(self.paragraph_rtl);
        self.glyphs.deinit(self.allocator);
        self.decorations.deinit(self.allocator);
    }

    fn styleAt(self: *const Layout, offset: usize) Style {
        var style: Style = .{};
        for (self.spans) |span| if (offset >= span.start and offset < span.end) {
            if (span.style.weight) |w| style.weight = w;
            if (span.style.italic) |v| style.italic = v;
            // Deeply nested big/small stays within a sane size range.
            style.scale = std.math.clamp(style.scale * span.style.scale, 1.0 / 64.0, 64);
            style.underline = style.underline or span.style.underline;
            style.strike = style.strike or span.style.strike;
            if (span.style.family) |f| style.family = f;
        };
        return style;
    }

    fn descriptionFor(self: *const Layout, style: Style) Description {
        return .{
            .family = style.family orelse self.base.family,
            .weight = style.weight orelse self.base.weight,
            .italic = style.italic orelse self.base.italic,
        };
    }

    fn points(self: *const Layout, size: f64) f64 {
        // Optical size follows the point size at the output DPI, as the patched
        // pangoft2 applied it, so scaled outputs keep the 1x text proportions.
        return size * 72 / self.options.dpi;
    }

    /// Splits text into runs of one face, style and bidi level.
    fn itemize(self: *Layout) !void {
        const text = self.text;
        var codepoints: std.ArrayList(struct { offset: usize, value: u21 }) = .empty;
        defer codepoints.deinit(self.allocator);
        var view = std.unicode.Utf8View.initUnchecked(text).iterator();
        var offset: usize = 0;
        while (view.nextCodepointSlice()) |slice| {
            try codepoints.append(self.allocator, .{ .offset = offset, .value = std.unicode.utf8Decode(slice) catch 0xFFFD });
            offset += slice.len;
        }
        self.levels = try self.allocator.alloc(u8, text.len);
        self.paragraph_rtl = try self.allocator.alloc(bool, text.len);
        // Resolve bidi levels paragraph by paragraph.
        var start: usize = 0;
        while (start < codepoints.items.len) {
            var stop = start;
            while (stop < codepoints.items.len and codepoints.items[stop].value != '\n') stop += 1;
            const classes = try self.allocator.alloc(Class, stop - start);
            defer self.allocator.free(classes);
            var base: u8 = 0;
            var found = false;
            for (codepoints.items[start..stop], classes) |cp, *class| {
                class.* = classify(cp.value);
                if (!found and (class.* == .l or class.* == .r)) {
                    base = if (class.* == .r) 1 else 0;
                    found = true;
                }
            }
            const levels = try self.allocator.alloc(u8, stop - start);
            defer self.allocator.free(levels);
            resolveLevels(classes, levels, base);
            for (codepoints.items[start..stop], levels) |cp, level| {
                const next = if (cp.offset < text.len) std.unicode.utf8ByteSequenceLength(text[cp.offset]) catch 1 else 1;
                @memset(self.levels[cp.offset..][0..next], level);
                @memset(self.paragraph_rtl[cp.offset..][0..next], base == 1);
            }
            if (stop < codepoints.items.len) {
                self.levels[codepoints.items[stop].offset] = base;
                self.paragraph_rtl[codepoints.items[stop].offset] = base == 1;
            }
            start = stop + 1;
        }
        var current: ?Item = null;
        var previous_face: ?*Face = null;
        for (codepoints.items, 0..) |cp, index| {
            const style = self.styleAt(cp.offset);
            const owner = try self.renderer.family(self.descriptionFor(style));
            const class = classify(cp.value);
            // Neutral and combining characters stay in the previous face when it covers them.
            var chosen: ?*Face = null;
            if ((class == .neutral or class == .mark) and previous_face != null and previous_face.?.has(cp.value)) chosen = previous_face;
            if (chosen == null) chosen = self.renderer.pick(owner, if (cp.value == '\n') ' ' else cp.value);
            const face = chosen orelse continue;
            previous_face = face;
            const size = self.options.size * style.scale;
            const level = self.levels[cp.offset];
            const end = if (index + 1 < codepoints.items.len) codepoints.items[index + 1].offset else text.len;
            if (current) |*item| {
                if (item.face == face and item.size == size and item.level == level and std.meta.eql(item.style, style) and cp.value != '\n') {
                    item.end = end;
                    continue;
                }
                try self.items.append(self.allocator, item.*);
            }
            current = .{ .start = cp.offset, .end = end, .face = face, .size = size, .weight = self.descriptionFor(style).weight, .level = level, .style = style };
            if (cp.value == '\n') {
                try self.items.append(self.allocator, current.?);
                current = null;
            }
        }
        if (current) |item| try self.items.append(self.allocator, item);
    }

    fn shape(self: *Layout, item: Item, start: usize, end: usize) ![]shaper.Glyph {
        item.face.configure(item.size, self.points(item.size), item.weight);
        return item.face.shape(self.allocator, self.text, start, end, item.level % 2 == 1);
    }

    fn measure(self: *Layout) !void {
        self.advances = try self.allocator.alloc(f64, self.text.len + 1);
        @memset(self.advances, 0);
        for (self.items.items) |item| {
            if (self.text[item.start] == '\n') continue;
            const shaped = try self.shape(item, item.start, item.end);
            defer self.allocator.free(shaped);
            for (shaped) |glyph| self.advances[glyph.cluster] += snap(glyph.x_advance);
        }
    }

    fn width(self: *const Layout, start: usize, end: usize) f64 {
        var sum: f64 = 0;
        for (self.advances[start..end]) |value| sum += value;
        return sum;
    }

    fn isSpace(self: *const Layout, offset: usize) bool {
        const c = self.text[offset];
        return c == ' ' or c == '\t';
    }

    fn isWide(codepoint: u21) bool {
        return switch (codepoint) {
            0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD => true,
            else => false,
        };
    }

    /// Byte offsets where a line may start: after spaces, after hyphens and
    /// around ideographs.
    fn breakAllowed(self: *const Layout, offset: usize) bool {
        if (offset == 0 or offset >= self.text.len) return false;
        const prev, const next = self.around(offset) orelse return false;
        if (next == ' ' or next == '\t') return false;
        if (prev == ' ' or prev == '\t' or prev == '-' or prev == 0x2010 or prev == 0x2013 or prev == 0x2014 or prev == '/') return true;
        if (isWide(prev) or isWide(next)) return !(classify(next) == .neutral and !isWide(next)) or isWide(next);
        return false;
    }

    /// The lines to place, owned by the caller.
    fn breakLines(self: *Layout) ![]Line {
        var lines: std.ArrayList(Line) = .empty;
        errdefer lines.deinit(self.allocator);
        const limit: ?f64 = if (self.options.width) |w| @floatFromInt(w) else null;
        const multiline = self.options.lines != null;
        const max_lines: ?usize = if (self.options.ellipsize) (self.options.lines orelse 1) else null;
        const char_wrap = multiline;
        var start: usize = 0;
        const text = self.text;
        while (start <= text.len) {
            if (max_lines) |m| if (lines.items.len == m) break;
            // The paragraph ends at a newline when newlines separate lines.
            var stop = text.len;
            if (multiline) {
                if (std.mem.indexOfScalarPos(u8, text, start, '\n')) |nl| stop = nl;
            }
            var end = stop;
            if (limit) |w| {
                if (self.width(start, stop) > w) {
                    // Last allowed break that fits; else characters when allowed.
                    var best: ?usize = null;
                    var offset = start + 1;
                    while (offset < stop) : (offset += 1) {
                        if ((text[offset] & 0xC0) == 0x80) continue;
                        if (self.breakAllowed(offset)) {
                            var trimmed = offset;
                            while (trimmed > start and self.isSpace(trimmed - 1)) trimmed -= 1;
                            if (self.width(start, trimmed) <= w) best = offset else break;
                        }
                    }
                    var hyphen = false;
                    if (best == null and char_wrap) {
                        // Break inside the word, leaving room for a hyphen between letters.
                        const hyphen_width = try self.symbolWidth(start, hyphen_symbol);
                        offset = start + 1;
                        while (offset < stop) : (offset += 1) {
                            if ((text[offset] & 0xC0) == 0x80) continue;
                            const needs = self.intraWord(offset);
                            if (self.width(start, offset) + (if (needs) hyphen_width else 0) > w) break;
                            best = offset;
                            hyphen = needs;
                        }
                    }
                    if (best) |b| {
                        end = b;
                        if (hyphen) {
                            try lines.append(self.allocator, .{ .start = start, .end = end, .hyphen = true });
                            start = end;
                            continue;
                        }
                    }
                }
            }
            try lines.append(self.allocator, .{ .start = start, .end = end });
            if (end == stop) {
                if (stop >= text.len) break;
                start = stop + 1;
            } else {
                start = end;
            }
            if (start >= text.len and end != stop) break;
        }
        // Ellipsize the last line when text remains or it overflows.
        if (max_lines != null and lines.items.len > 0) {
            const last = &lines.items[lines.items.len - 1];
            var remaining = last.end < text.len;
            if (remaining) {
                // Only whitespace after the last line does not count.
                remaining = std.mem.trim(u8, text[last.end..], " \t\n").len > 0;
            }
            const overflow = if (limit) |w| self.width(last.start, last.end) > w else false;
            if (remaining or overflow) {
                last.ellipsis = true;
                last.end = if (multiline) (std.mem.indexOfScalarPos(u8, text, last.start, '\n') orelse text.len) else text.len;
                self.ellipsized = true;
            }
        }
        return lines.toOwnedSlice(self.allocator);
    }

    fn previousStart(text: []const u8, offset: usize) usize {
        var i = offset - 1;
        while (i > 0 and (text[i] & 0xC0) == 0x80) i -= 1;
        return i;
    }

    /// The codepoints just before and at a byte offset, or null on invalid UTF-8.
    fn around(self: *const Layout, offset: usize) ?struct { u21, u21 } {
        const prev = std.unicode.utf8Decode(self.text[previousStart(self.text, offset)..offset]) catch return null;
        const len = std.unicode.utf8ByteSequenceLength(self.text[offset]) catch return null;
        const next = std.unicode.utf8Decode(self.text[offset..][0..@min(len, self.text.len - offset)]) catch return null;
        return .{ prev, next };
    }

    const Run = struct { item: Item, start: usize, end: usize };

    /// Letters on both sides: Pango shows a hyphen when breaking there.
    fn intraWord(self: *const Layout, offset: usize) bool {
        const prev, const next = self.around(offset) orelse return false;
        const letter = struct {
            fn f(c: u21) bool {
                return if (c < 0x80) std.ascii.isAlphabetic(@intCast(c)) else (classify(c) == .l or classify(c) == .r) and !isWide(c);
            }
        }.f;
        return letter(prev) and letter(next);
    }

    fn symbolWidth(self: *Layout, offset: usize, symbol: []const u8) !f64 {
        const near = self.itemAt(offset) orelse (if (self.items.items.len > 0) self.items.items[0] else return 0);
        const info = try self.symbolItem(near, symbol);
        self.allocator.free(info.glyphs);
        return info.width;
    }

    const SymbolInfo = struct { glyphs: []shaper.Glyph, item: Item, width: f64 };

    fn ellipsisItem(self: *Layout, near: Item) !SymbolInfo {
        return self.symbolItem(near, "\u{2026}");
    }

    /// Shapes `symbol` (an ellipsis or hyphen) in the face and style of `near`.
    fn symbolItem(self: *Layout, near: Item, symbol: []const u8) !SymbolInfo {
        var item = near;
        const codepoint = std.unicode.utf8Decode(symbol) catch '-';
        if (!item.face.has(codepoint)) {
            const owner = try self.renderer.family(self.descriptionFor(item.style));
            item.face = self.renderer.pick(owner, codepoint) orelse item.face;
        }
        item.face.configure(item.size, self.points(item.size), item.weight);
        const glyphs = try item.face.shape(self.allocator, symbol, 0, symbol.len, item.level % 2 == 1);
        var total: f64 = 0;
        for (glyphs) |p| total += snap(p.x_advance);
        return .{ .glyphs = glyphs, .item = item, .width = total };
    }

    fn run(self: *Layout) !void {
        if (self.text.len == 0) {
            const owner = try self.renderer.family(self.base);
            const face = self.renderer.pick(owner, ' ') orelse return error.FontMap;
            face.configure(self.options.size, self.points(self.options.size), self.base.weight);
            const metrics = face.extents();
            self.logical_height = metrics[0] + metrics[1];
            self.baseline = @trunc(metrics[0]);
            return;
        }
        try self.itemize();
        // No face could be opened for any of the text: nothing can be laid out.
        if (self.items.items.len == 0) return error.FontMap;
        try self.measure();
        const lines = try self.breakLines();
        defer self.allocator.free(lines);
        const limit: ?f64 = if (self.options.width) |w| @floatFromInt(w) else null;
        var y: f64 = 0;
        // Lay out lines first so alignment can use the widest line.
        const Placed = struct { runs: []Run, width: f64, ascent: f64, descent: f64, ellipsis: ?Item, ellipsis_width: f64, rtl: bool, hyphen: ?Item };
        var placed: std.ArrayList(Placed) = .empty;
        defer {
            for (placed.items) |line| self.allocator.free(line.runs);
            placed.deinit(self.allocator);
        }
        var widest: f64 = 0;
        for (lines) |line| {
            var end = line.end;
            // Trailing spaces do not take part in the visible width.
            while (end > line.start and (self.isSpace(end - 1) or self.text[end - 1] == '\n')) end -= 1;
            var ellipsis_item: ?Item = null;
            var ellipsis_width: f64 = 0;
            if (line.ellipsis) {
                const near = self.itemAt(if (end > line.start) previousStart(self.text, end) else line.start) orelse self.items.items[0];
                const info = try self.ellipsisItem(near);
                self.allocator.free(info.glyphs);
                ellipsis_item = info.item;
                ellipsis_width = info.width;
                if (limit) |w| {
                    while (end > line.start and self.width(line.start, end) + ellipsis_width > w) end = previousStart(self.text, end);
                    // Pango keeps a space before the ellipsis.
                }
            }
            var runs: std.ArrayList(Run) = .empty;
            errdefer runs.deinit(self.allocator);
            var ascent: f64 = 0;
            var descent: f64 = 0;
            for (self.items.items) |item| {
                const s = @max(item.start, line.start);
                const e = @min(item.end, end);
                if (s >= e) continue;
                if (self.text[s] == '\n') continue;
                try runs.append(self.allocator, .{ .item = item, .start = s, .end = e });
            }
            for (runs.items) |r| {
                r.item.face.configure(r.item.size, self.points(r.item.size), r.item.weight);
                const m = r.item.face.extents();
                ascent = @max(ascent, m[0]);
                descent = @max(descent, m[1]);
            }
            if (runs.items.len == 0) {
                const near = self.itemAt(line.start) orelse self.items.items[0];
                near.face.configure(near.size, self.points(near.size), near.weight);
                const m = near.face.extents();
                ascent = m[0];
                descent = m[1];
            }
            // Reorder runs visually: reverse sequences from the highest level down to the lowest odd level.
            var max_level: u8 = 0;
            var min_odd: u8 = 255;
            for (runs.items) |r| {
                max_level = @max(max_level, r.item.level);
                if (r.item.level % 2 == 1) min_odd = @min(min_odd, r.item.level);
            }
            if (ellipsis_item) |*item| {
                if (runs.items.len > 0) item.level = runs.items[runs.items.len - 1].item.level;
            }
            var level = max_level;
            while (level >= min_odd and level > 0) : (level -= 1) {
                var i: usize = 0;
                while (i < runs.items.len) {
                    if (runs.items[i].item.level < level) {
                        i += 1;
                        continue;
                    }
                    var j = i;
                    while (j < runs.items.len and runs.items[j].item.level >= level) j += 1;
                    std.mem.reverse(Run, runs.items[i..j]);
                    i = j;
                }
            }
            const rtl = self.paragraph_rtl[line.start];
            // Pango gives an ellipsized line the full layout width.
            var hyphen_item: ?Item = null;
            var hyphen_width: f64 = 0;
            if (line.hyphen and end > line.start) {
                const near = self.itemAt(previousStart(self.text, end)) orelse self.items.items[0];
                const info = try self.symbolItem(near, hyphen_symbol);
                self.allocator.free(info.glyphs);
                hyphen_item = info.item;
                hyphen_width = info.width;
            }
            // Pango gives an ellipsized line the full layout width.
            const line_width = if (ellipsis_item != null and limit != null) limit.? else self.width(line.start, end) + ellipsis_width + hyphen_width;
            widest = @max(widest, line_width);
            try placed.ensureUnusedCapacity(self.allocator, 1);
            placed.appendAssumeCapacity(.{ .runs = try runs.toOwnedSlice(self.allocator), .width = line_width, .ascent = ascent, .descent = descent, .ellipsis = ellipsis_item, .ellipsis_width = ellipsis_width, .rtl = rtl, .hyphen = hyphen_item });
        }
        const box = limit orelse widest;
        for (placed.items, 0..) |line, index| {
            const natural = line.ascent + line.descent;
            const height = if (self.options.line_height) |h| @as(f64, @floatFromInt(h)) else natural;
            const extra = height - natural;
            const baseline = @round(y + extra / 2 + line.ascent);
            // Masks are positioned against the truncated baseline, as pango_layout_get_baseline() / PANGO_SCALE was.
            if (index == 0) self.baseline = @trunc(y + extra / 2 + line.ascent);
            var alignment = self.options.alignment;
            if (line.rtl) alignment = switch (alignment) {
                .left => .right,
                .right => .left,
                .center => .center,
            };
            var x: f64 = switch (alignment) {
                .left => 0,
                .center => @floor((box - line.width) / 2 + 0.5),
                .right => box - line.width,
            };
            self.logical_left = @min(self.logical_left, x);
            self.logical_width = @max(self.logical_width, x + line.width);
            // An ellipsis in a right-to-left line sits at its visual start.
            const ellipsis_first = line.ellipsis != null and line.ellipsis.?.level % 2 == 1;
            if (ellipsis_first) x = try self.placeEllipsis(line.ellipsis.?, x, baseline);
            for (line.runs) |r| {
                const shaped = try self.shape(r.item, r.start, r.end);
                defer self.allocator.free(shaped);
                const start_x = x;
                for (shaped) |position| {
                    try self.glyphs.append(self.allocator, .{
                        .face = r.item.face,
                        .id = position.id,
                        .x = x + snap(position.x_offset),
                        .y = baseline - snap(position.y_offset),
                        .size = r.item.size,
                        .weight = r.item.weight,
                        .points = self.points(r.item.size),
                    });
                    x += snap(position.x_advance);
                }
                if (r.item.style.underline or r.item.style.strike) {
                    const thickness = @max(1, @round(r.item.size / 14));
                    if (r.item.style.underline) try self.decorations.append(self.allocator, .{ .x = start_x, .width = x - start_x, .y = baseline + @max(1, @round(r.item.size / 10)), .thickness = thickness });
                    if (r.item.style.strike) try self.decorations.append(self.allocator, .{ .x = start_x, .width = x - start_x, .y = baseline - @round(r.item.size * 0.3), .thickness = thickness });
                }
            }
            if (line.ellipsis != null and !ellipsis_first) x = try self.placeEllipsis(line.ellipsis.?, x, baseline);
            if (line.hyphen) |near| x = try self.placeSymbol(near, hyphen_symbol, x, baseline);
            y += height;
        }
        self.logical_height = y;
        if (self.logical_left == std.math.inf(f64)) self.logical_left = 0;
    }

    fn placeEllipsis(self: *Layout, near: Item, start: f64, baseline: f64) !f64 {
        return self.placeSymbol(near, "\u{2026}", start, baseline);
    }

    fn placeSymbol(self: *Layout, near: Item, symbol: []const u8, start: f64, baseline: f64) !f64 {
        const info = try self.symbolItem(near, symbol);
        defer self.allocator.free(info.glyphs);
        var x = start;
        for (info.glyphs) |p| {
            try self.glyphs.append(self.allocator, .{ .face = info.item.face, .id = p.id, .x = x + snap(p.x_offset), .y = baseline - snap(p.y_offset), .size = info.item.size, .weight = info.item.weight, .points = self.points(info.item.size) });
            x += snap(p.x_advance);
        }
        return x;
    }

    fn itemAt(self: *const Layout, offset: usize) ?Item {
        for (self.items.items) |item| if (offset >= item.start and offset < item.end) return item;
        return null;
    }

    fn mask(self: *Layout) !Mask {
        const allocator = self.allocator;
        // Glyphs are drawn at whole-pixel pen positions, as FreeType renders them.
        const Placed = struct { bitmap: Bitmap, x: i32, y: i32 };
        var placed: std.ArrayList(Placed) = .empty;
        defer placed.deinit(allocator);
        var left: i32 = std.math.maxInt(i32);
        var top: i32 = std.math.maxInt(i32);
        var right: i32 = std.math.minInt(i32);
        var bottom: i32 = std.math.minInt(i32);
        for (self.glyphs.items) |g| {
            g.face.configure(g.size, g.points, g.weight);
            const bitmap = self.renderer.glyph(g.face, g.id) orelse continue;
            if (bitmap.width == 0 or bitmap.height == 0) continue;
            const x: i32 = @as(i32, @intFromFloat(@round(g.x))) + bitmap.left;
            const y: i32 = @as(i32, @intFromFloat(@round(g.y))) - bitmap.top;
            try placed.append(allocator, .{ .bitmap = bitmap, .x = x, .y = y });
            left = @min(left, x);
            top = @min(top, y);
            right = @max(right, x + @as(i32, @intCast(bitmap.width)));
            bottom = @max(bottom, y + @as(i32, @intCast(bitmap.height)));
        }
        for (self.decorations.items) |d| {
            const x0: i32 = @intFromFloat(@round(d.x));
            const x1: i32 = @intFromFloat(@round(d.x + d.width));
            const y0: i32 = @intFromFloat(@round(d.y));
            left = @min(left, x0);
            right = @max(right, x1);
            top = @min(top, y0);
            bottom = @max(bottom, y0 + @as(i32, @intFromFloat(d.thickness)));
        }
        const origin: i32 = if (self.options.origin == .baseline) @intFromFloat(self.baseline) else 0;
        const result_base: Mask = .{
            .pixels = &.{},
            .width = 0,
            .height = 0,
            .left = 0,
            .top = 0,
            // Like pango_layout_get_pixel_extents, logical extents round outward.
            .logical_height = @intFromFloat(@ceil(self.logical_height - 1e-6)),
            .logical_width = @intFromFloat(@max(0, @ceil(self.logical_width - 1e-6) - @floor(self.logical_left))),
            .ellipsized = self.ellipsized,
        };
        if (right <= left or bottom <= top) {
            var empty = result_base;
            empty.pixels = try allocator.alloc(u8, 0);
            return empty;
        }
        const w: u32 = @intCast(right - left);
        const h: u32 = @intCast(bottom - top);
        if (w > 32768 or h > 4096 or @as(u64, w) * h > 16 * 1024 * 1024) return error.TextTooLarge;
        const pixels = try allocator.alloc(u8, @as(usize, w) * h);
        @memset(pixels, 0);
        for (placed.items) |p| {
            const bx: usize = @intCast(p.x - left);
            const by: usize = @intCast(p.y - top);
            for (0..p.bitmap.height) |row| {
                const out = pixels[(by + row) * w + bx ..][0..p.bitmap.width];
                for (out, p.bitmap.pixels[row * p.bitmap.width ..][0..p.bitmap.width]) |*dst, src| dst.* = @intCast(@min(255, @as(u16, dst.*) + src));
            }
        }
        for (self.decorations.items) |d| {
            const x0: usize = @intCast(@as(i32, @intFromFloat(@round(d.x))) - left);
            const x1: usize = @intCast(@as(i32, @intFromFloat(@round(d.x + d.width))) - left);
            const y0: usize = @intCast(@as(i32, @intFromFloat(@round(d.y))) - top);
            for (0..@as(usize, @intFromFloat(d.thickness))) |row| if (y0 + row < h) @memset(pixels[(y0 + row) * w + x0 .. (y0 + row) * w + x1], 255);
        }
        var result = result_base;
        result.pixels = pixels;
        result.width = w;
        result.height = h;
        result.left = left;
        result.top = top - origin;
        return result;
    }
};

test "variable font weight changes native glyph coverage" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    var renderer: Renderer = .{ .resources = &resources };
    defer renderer.deinit();
    const regular = try renderer.renderLayout(std.testing.allocator, "Build complete", .{ .size = 14.666, .origin = .top });
    defer regular.deinit(std.testing.allocator);
    const bold = try renderer.renderLayout(std.testing.allocator, "Build complete", .{ .font = "Adwaita Sans Bold", .size = 14.666, .origin = .top });
    defer bold.deinit(std.testing.allocator);
    var regular_coverage: u64 = 0;
    for (regular.pixels) |value| regular_coverage += value;
    var bold_coverage: u64 = 0;
    for (bold.pixels) |value| bold_coverage += value;
    try std.testing.expect(bold_coverage > regular_coverage * 12 / 10);
}

test "text masks preserve Unicode, physical scale, baseline and empty strings" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    var renderer: Renderer = .{ .resources = &resources };
    defer renderer.deinit();
    const allocator = std.testing.allocator;
    const small = try renderer.render(allocator, "Adwaita Sans Bold", 11, "300 × 180 東京");
    defer small.deinit(allocator);
    const large = try renderer.render(allocator, "Adwaita Sans Bold", 22, "300 × 180 東京");
    defer large.deinit(allocator);
    try std.testing.expect(small.width > 0 and small.height > 0 and small.top < 0);
    try std.testing.expect(std.mem.indexOfNone(u8, small.pixels, &.{0}) != null);
    try std.testing.expect(large.width > small.width and large.height > small.height);
    const empty = try renderer.render(allocator, "Adwaita Sans Bold", 11, "");
    defer empty.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty.pixels.len);
    try std.testing.expectError(error.InvalidText, renderer.render(allocator, "Adwaita Sans", 0, "text"));
    try std.testing.expectError(error.InvalidText, renderer.render(allocator, "Adwaita Sans", 11, "\xff"));
}

test "bounded text masks center short labels and ellipsize Unicode at both scales" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    var renderer: Renderer = .{ .resources = &resources };
    defer renderer.deinit();
    const allocator = std.testing.allocator;
    for ([_]u32{ 1, 2 }) |scale| {
        const short = try renderer.renderLayout(allocator, "X", .{ .size = 14.6666666667 * @as(f64, @floatFromInt(scale)), .width = 200 * scale, .alignment = .center, .ellipsize = true, .origin = .top });
        defer short.deinit(allocator);
        try std.testing.expect(short.left > @as(i32, @intCast(80 * scale)));
        try std.testing.expect(short.width < 40 * scale);
        try std.testing.expect(short.top >= 0);
        const long = try renderer.renderLayout(allocator, "A long window title — 東京 نافذة 🌍", .{ .size = 14.6666666667 * @as(f64, @floatFromInt(scale)), .width = 80 * scale, .alignment = .center, .ellipsize = true, .origin = .top });
        defer long.deinit(allocator);
        try std.testing.expect(long.width > 0 and long.width <= 82 * scale);
        try std.testing.expect(long.height > 0);
        try std.testing.expect(long.ellipsized);
    }
}

test "wrapped text masks preserve markup and fall back to literal invalid markup" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    var renderer: Renderer = .{ .resources = &resources };
    defer renderer.deinit();
    const allocator = std.testing.allocator;
    const options: Renderer.Options = .{ .size = 15, .width = 100, .lines = 3, .ellipsize = true, .markup = true, .origin = .top };
    const wrapped = try renderer.renderLayout(allocator, "<b>Hello 東京</b> world. More text wraps onto several lines, with an ellipsis after the third line and no visible markup delimiters.", options);
    defer wrapped.deinit(allocator);
    try std.testing.expect(wrapped.ellipsized);
    try std.testing.expect(wrapped.logical_height > 35 and wrapped.logical_height < 80);
    const invalid = try renderer.renderLayout(allocator, "<broken markup", options);
    defer invalid.deinit(allocator);
    var literal_options = options;
    literal_options.markup = false;
    const literal = try renderer.renderLayout(allocator, "<broken markup", literal_options);
    defer literal.deinit(allocator);
    try std.testing.expectEqualSlices(u8, literal.pixels, invalid.pixels);
}

test "font descriptions, markup spans and bidi levels" {
    const bold = parseDescription("Adwaita Sans Bold Italic 11");
    try std.testing.expectEqualStrings("Adwaita Sans", bold.family);
    try std.testing.expectEqual(@as(f64, 700), bold.weight);
    try std.testing.expect(bold.italic);
    try std.testing.expectEqualStrings("monospace", parseDescription("monospace").family);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try parseMarkup(arena.allocator(), "a <b>b&amp;</b><span weight='light' size='larger'>c</span>&#x41;");
    try std.testing.expectEqualStrings("a b&cA", parsed.text);
    try std.testing.expectEqual(@as(usize, 2), parsed.spans.len);
    try std.testing.expectEqual(@as(?f64, 700), parsed.spans[0].style.weight);
    try std.testing.expectError(error.InvalidMarkup, parseMarkup(arena.allocator(), "<b>open"));
    try std.testing.expectError(error.InvalidMarkup, parseMarkup(arena.allocator(), "<blink>x</blink>"));
    const classes = [_]Class{ .l, .neutral, .r, .neutral, .r, .neutral, .en };
    var levels: [classes.len]u8 = undefined;
    resolveLevels(&classes, &levels, 0);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 1, 1, 1, 1, 2 }, &levels);
}

test "markup weights outside the CSS range fall back to normal" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "-5", "nan", "inf", "100000" }) |weight| {
        const markup = try std.fmt.allocPrint(arena.allocator(), "<span weight='{s}'>x</span>", .{weight});
        const parsed = try parseMarkup(arena.allocator(), markup);
        try std.testing.expectEqual(@as(?f64, 400), parsed.spans[0].style.weight);
    }
}

test "renderLayout frees everything when an allocation fails" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, &test_environment);
    defer resources.deinit();
    var renderer: Renderer = .{ .resources = &resources };
    defer renderer.deinit();
    // Markup, mixed directions, wrapping with hyphens, decorations and an ellipsis.
    const text = "<b>Bold</b> <u>underlined</u> <s>struck</s> \u{645}\u{631}\u{62D}\u{628}\u{627} unbreakablewordthatmustsplit\nsecond line\nthird";
    const options: Renderer.Options = .{ .size = 14, .markup = true, .width = 90, .lines = 3, .ellipsize = true };
    // The renderer's font and glyph caches outlive layouts; fill them first.
    const warm = try renderer.renderLayout(std.testing.allocator, text, options);
    warm.deinit(std.testing.allocator);
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn render(allocator: std.mem.Allocator, owner: *Renderer, value: []const u8, layout_options: Renderer.Options) !void {
            const result = try owner.renderLayout(allocator, value, layout_options);
            result.deinit(allocator);
        }
    }.render, .{ &renderer, text, options });
}

test "the renderer caches free everything whichever allocation fails" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, &test_environment);
    defer resources.deinit();
    // The catalog is loaded once per process; only the renderer's own caches
    // are filled through the failing allocator below.
    _ = resources.fontCatalog();
    const text = "<b>Bold</b> \u{645}\u{631}\u{62D}\u{628}\u{627} text";
    const options: Renderer.Options = .{ .size = 14, .markup = true };
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = index });
        resources.allocator = failing.allocator();
        defer resources.allocator = std.testing.allocator;
        var renderer: Renderer = .{ .resources = &resources };
        defer renderer.deinit();
        // A face or glyph that cannot be cached is skipped, so the call may
        // succeed or fail; either way nothing may leak.
        if (renderer.renderLayout(failing.allocator(), text, options)) |result| result.deinit(failing.allocator()) else |_| {}
        if (!failing.has_induced_failure) break;
    }
    try std.testing.expect(index > 10);
}
