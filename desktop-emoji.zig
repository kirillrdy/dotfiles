//! The emoji picker: a searchable grid that types the chosen emoji into the
//! window that had the keyboard. Its list and pictures are built by
//! tools/emoji-data.py from Unicode, CLDR and Noto Color Emoji.
const std = @import("std");
const testing = @import("desktop-testing.zig");
const mainloop = @import("desktop-loop");
const raster = @import("desktop-raster.zig");
const text = @import("desktop-text.zig");
const decode = @import("desktop-decode.zig");
const popup = @import("desktop-popup.zig");
const wire = @import("desktop-surface.zig");
const keys = @import("desktop-keyboard.zig").keys;
const Entry = @import("desktop-password-entry.zig").Entry;
const Mapped = @import("desktop-opentype.zig").Mapped;
const Desk = @import("desktop-compositor.zig").Desk;
const Resources = @import("desktop-resources.zig").Resources;

const directory: []const u8 = @import("options").EMOJI_DIR orelse "/usr/share/desktop-emoji";

const Emoji = struct { text: []const u8, name: []const u8, keywords: []const u8, picture: []const u8 };

const Catalog = struct {
    list: Mapped,
    images: Mapped,
    emoji: []Emoji,

    fn load(allocator: std.mem.Allocator, io: std.Io) !Catalog {
        const list = Mapped.open(io, directory ++ "/list") orelse return error.EmojiListUnavailable;
        errdefer list.close();
        const images = Mapped.open(io, directory ++ "/images") orelse return error.EmojiImagesUnavailable;
        errdefer images.close();
        var emoji: std.ArrayList(Emoji) = .empty;
        errdefer emoji.deinit(allocator);
        var lines = std.mem.tokenizeScalar(u8, list.bytes, '\n');
        while (lines.next()) |line| {
            var fields: [5][]const u8 = undefined;
            var split = std.mem.splitScalar(u8, line, '\t');
            for (&fields) |*field| field.* = split.next() orelse return error.InvalidEmojiList;
            const offset = try std.fmt.parseInt(usize, fields[3], 10);
            const length = try std.fmt.parseInt(usize, fields[4], 10);
            if (offset > images.bytes.len or length > images.bytes.len - offset) return error.InvalidEmojiList;
            try emoji.append(allocator, .{ .text = fields[0], .name = fields[1], .keywords = fields[2], .picture = images.bytes[offset..][0..length] });
        }
        return .{ .list = list, .images = images, .emoji = try emoji.toOwnedSlice(allocator) };
    }

    fn deinit(self: Catalog, allocator: std.mem.Allocator) void {
        allocator.free(self.emoji);
        self.images.close();
        self.list.close();
    }

    /// Fills `out` with the emoji matching every word of `query`, those
    /// matching by name alone first.
    fn search(self: Catalog, allocator: std.mem.Allocator, query: []const u8, out: *std.ArrayList(u32)) !void {
        out.clearRetainingCapacity();
        for ([_]bool{ true, false }) |by_name| for (self.emoji, 0..) |emoji, index| {
            const named = matches(query, emoji.name, "");
            if (named == by_name and (named or matches(query, emoji.name, emoji.keywords))) try out.append(allocator, @intCast(index));
        };
    }
};

fn matches(query: []const u8, name: []const u8, keywords: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    while (words.next()) |word| if (!startsWord(name, word) and !startsWord(keywords, word)) return false;
    return true;
}

fn startsWord(haystack: []const u8, word: []const u8) bool {
    var offset: usize = 0;
    while (std.ascii.findIgnoreCasePos(haystack, offset, word)) |found| : (offset = found + 1) {
        if (found == 0 or !std.ascii.isAlphanumeric(haystack[found - 1])) return true;
    }
    return false;
}

const columns = 9;
const rows = 7;
const cell = 44;
const picture_size = 30;
const padding = 14;
const width = 2 * padding + columns * cell;
const grid_top = padding + 42 + 10;
const grid_height = rows * cell;
const height = grid_top + grid_height + 40;

