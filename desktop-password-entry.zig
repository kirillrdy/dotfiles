//! Locked native entry. Masked responses never enter text layouts; PAM can opt into echo.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const linux = std.os.linux;
const keyboard = @import("desktop-keyboard.zig");
const mainloop = @import("desktop-loop.zig");
const raster = @import("desktop-raster.zig");
const text = @import("desktop-text.zig");
const Resources = @import("desktop-resources.zig").Resources;
pub const Buffer = struct {
    pub const capacity = 4096;
    bytes: [capacity:0]u8 = @splat(0),
    len: usize = 0,
    cursor: usize = 0,
    anchor: usize = 0,
    pages: std.mem.Allocator = undefined,

    /// `pages` must hand out whole pages, such as std.heap.page_allocator:
    /// separate pages avoid unlocking another allocation on teardown.
    pub fn create(pages: std.mem.Allocator) !*Buffer {
        const self = try pages.create(Buffer);
        errdefer pages.destroy(self);
        std.debug.assert(std.mem.isAligned(@intFromPtr(self), std.heap.pageSize()));
        if (linux.mlock(@ptrCast(self), @sizeOf(Buffer)) != 0) return error.SecretMemoryLockFailed;
        self.* = .{ .pages = pages };
        return self;
    }
    pub fn destroy(self: *Buffer) void {
        const pages = self.pages;
        std.crypto.secureZero(u8, std.mem.asBytes(self));
        _ = linux.munlock(@ptrCast(self), @sizeOf(Buffer));
        pages.destroy(self);
    }
    pub fn clear(self: *Buffer) void {
        std.crypto.secureZero(u8, &self.bytes);
        self.len = 0;
        self.cursor = 0;
        self.anchor = 0;
    }
    pub fn value(self: *const Buffer) []const u8 {
        return self.bytes[0..self.len];
    }
    pub const slice = value;
    pub fn valueZ(self: *const Buffer) [:0]const u8 {
        return self.bytes[0..self.len :0];
    }
    pub fn charCount(self: *const Buffer) usize {
        return self.characters(self.len);
    }
    pub fn append(self: *Buffer, value_to_append: []const u8) void {
        self.end(true, false);
        self.insert(value_to_append) catch {};
    }
    pub fn backspace(self: *Buffer) void {
        self.end(true, false);
        self.erase(false, false);
    }
    pub fn selectAll(self: *Buffer) void {
        self.anchor = 0;
        self.cursor = self.len;
    }
    pub fn selected(self: *const Buffer) bool {
        return self.anchor != self.cursor;
    }
    fn previous(self: *const Buffer, offset: usize) usize {
        if (offset == 0) return 0;
        var result = offset - 1;
        while (result > 0 and self.bytes[result] & 0xc0 == 0x80) result -= 1;
        return result;
    }
    fn next(self: *const Buffer, offset: usize) usize {
        if (offset == self.len) return self.len;
        var result = offset + 1;
        while (result < self.len and self.bytes[result] & 0xc0 == 0x80) result += 1;
        return result;
    }
    pub fn move(self: *Buffer, forward: bool, extend: bool, word: bool) void {
        if (!extend and self.selected()) self.cursor = if (forward) @max(self.cursor, self.anchor) else @min(self.cursor, self.anchor) else {
            var position = if (forward) self.next(self.cursor) else self.previous(self.cursor);
            if (word) {
                while (position > 0 and position < self.len and self.bytes[position] != ' ' and self.bytes[position] != '\t') position = if (forward) self.next(position) else self.previous(position);
            }
            self.cursor = position;
        }
        if (!extend) self.anchor = self.cursor;
    }
    pub fn end(self: *Buffer, forward: bool, extend: bool) void {
        self.cursor = if (forward) self.len else 0;
        if (!extend) self.anchor = self.cursor;
    }
    pub fn insert(self: *Buffer, value_to_insert: []const u8) !void {
        if (!std.unicode.utf8ValidateSlice(value_to_insert) or std.mem.indexOfAny(u8, value_to_insert, "\x00\r\n") != null) return error.InvalidText;
        const start = @min(self.cursor, self.anchor);
        const finish = @max(self.cursor, self.anchor);
        const new_len = self.len - (finish - start) + value_to_insert.len;
        if (new_len > capacity) return error.PasswordTooLong;
        const destination = self.bytes[start + value_to_insert.len .. new_len];
        const tail = self.bytes[finish..self.len];
        if (value_to_insert.len > finish - start) std.mem.copyBackwards(u8, destination, tail) else std.mem.copyForwards(u8, destination, tail);
        @memcpy(self.bytes[start..][0..value_to_insert.len], value_to_insert);
        if (new_len < self.len) std.crypto.secureZero(u8, self.bytes[new_len..self.len]);
        self.len = new_len;
        self.cursor = start + value_to_insert.len;
        self.anchor = self.cursor;
    }
    pub fn erase(self: *Buffer, forward: bool, word: bool) void {
        if (!self.selected()) self.move(forward, true, word);
        self.insert("") catch unreachable;
    }
    pub fn characters(self: *const Buffer, offset: usize) usize {
        var result: usize = 0;
        for (self.bytes[0..offset]) |byte| if (byte & 0xc0 != 0x80) {
            result += 1;
        };
        return result;
    }
    pub fn byteOffset(self: *const Buffer, character: usize) usize {
        var result: usize = 0;
        for (0..character) |_| result = self.next(result);
        return result;
    }
};