pub const Picker = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    renderer: text.Renderer,
    entry: *Entry,
    catalog: Catalog,
    visible: std.ArrayList(u32) = .empty,
    /// Pictures decoded since the picker opened, by emoji, at `picture_scale`.
    pictures: std.AutoHashMapUnmanaged(u32, raster.Image) = .empty,
    picture_scale: u32 = 0,
    selected: usize = 0,
    first_row: usize = 0,
    scrolled: f64 = 0,
    pointer: raster.Point = .{ .x = -1, .y = -1 },
    chosen: ?[]const u8 = null,
    host: popup.Host,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources) !*Picker {
        const self = try allocator.create(Picker);
        errdefer allocator.destroy(self);
        const catalog = try Catalog.load(allocator, io);
        errdefer catalog.deinit(allocator);
        const entry = try Entry.create(allocator, io, loop, resources, mainloop.erase(redraw), self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .loop = loop,
            .renderer = .{ .resources = resources },
            .entry = entry,
            .catalog = catalog,
            .host = .{
                .allocator = allocator,
                .io = io,
                .environ = environ,
                .loop = loop,
                .context = self,
                .namespace = "desktop-emoji",
                .paint = mainloop.erase(draw),
                .input = .{ .button = mainloop.erase(button), .motion = mainloop.erase(motion), .scroll = mainloop.erase(scroll), .symbol = mainloop.erase(key), .text = mainloop.erase(commit), .focus = mainloop.erase(focusChanged) },
                .dismiss = mainloop.erase(dismissed),
                .partial = true,
            },
        };
        entry.makePublic();
        entry.rect = .{ .x = padding, .y = padding, .width = width - 2 * padding, .height = 42 };
        return self;
    }

    pub fn destroy(self: *Picker) void {
        self.host.deinit();
        self.entry.destroy();
        self.clearPictures();
        self.pictures.deinit(self.allocator);
        self.visible.deinit(self.allocator);
        self.catalog.deinit(self.allocator);
        self.renderer.deinit();
        self.allocator.destroy(self);
    }

    pub fn toggle(self: *Picker) !void {
        if (self.host.visible) return self.host.requestHide();
        const desk = self.loop.getShared(Desk, Desk.key) orelse return error.NoCompositorInProcess;
        const center = desk.focusedCenter() orelse return error.NoOutputs;
        self.entry.clear();
        try self.filter();
        self.pointer = .{ .x = -1, .y = -1 };
        self.chosen = null;
        try self.host.prepare(center[0], center[1] - height / 2);
        self.entry.client = self.host.client;
        self.host.place(width, height);
        try self.host.show();
    }

    fn hide(self: *Picker) void {
        self.host.hide();
        self.entry.focus(false);
        self.clearPictures();
    }

    fn dismissed(self: *Picker) void {
        self.hide();
        const value = self.chosen orelse return;
        self.chosen = null;
        // The window has the keyboard again once the compositor sees the picker gone.
        if (self.host.client) |client| client.roundtrip();
        const desk = self.loop.getShared(Desk, Desk.key) orelse return;
        if (!desk.typeText(value)) std.log.warn("emoji: no window to type into", .{});
    }

    fn clearPictures(self: *Picker) void {
        var images = self.pictures.valueIterator();
        while (images.next()) |image| self.allocator.free(image.pixels);
        self.pictures.clearRetainingCapacity();
    }

    fn redraw(self: *Picker) void {
        self.host.redraw();
    }

    fn filter(self: *Picker) !void {
        self.selected = 0;
        self.first_row = 0;
        self.scrolled = 0;
        try self.catalog.search(self.allocator, self.entry.buffer.value(), &self.visible);
    }

    fn filterChanged(self: *Picker) void {
        self.filter() catch |err| std.log.err("emoji search: {s}", .{@errorName(err)});
        self.redraw();
    }

    fn choose(self: *Picker, index: usize) void {
        if (index >= self.visible.items.len) return;
        self.chosen = self.catalog.emoji[self.visible.items[index]].text;
        self.host.requestHide();
    }

    fn select(self: *Picker, index: usize) void {
        self.selected = @min(index, self.visible.items.len -| 1);
        const row = self.selected / columns;
        self.first_row = std.math.clamp(self.first_row, row -| (rows - 1), row);
        self.redraw();
    }

    fn lastFirstRow(self: *const Picker) usize {
        return (self.visible.items.len + columns - 1) / columns -| rows;
    }

    fn hit(self: *const Picker, point: raster.Point) ?usize {
        const grid: raster.Rect = .{ .x = padding, .y = grid_top, .width = columns * cell, .height = grid_height };
        if (!grid.contains(point.x, point.y)) return null;
        const column = @min(columns - 1, @as(usize, @intFromFloat((point.x - grid.x) / cell)));
        const row = @min(rows - 1, @as(usize, @intFromFloat((point.y - grid.y) / cell)));
        const index = (self.first_row + row) * columns + column;
        return if (index < self.visible.items.len) index else null;
    }

    fn focusChanged(self: *Picker, _: *wire.Surface, focused: bool) void {
        self.entry.focus(focused);
    }

    fn button(self: *Picker, _: *wire.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
        if (!self.host.acceptButton(code, pressed, x, y) or !pressed) return;
        const point = self.host.point(x, y);
        if (self.hit(point)) |index| self.choose(index) else if (self.entry.rect.contains(point.x, point.y)) self.entry.point(point.x, false);
    }

    fn motion(self: *Picker, _: *wire.Surface, x: f64, y: f64) void {
        if (!self.host.active()) return;
        self.pointer = self.host.point(x, y);
        const index = self.hit(self.pointer) orelse return;
        if (index != self.selected) self.select(index);
    }

    fn scroll(self: *Picker, _: *wire.Surface, axis: u32, amount: f64) void {
        if (!self.host.active() or axis != 0) return;
        self.scrolled += amount;
        const step: i64 = @intFromFloat(@trunc(self.scrolled / 15));
        if (step == 0) return;
        self.scrolled -= @as(f64, @floatFromInt(step)) * 15;
        self.first_row = @intCast(std.math.clamp(@as(i64, @intCast(self.first_row)) + step, 0, @as(i64, @intCast(self.lastFirstRow()))));
        // The selection stays on screen: under the pointer, or in the nearest row.
        const row = std.math.clamp(self.selected / columns, self.first_row, self.first_row + rows - 1);
        self.select(self.hit(self.pointer) orelse row * columns + self.selected % columns);
    }

    fn key(self: *Picker, _: *wire.Surface, symbol: u32, modifiers: u32, pressed: bool) bool {
        if (!pressed or !self.host.active()) return true;
        if (modifiers == 0) {
            switch (@as(i32, @bitCast(symbol))) {
                keys.Escape => self.host.requestHide(),
                keys.Return, keys.KP_Enter => self.choose(self.selected),
                keys.Left => self.select(self.selected -| 1),
                keys.Right => self.select(self.selected + 1),
                keys.Up => if (self.selected >= columns) self.select(self.selected - columns),
                keys.Down => self.select(self.selected + columns),
                keys.Page_Up => self.select(if (self.selected >= rows * columns) self.selected - rows * columns else self.selected % columns),
                keys.Page_Down => self.select(self.selected + rows * columns),
                else => return self.edit(symbol, modifiers),
            }
            return true;
        }
        return self.edit(symbol, modifiers);
    }

    fn edit(self: *Picker, symbol: u32, modifiers: u32) bool {
        const before = self.entry.buffer.len;
        if (!self.entry.key(symbol, modifiers)) return false;
        if (self.entry.buffer.len != before) self.filterChanged();
        return true;
    }

    fn commit(self: *Picker, _: *wire.Surface, value: []const u8) void {
        if (!self.host.active()) return;
        self.entry.insert(value) catch return;
        self.filterChanged();
    }

    fn picture(self: *Picker, index: u32, scale: u32) ?raster.Image {
        if (self.picture_scale != scale) self.clearPictures();
        self.picture_scale = scale;
        if (self.pictures.get(index)) |image| return image;
        const image = decode.bytes(self.allocator, self.catalog.emoji[index].picture, picture_size * scale) orelse return null;
        self.pictures.put(self.allocator, index, image) catch {
            self.allocator.free(image.pixels);
            return null;
        };
        return image;
    }

    fn draw(self: *Picker, target: wire.Pixels) void {
        self.paint(target) catch |err| std.log.err("emoji render: {s}", .{@errorName(err)});
    }

    fn paint(self: *Picker, target: wire.Pixels) !void {
        const scale = self.host.surface.?.buffer_scale;
        try self.paintView(try self.host.canvas(width, height), scale);
        try self.host.blit(target);
    }

    fn paintView(self: *Picker, view: raster.Buffer, scale: u32) !void {
        @memset(view.pixels, 0);
        const canvas: raster.Canvas = .{ .target = view, .scale = @floatFromInt(scale) };
        const panel: raster.Rect = .{ .x = 0, .y = 0, .width = width, .height = height };
        canvas.draw(&.{panel.shape(18)}, raster.hex(0x36363a));
        canvas.draw(&.{(raster.Rect{ .x = 0.5, .y = 0.5, .width = width - 1, .height = height - 1 }).stroke(17.5, 1)}, raster.Color.rgb(0xffffff, 0.08));
        try self.entry.paint(view, scale);
        if (self.entry.buffer.len == 0) try self.label(canvas, "Search emoji", .{ .x = padding + 14, .y = padding, .width = width - 2 * padding - 28, .height = 42 }, false, 0x929296);

        const start = self.first_row * columns;
        const shown = self.visible.items[@min(start, self.visible.items.len)..@min(start + rows * columns, self.visible.items.len)];
        for (shown, 0..) |index, position| {
            const x: f64 = @floatFromInt(padding + position % columns * cell);
            const y: f64 = @floatFromInt(grid_top + position / columns * cell);
            if (start + position == self.selected) canvas.draw(&.{(raster.Rect{ .x = x + 1, .y = y + 1, .width = cell - 2, .height = cell - 2 }).shape(10)}, raster.hex(0x5f5f63));
            const image = self.picture(index, scale) orelse continue;
            @import("desktop-image.zig").blit(canvas, image, .{ .x = x + (cell - picture_size) / 2, .y = y + (cell - picture_size) / 2, .width = picture_size, .height = picture_size });
        }
        const footer: raster.Rect = .{ .x = padding, .y = grid_top + grid_height, .width = width - 2 * padding, .height = 40 };
        const name = if (self.visible.items.len == 0) "No emoji found" else self.catalog.emoji[self.visible.items[self.selected]].name;
        try self.label(canvas, name, footer, true, 0xffffff);
    }

    fn label(self: *Picker, canvas: raster.Canvas, value: []const u8, rect: raster.Rect, centered: bool, color: u32) !void {
        const mask = try self.renderer.renderLayout(self.allocator, value, .{ .size = 14.666, .scale = canvas.scale, .width = @intFromFloat(rect.width * canvas.scale), .alignment = if (centered) .center else .left, .ellipsize = true, .origin = .top });
        defer mask.deinit(self.allocator);
        mask.paint(canvas, rect.x, rect.y + (rect.height - @as(f64, @floatFromInt(mask.logical_height)) / canvas.scale) / 2, raster.hex(color));
    }
};

test "emoji are found by the starts of words, names before keywords" {
    if (@import("options").EMOJI_DIR == null) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const catalog = try Catalog.load(allocator, std.testing.io);
    defer catalog.deinit(allocator);
    var found: std.ArrayList(u32) = .empty;
    defer found.deinit(allocator);
    try catalog.search(allocator, "", &found);
    try std.testing.expectEqual(catalog.emoji.len, found.items.len);
    for ([_][2][]const u8{ .{ "Thumbs UP", "👍" }, .{ "grin", "😀" }, .{ "heart fire", "❤️‍🔥" }, .{ "austral", "🇦🇺" }, .{ "lol", "😂" } }) |case| {
        try catalog.search(allocator, case[0], &found);
        const listed = for (found.items) |index| {
            if (std.mem.eql(u8, catalog.emoji[index].text, case[1])) break true;
        } else false;
        try std.testing.expect(listed);
    }
    try catalog.search(allocator, "thumbs up", &found);
    try std.testing.expectEqualStrings("👍", catalog.emoji[found.items[0]].text);
    try catalog.search(allocator, "humbs", &found);
    try std.testing.expectEqual(@as(usize, 0), found.items.len);
}

test "the emoji picker paints its pictures and keeps the selection on screen" {
    if (@import("options").EMOJI_DIR == null) return error.SkipZigTest;
    var env: testing.Env = undefined;
    try env.init();
    defer env.deinit();
    const allocator = std.testing.allocator;
    const picker = try Picker.create(allocator, std.testing.io, &env.map, &env.loop, &env.resources);
    defer picker.destroy();
    try picker.filter();
    for ([_]u32{ 1, 2 }) |scale| {
        const pixels = try allocator.alloc(u32, width * height * scale * scale);
        defer allocator.free(pixels);
        try picker.paintView(.{ .pixels = pixels, .width = width * scale, .height = height * scale }, scale);
        // The grinning face is yellow.
        const middle = pixels[(grid_top + cell / 4) * scale * width * scale + (padding + cell / 2) * scale];
        try std.testing.expect(middle >> 16 & 0xff > 200 and middle & 0xff < 150);
        try std.testing.expectEqual(@as(u32, columns * rows), picker.pictures.count());
    }
    picker.select(picker.visible.items.len + 100);
    try std.testing.expectEqual(picker.visible.items.len - 1, picker.selected);
    try std.testing.expectEqual(picker.lastFirstRow(), picker.first_row);
    try std.testing.expectEqual(@as(?usize, picker.first_row * columns + 1), picker.hit(.{ .x = padding + cell + 5, .y = grid_top + 5 }));
    picker.select(0);
    try std.testing.expectEqual(@as(usize, 0), picker.first_row);
}