pub const Rect = raster.Rect;
pub const Entry = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    buffer: *Buffer,
    client: ?*@import("desktop-surface.zig").Client = null,
    changed: *const fn (?*anyopaque) void,
    data: ?*anyopaque,
    rect: Rect = .{ .x = 0, .y = 0, .width = 400, .height = 42 },
    location: raster.IntRect = .{ .x = 0, .y = 0, .width = 1, .height = 42 },
    focused: bool = false,
    // Echoed PAM challenges and public form fields use visible glyphs.
    // Only explicitly public fields may copy their text to the clipboard.
    echo: bool = false,
    public_text: bool = false,
    dragging: bool = false,
    caret: bool = true,
    blink: u32 = 0,
    preedit_count: usize = 0,
    composition: Buffer = .{},
    composition_cursor: usize = 0,
    composition_caret: bool = true,
    first: usize = 0,
    advance: f64 = 10,
    text_offset: f64 = 0,
    text_scale: u32 = 1,
    renderer: text.Renderer,
    bullet: ?text.Mask = null,
    scale: u32 = 0,
    refs: usize = 1,
    revision: u64 = 0,
    dead: bool = false,

    pub fn create(a: std.mem.Allocator, io: std.Io, loop: *mainloop.MainLoop, resources: *Resources, changed: *const fn (?*anyopaque) void, data: ?*anyopaque) !*Entry {
        const self = try a.create(Entry);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .io = io, .loop = loop, .renderer = .{ .resources = resources }, .buffer = try Buffer.create(resources.secret_pages), .changed = changed, .data = data };
        return self;
    }
    pub fn makePublic(self: *Entry) void {
        self.echo = true;
        self.public_text = true;
    }
    pub fn setPreedit(self: *Entry, value: []const u8) void {
        self.preedit(value, -1);
    }
    pub fn preedit(self: *Entry, value: []const u8, cursor: i32) void {
        var replacement: Buffer = .{};
        replacement.insert(value) catch return;
        if (cursor < -1 or cursor > value.len) return;
        if (cursor >= 0 and cursor < value.len and value[@intCast(cursor)] & 0xc0 == 0x80) return;
        self.composition = replacement;
        self.composition_cursor = if (cursor < 0) value.len else @intCast(cursor);
        self.composition_caret = cursor >= 0;
        self.preedit_count = replacement.characters(replacement.len);
        self.notify();
    }
    pub fn presentation(self: *Entry) Buffer {
        var buffer = self.buffer.*;
        if (self.composition.len > 0) {
            const start = @min(buffer.cursor, buffer.anchor);
            buffer.insert(self.composition.value()) catch return self.buffer.*;
            buffer.cursor = start + self.composition_cursor;
            buffer.anchor = buffer.cursor;
        }
        return buffer;
    }
    pub fn focus(self: *Entry, focused: bool) void {
        if (self.focused == focused or self.dead) return;
        self.focused = focused;
        if (focused) {
            self.blink = self.loop.timeout(500, self, tick);
        } else {
            self.resetComposition();
            self.dragging = false;
            if (self.blink != 0) _ = self.loop.remove(self.blink);
            self.blink = 0;
        }
        self.notify();
    }
    fn tick(self: *Entry) bool {
        self.caret = !self.caret;
        self.changed(self.data);
        return true;
    }
    fn notify(self: *Entry) void {
        self.caret = true;
        self.changed(self.data);
    }
    pub fn clear(self: *Entry) void {
        self.buffer.clear();
        self.resetComposition();
        self.first = 0;
        self.text_offset = 0;
        self.revision += 1;
        if (!self.dead) self.notify();
    }
    pub fn insert(self: *Entry, value_to_insert: []const u8) !void {
        try self.buffer.insert(value_to_insert);
        self.revision += 1;
        self.resetComposition();
        self.notify();
    }
    pub fn deleteSurrounding(self: *Entry, before: u32, after: u32) void {
        if (!self.public_text or before > self.buffer.cursor or after > self.buffer.len - self.buffer.cursor) return;
        const start = self.buffer.cursor - before;
        const end = self.buffer.cursor + after;
        const bytes = self.buffer.value();
        if ((start < bytes.len and bytes[start] & 0xc0 == 0x80) or (end < bytes.len and bytes[end] & 0xc0 == 0x80)) return;
        self.buffer.cursor = start;
        self.buffer.anchor = end;
        self.buffer.insert("") catch return;
        self.revision += 1;
        self.notify();
    }
    pub fn key(self: *Entry, symbol: u32, modifiers: keyboard.Modifiers) bool {
        const control = modifiers & keyboard.control != 0;
        const shift = modifiers & keyboard.shift != 0;
        switch (symbol) {
            0xff51, 0xff53 => {
                self.resetComposition();
                self.buffer.move(symbol == 0xff53, shift, control);
            },
            0xff50, 0xff57 => {
                self.resetComposition();
                self.buffer.end(symbol == 0xff57, shift);
            },
            0xff08, 0xffff => {
                self.resetComposition();
                self.buffer.erase(symbol == 0xffff, control);
            },
            'a', 'A' => {
                if (!control) return false;
                self.resetComposition();
                self.buffer.selectAll();
            },
            'u', 'U' => {
                if (!control) return false;
                self.resetComposition();
                self.buffer.end(false, true);
                self.buffer.erase(false, false);
            },
            'k', 'K' => {
                if (!control) return false;
                self.resetComposition();
                self.buffer.end(true, true);
                self.buffer.erase(true, false);
            },
            'w', 'W' => {
                if (!control) return false;
                self.resetComposition();
                self.buffer.erase(false, true);
            },
            'c', 'C', 'x', 'X' => {
                if (!control) return false;
                // Echoed authentication responses still remain private.
                if (!self.public_text or !self.buffer.selected()) return true;
                const device = self.clipboard() orelse return true;
                const start = @min(self.buffer.cursor, self.buffer.anchor);
                const end_offset = @max(self.buffer.cursor, self.buffer.anchor);
                device.copy(self.buffer.bytes[start..end_offset]);
                if (symbol == 'x' or symbol == 'X') self.buffer.erase(false, false);
            },
            'v', 'V' => {
                if (!control) return false;
                self.paste();
                return true;
            },
            0xff63 => {
                if (!shift) return false;
                self.paste();
                return true;
            },
            else => return false,
        }
        self.revision += 1;
        self.notify();
        return true;
    }
    const Paste = struct { entry: *Entry, revision: u64 };
    fn resetComposition(self: *Entry) void {
        self.preedit_count = 0;
        self.composition.clear();
    }
    pub fn clipboard(self: *Entry) ?*@import("desktop-clipboard.zig").Device {
        const client = self.client orelse return null;
        for (client.seats.items) |seat| if (seat.clipboard) |device| return device;
        return null;
    }
    pub fn paste(self: *Entry) void {
        self.resetComposition();
        const device = self.clipboard() orelse return;
        const request = self.allocator.create(Paste) catch return;
        request.* = .{ .entry = self, .revision = self.revision };
        self.refs += 1;
        device.paste(&pasted, request);
    }
    fn pasted(data: ?*anyopaque, value_to_insert: ?[]const u8) void {
        const request: *Paste = @ptrCast(@alignCast(data));
        const self = request.entry;
        defer self.release();
        defer self.allocator.destroy(request);
        if (!self.dead and self.focused and self.revision == request.revision and value_to_insert != null) self.insert(value_to_insert.?) catch {};
    }
    pub fn point(self: *Entry, x: f64, extend: bool) void {
        self.resetComposition();
        if (self.public_text) {
            const position = x - self.rect.x - 12 + self.text_offset;
            var offset: usize = 0;
            var previous: f64 = 0;
            while (offset < self.buffer.len) {
                const next = self.buffer.next(offset);
                const width = self.publicAdvance(next, self.text_scale) catch return;
                if (position < (previous + width) / 2) break;
                previous = width;
                offset = next;
            }
            self.buffer.cursor = offset;
        } else {
            const character: usize = @intFromFloat(@max(0, @round((x - self.rect.x - 12) / self.advance) + @as(f64, @floatFromInt(self.first))));
            self.buffer.cursor = self.buffer.byteOffset(@min(character, self.buffer.characters(self.buffer.len)));
        }
        if (!extend) self.buffer.anchor = self.buffer.cursor;
        self.revision += 1;
        self.notify();
    }
    pub fn paint(self: *Entry, target: raster.Buffer, scale: u32) !void {
        const canvas: raster.Canvas = .{ .target = target, .scale = @floatFromInt(scale) };
        self.paintFrame(canvas);
        if (self.public_text) return self.paintPublic(target, scale);
        if (self.scale != scale) {
            if (self.bullet) |mask| mask.deinit(self.allocator);
            self.bullet = null;
            self.scale = 0;
            self.bullet = try self.renderer.renderLayout(self.allocator, "●", .{ .size = 12 * @as(f64, @floatFromInt(scale)), .dpi = 96 * @as(f64, @floatFromInt(scale)), .origin = .top });
            self.scale = scale;
            self.advance = @as(f64, @floatFromInt(self.bullet.?.logical_width)) / @as(f64, @floatFromInt(scale)) + 2;
        }
        const rect = self.rect;
        const cursor = self.buffer.characters(self.buffer.cursor);
        const anchor = self.buffer.characters(self.buffer.anchor);
        const visible: usize = @intFromFloat(@max(1, @floor((rect.width - 28) / self.advance)));
        const caret_index = cursor + self.preedit_count;
        if (caret_index < self.first) self.first = caret_index;
        if (caret_index >= self.first + visible) self.first = caret_index - visible + 1;
        const total = self.buffer.characters(self.buffer.len) + self.preedit_count;
        const last = @min(total, self.first + visible);
        for (self.first..@max(self.first, last)) |index| {
            const x = rect.x + 12 + @as(f64, @floatFromInt(index - self.first)) * self.advance;
            if (index >= @min(cursor, anchor) and index < @max(cursor, anchor)) canvas.draw(&.{.{ .rounded_rect = .{ .rect = .{ .x = x, .y = rect.y + 9, .width = self.advance, .height = rect.height - 18 }, .radius = 0 } }}, color(0x3584e4));
            var glyph: ?text.Mask = null;
            defer if (glyph) |mask| mask.deinit(self.allocator);
            if (self.echo and index < self.buffer.characters(self.buffer.len)) {
                const start = self.buffer.byteOffset(index);
                const end = self.buffer.byteOffset(index + 1);
                var bytes: [4:0]u8 = @splat(0);
                defer std.crypto.secureZero(u8, &bytes);
                const len = end - start;
                @memcpy(bytes[0..len], self.buffer.bytes[start..end]);
                glyph = try self.renderer.renderLayout(self.allocator, bytes[0..len :0], .{ .font = "monospace", .size = 14.666 * canvas.scale, .dpi = 96 * canvas.scale, .width = @intFromFloat(self.advance * canvas.scale), .lines = 1, .origin = .top });
            }
            const mask = glyph orelse self.bullet.?;
            raster.mask(target, .{ .x = @as(i32, @intFromFloat(x * canvas.scale)) + mask.left, .y = @as(i32, @intFromFloat((rect.y + (rect.height - @as(f64, @floatFromInt(mask.logical_height)) / canvas.scale) / 2) * canvas.scale)) + mask.top, .width = mask.width, .height = mask.height }, mask.pixels, color(0xffffff));
        }
        const caret_x = rect.x + 12 + @as(f64, @floatFromInt(caret_index - self.first)) * self.advance;
        if (self.focused and self.caret) canvas.draw(&.{.{ .line = .{ .start = .{ .x = caret_x, .y = rect.y + 11 }, .end = .{ .x = caret_x, .y = rect.y + rect.height - 11 }, .radius = 0.65 } }}, color(0xffffff));
        const location: raster.IntRect = .{ .x = @intFromFloat(caret_x), .y = @intFromFloat(rect.y), .width = 1, .height = @intFromFloat(rect.height) };
        self.location = location;
    }
    fn paintFrame(self: *const Entry, canvas: raster.Canvas) void {
        const rect = self.rect;
        canvas.draw(&.{.{ .rounded_rect = .{ .rect = .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = rect.height }, .radius = 9 } }}, color(0x242427));
        canvas.draw(&.{.{ .rounded_stroke = .{ .rect = .{ .x = rect.x + 1, .y = rect.y + 1, .width = rect.width - 2, .height = rect.height - 2 }, .radius = 8, .width = if (self.focused) 2 else 1 } }}, color(if (self.focused) 0x78aeed else 0x606066));
    }
    fn publicAdvance(self: *Entry, offset: usize, scale: u32) !f64 {
        const factor: f64 = @floatFromInt(scale);
        var prefix: [Buffer.capacity:0]u8 = @splat(0);
        @memcpy(prefix[0..offset], self.buffer.bytes[0..offset]);
        const mask = try self.renderer.renderLayout(self.allocator, prefix[0..offset :0], .{ .font = "Adwaita Sans", .size = 14.6666666667 * factor, .dpi = 96 * factor, .origin = .top });
        defer mask.deinit(self.allocator);
        return @as(f64, @floatFromInt(mask.logical_width)) / factor;
    }
    fn paintPublic(self: *Entry, target: raster.Buffer, scale: u32) !void {
        const factor: f64 = @floatFromInt(scale);
        self.text_scale = scale;
        const rect = self.rect;
        const cursor = try self.publicAdvance(self.buffer.cursor, scale);
        const anchor = try self.publicAdvance(self.buffer.anchor, scale);
        const available = @max(1, rect.width - 24);
        if (cursor - self.text_offset > available - 1) self.text_offset = @max(0, cursor - available + 1);
        if (cursor < self.text_offset) self.text_offset = cursor;
        if (self.buffer.len == 0) self.text_offset = 0;
        const mask = try self.renderer.renderLayout(self.allocator, self.buffer.valueZ(), .{ .font = "Adwaita Sans", .size = 14.6666666667 * factor, .dpi = 96 * factor, .origin = .top });
        defer mask.deinit(self.allocator);
        const width: u32 = @intFromFloat(available * factor);
        const height: u32 = @intFromFloat(@max(1, rect.height) * factor);
        const pixels = try self.allocator.alloc(u32, @as(usize, width) * height);
        defer self.allocator.free(pixels);
        @memset(pixels, 0);
        const strip: raster.Buffer = .{ .pixels = pixels, .width = width, .height = height };
        const canvas: raster.Canvas = .{ .target = strip, .scale = factor };
        const y = (rect.height - @as(f64, @floatFromInt(mask.logical_height)) / factor) / 2;
        if (self.focused and self.buffer.selected()) canvas.draw(&.{.{ .rounded_rect = .{ .rect = .{ .x = @min(cursor, anchor) - self.text_offset, .y = y, .width = @abs(cursor - anchor), .height = @as(f64, @floatFromInt(mask.logical_height)) / factor }, .radius = 0 } }}, color(0x36577d));
        mask.paint(canvas, -self.text_offset, y, color(0xffffff));
        if (self.focused and self.caret) canvas.draw(&.{.{ .rounded_rect = .{ .rect = .{ .x = cursor - self.text_offset, .y = 7, .width = 1, .height = @max(1, rect.height - 14) }, .radius = 0 } }}, color(0xffffff));
        try raster.blit(target, .{ .pixels = std.mem.sliceAsBytes(pixels), .width = width, .height = height, .stride = width * 4, .format = .argb }, .{ .x = (rect.x + 12) * factor, .y = rect.y * factor, .width = @floatFromInt(width), .height = @floatFromInt(height) }, null);
        const location: raster.IntRect = .{ .x = @intFromFloat(rect.x + 12 + cursor - self.text_offset), .y = @intFromFloat(rect.y), .width = 1, .height = @intFromFloat(rect.height) };
        self.location = location;
    }
    pub fn destroy(self: *Entry) void {
        self.dead = true;
        self.clear();
        if (self.blink != 0) _ = self.loop.remove(self.blink);
        self.release();
    }
    fn release(self: *Entry) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.buffer.destroy();
        if (self.bullet) |mask| mask.deinit(self.allocator);
        self.renderer.deinit();
        self.allocator.destroy(self);
    }
};
const color = raster.hex;

test "password buffer edits Unicode selections, rejects invalid input atomically, and erases removed bytes" {
    var buffer: Buffer = .{};
    defer buffer.clear();
    try buffer.insert("a日本🔑z");
    buffer.move(false, false, false);
    buffer.erase(false, false);
    try std.testing.expectEqualStrings("a日本z", buffer.value());
    buffer.move(false, true, false);
    try buffer.insert("é");
    try std.testing.expectEqualStrings("a日éz", buffer.value());
    buffer.end(false, false);
    buffer.erase(true, false);
    try std.testing.expectEqualStrings("日éz", buffer.value());
    try std.testing.expectError(error.InvalidText, buffer.insert("\xff"));
    try std.testing.expectError(error.InvalidText, buffer.insert("secret\nnext"));
    try std.testing.expectError(error.PasswordTooLong, buffer.insert(&@as([Buffer.capacity]u8, @splat('x'))));
    try std.testing.expectEqualStrings("日éz", buffer.value());
    buffer.selectAll();
    try buffer.insert("x");
    for (buffer.bytes[1..]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    buffer.append("日本");
    try std.testing.expectEqual(@as(usize, 3), buffer.charCount());
    buffer.backspace();
    try std.testing.expectEqualStrings("x日", buffer.slice());
    buffer.clear();
    try std.testing.expectEqual(@as(usize, 0), buffer.len);
    for (buffer.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "native password pixels depend on character count rather than plaintext" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const Callback = struct {
        fn changed(_: ?*anyopaque) void {}
    };
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    const entry = try Entry.create(std.testing.allocator, std.testing.io, loop, &resources, &Callback.changed, null);
    defer entry.destroy();
    entry.focus(true);
    for ([_]u32{ 1, 2 }) |scale| {
        const width = 400 * scale;
        const height = 42 * scale;
        const first = try std.testing.allocator.alloc(u32, width * height);
        defer std.testing.allocator.free(first);
        const second = try std.testing.allocator.alloc(u32, width * height);
        defer std.testing.allocator.free(second);
        @memset(first, 0);
        @memset(second, 0);
        entry.clear();
        try entry.insert("hunter2");
        try entry.paint(.{ .pixels = first, .width = width, .height = height }, scale);
        entry.clear();
        try entry.insert("秘密abcde");
        try entry.paint(.{ .pixels = second, .width = width, .height = height }, scale);
        try std.testing.expectEqualSlices(u32, first, second);
        // PAM ECHO_ON draws visible glyphs; returning to ECHO_OFF restores
        // identical masked pixels without retaining a plaintext layout.
        entry.echo = true;
        @memset(second, 0);
        try entry.paint(.{ .pixels = second, .width = width, .height = height }, scale);
        try std.testing.expect(!std.mem.eql(u32, first, second));
        entry.echo = false;
        @memset(second, 0);
        try entry.paint(.{ .pixels = second, .width = width, .height = height }, scale);
        try std.testing.expectEqualSlices(u32, first, second);
    }
    entry.clear();
    try entry.insert("東京🔑");
    try std.testing.expectEqualStrings("東京🔑", entry.buffer.value());
    entry.setPreedit("とうきょう");
    try std.testing.expectEqual(@as(usize, 5), entry.preedit_count);
    try std.testing.expectEqualStrings("東京🔑", entry.buffer.value());
    try std.testing.expect(entry.key('a', keyboard.control));
    try entry.insert("x");
    try std.testing.expectEqualStrings("x", entry.buffer.value());
    for (entry.buffer.bytes[1..]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "public entries shape Adwaita text and place the caret using proportional advances" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const allocator = std.testing.allocator;
    const Callback = struct {
        fn changed(_: ?*anyopaque) void {}
    };
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    const entry = try Entry.create(std.testing.allocator, std.testing.io, loop, &resources, &Callback.changed, null);
    defer entry.destroy();
    entry.makePublic();
    entry.rect = .{ .x = 20, .y = 10, .width = 360, .height = 42 };
    var renderer: text.Renderer = .{ .resources = &resources };
    defer renderer.deinit();
    for ([_]u32{ 1, 2 }) |scale| {
        const factor: f64 = @floatFromInt(scale);
        entry.clear();
        try entry.insert("Wi-Fi WWW iii 東京");
        const actual = try allocator.alloc(u32, 400 * 64 * scale * scale);
        defer allocator.free(actual);
        const expected = try allocator.alloc(u32, actual.len);
        defer allocator.free(expected);
        @memset(actual, 0xff737373);
        @memset(expected, 0xff242427);
        const target: raster.Buffer = .{ .pixels = actual, .width = 400 * scale, .height = 64 * scale };
        try entry.paint(target, scale);
        // Compare the entry's glyphs with a whole-line layout, as used by overview search.
        const reference = try renderer.renderLayout(allocator, entry.buffer.valueZ(), .{ .font = "Adwaita Sans", .size = 14.6666666667 * factor, .dpi = 96 * factor, .origin = .top });
        defer reference.deinit(allocator);
        reference.paint(.{ .target = .{ .pixels = expected, .width = target.width, .height = target.height }, .scale = factor }, 32, 10 + (42 - @as(f64, @floatFromInt(reference.logical_height)) / factor) / 2, color(0xffffff));
        for (16 * scale..46 * scale) |y| {
            try std.testing.expectEqualSlices(u32, expected[y * target.width + 32 * scale .. y * target.width + 368 * scale], actual[y * target.width + 32 * scale .. y * target.width + 368 * scale]);
        }
        for ([_]usize{ 1, 7, 11, 15 }) |character| {
            const offset = entry.buffer.byteOffset(character);
            const prefix = try allocator.dupeSentinel(u8, entry.buffer.value()[0..offset], 0);
            defer allocator.free(prefix);
            const mask = try renderer.renderLayout(allocator, prefix, .{ .font = "Adwaita Sans", .size = 14.6666666667 * factor, .dpi = 96 * factor, .origin = .top });
            defer mask.deinit(allocator);
            entry.point(32 + @as(f64, @floatFromInt(mask.logical_width)) / factor + 0.1, false);
            try std.testing.expectEqual(offset, entry.buffer.cursor);
        }
        entry.rect.width = 120;
        entry.buffer.end(true, false);
        @memset(actual, 0xff737373);
        try entry.paint(target, scale);
        try std.testing.expect(entry.text_offset > 0);
        for (0..target.height) |y| for (0..target.width) |x| {
            if (x < 20 * scale or x >= 140 * scale or y < 10 * scale or y >= 52 * scale) try std.testing.expectEqual(@as(u32, 0xff737373), actual[y * target.width + x]);
        };
        entry.point(32, false);
        try std.testing.expect(entry.buffer.cursor > 0);
        entry.rect.width = 360;
    }
}

test "native search composes without changing the committed query and validates UTF-8 deletions" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const Observer = struct {
        fn changed(_: ?*anyopaque) void {}
    };
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    const entry = try Entry.create(std.testing.allocator, std.testing.io, loop, &resources, &Observer.changed, null);
    defer entry.destroy();
    entry.makePublic();
    try entry.insert("日本語");
    entry.preedit("とうきょう", 15);
    try std.testing.expectEqualStrings("日本語", entry.buffer.value());
    const pending = entry.presentation();
    try std.testing.expectEqualStrings("日本語とうきょう", pending.value());
    entry.preedit("", -1);
    try std.testing.expectEqual(@as(usize, 0), entry.composition.len);
    entry.preedit("とうきょう", -1);
    try std.testing.expect(!entry.composition_caret);
    try entry.insert("東京");
    try std.testing.expectEqualStrings("日本語東京", entry.buffer.value());
    try std.testing.expectEqual(@as(usize, 0), entry.composition.len);
    entry.deleteSurrounding(1, 0); // Reject a split UTF-8 codepoint.
    try std.testing.expectEqualStrings("日本語東京", entry.buffer.value());
    entry.deleteSurrounding(6, 0);
    try std.testing.expectEqualStrings("日本語", entry.buffer.value());
    try std.testing.expect(entry.key('a', 4));
    try entry.insert("café");
    try std.testing.expect(entry.key(0xff08, 0));
    try std.testing.expectEqualStrings("caf", entry.buffer.value());
}
