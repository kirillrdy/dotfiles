//! Locked native entry. Masked responses never enter text layouts; PAM can opt into echo.
const std = @import("std");
const testing = @import("desktop-testing.zig");
const linux = std.os.linux;
const keyboard = @import("desktop-xkb.zig");
const mainloop = @import("desktop-loop");
const raster = @import("desktop-raster.zig");
const text = @import("desktop-text.zig");
const Resources = @import("desktop-resources.zig").Resources;
pub const Buffer = struct {
    pub const capacity = 4096;
    bytes: [capacity]u8 = @splat(0),
    len: usize = 0,
    cursor: usize = 0,
    anchor: usize = 0,
    locked: bool = false,

    pub fn create() !*Buffer {
        const size = std.mem.alignForward(usize, @sizeOf(Buffer), std.heap.pageSize());
        const addr = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(addr) != .SUCCESS) return error.OutOfMemory;
        const self: *Buffer = @ptrFromInt(addr);
        errdefer _ = linux.munmap(@ptrCast(self), size);
        if (linux.mlock(@ptrCast(self), size) != 0) return error.SecretMemoryLockFailed;
        self.* = .{ .locked = true };
        return self;
    }
    pub fn destroy(self: *Buffer) void {
        const size = std.mem.alignForward(usize, @sizeOf(Buffer), std.heap.pageSize());
        std.crypto.secureZero(u8, std.mem.asBytes(self));
        _ = linux.munlock(@ptrCast(self), size);
        _ = linux.munmap(@ptrCast(self), size);
    }
    pub fn clear(self: *Buffer) void {
        if (self.locked) std.crypto.secureZero(u8, &self.bytes) else @memset(self.bytes[0..self.len], 0);
        self.len = 0;
        self.cursor = 0;
        self.anchor = 0;
    }
    pub fn value(self: *const Buffer) []const u8 {
        return self.bytes[0..self.len];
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
        if (new_len < self.len) {
            if (self.locked) std.crypto.secureZero(u8, self.bytes[new_len..self.len]) else @memset(self.bytes[new_len..self.len], 0);
        }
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
    fn byteOffset(self: *const Buffer, character: usize) usize {
        var result: usize = 0;
        for (0..character) |_| result = self.next(result);
        return result;
    }
};

pub const Rect = raster.Rect;
pub const Entry = struct {
    allocator: std.mem.Allocator,
    loop: *mainloop.MainLoop,
    buffer: *Buffer,
    client: ?*@import("desktop-surface.zig").Client = null,
    changed: *const fn (?*anyopaque) void,
    data: ?*anyopaque,
    rect: Rect = .{ .x = 0, .y = 0, .width = 400, .height = 42 },
    focused: bool = false,
    echo: bool = false,
    public_text: bool = false,
    dragging: bool = false,
    caret: bool = true,
    blink: u32 = 0,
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

    pub fn create(allocator: std.mem.Allocator, loop: *mainloop.MainLoop, resources: *Resources, secret: bool, changed: *const fn (?*anyopaque) void, data: ?*anyopaque) !*Entry {
        const self = try allocator.create(Entry);
        errdefer allocator.destroy(self);
        const buffer = if (secret) try Buffer.create() else plain: {
            const plain = try allocator.create(Buffer);
            plain.* = .{};
            break :plain plain;
        };
        self.* = .{ .allocator = allocator, .loop = loop, .renderer = .{ .resources = resources }, .buffer = buffer, .echo = !secret, .public_text = !secret, .changed = changed, .data = data };
        return self;
    }
    pub fn focus(self: *Entry, focused: bool) void {
        if (self.focused == focused or self.dead) return;
        self.focused = focused;
        if (focused) {
            self.blink = self.loop.timeout(500, self, tick);
        } else {
            self.dragging = false;
            self.loop.cancel(&self.blink);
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
        self.first = 0;
        self.text_offset = 0;
        self.revision += 1;
        if (!self.dead) self.notify();
    }
    pub fn insert(self: *Entry, value_to_insert: []const u8) !void {
        try self.buffer.insert(value_to_insert);
        self.revision += 1;
        self.notify();
    }
    pub fn key(self: *Entry, symbol: u32, modifiers: keyboard.Modifiers) bool {
        const control = modifiers & keyboard.control != 0;
        const shift = modifiers & keyboard.shift != 0;
        switch (symbol) {
            0xff51, 0xff53 => self.buffer.move(symbol == 0xff53, shift, control),
            0xff50, 0xff57 => self.buffer.end(symbol == 0xff57, shift),
            0xff08, 0xffff => self.buffer.erase(symbol == 0xffff, control),
            'a', 'A' => {
                if (!control) return false;
                self.buffer.selectAll();
            },
            'u', 'U' => {
                if (!control) return false;
                self.buffer.end(false, true);
                self.buffer.erase(false, false);
            },
            'k', 'K' => {
                if (!control) return false;
                self.buffer.end(true, true);
                self.buffer.erase(true, false);
            },
            'w', 'W' => {
                if (!control) return false;
                self.buffer.erase(false, true);
            },
            'c', 'C', 'x', 'X' => {
                if (!control) return false;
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
    pub fn clipboard(self: *Entry) ?*@import("desktop-clipboard.zig").Device {
        const client = self.client orelse return null;
        for (client.seats.items) |seat| if (seat.clipboard) |device| return device;
        return null;
    }
    pub fn paste(self: *Entry) void {
        const device = self.clipboard() orelse return;
        const request = self.allocator.create(Paste) catch return;
        request.* = .{ .entry = self, .revision = self.revision };
        self.refs += 1;
        device.paste(mainloop.erase(pasted), request);
    }
    fn pasted(request: *Paste, value_to_insert: ?[]const u8) void {
        const self = request.entry;
        defer self.release();
        defer self.allocator.destroy(request);
        if (!self.dead and self.focused and self.revision == request.revision and value_to_insert != null) self.insert(value_to_insert.?) catch {};
    }
    pub fn insertSymbol(self: *Entry, symbol: u32, modifiers: u32) bool {
        const codepoint = keyboard.toUnicode(symbol);
        if (modifiers & (keyboard.control | keyboard.alt) != 0 or codepoint < 32 or codepoint == 127) return false;
        var bytes: [4]u8 = @splat(0);
        defer if (self.buffer.locked) std.crypto.secureZero(u8, &bytes);
        const len = std.unicode.utf8Encode(@intCast(codepoint), &bytes) catch return false;
        self.insert(bytes[0..len]) catch return true;
        return true;
    }
    pub fn point(self: *Entry, x: f64, extend: bool) void {
        self.pointAt(x, self.rect.x + 12, extend);
    }
    pub fn pointAt(self: *Entry, x: f64, left: f64, extend: bool) void {
        if (self.public_text) {
            const position = x - left + self.text_offset;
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
            const character: usize = @intFromFloat(@max(0, @round((x - left) / self.advance) + @as(f64, @floatFromInt(self.first))));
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
            self.bullet = try self.renderer.renderLayout(self.allocator, "●", .{ .size = 12, .scale = @floatFromInt(scale) });
            self.scale = scale;
            self.advance = @as(f64, @floatFromInt(self.bullet.?.logical_width)) / @as(f64, @floatFromInt(scale)) + 2;
        }
        const rect = self.rect;
        const cursor = self.buffer.characters(self.buffer.cursor);
        const anchor = self.buffer.characters(self.buffer.anchor);
        const visible: usize = @intFromFloat(@max(1, @floor((rect.width - 28) / self.advance)));
        if (cursor < self.first) self.first = cursor;
        if (cursor >= self.first + visible) self.first = cursor - visible + 1;
        const total = self.buffer.characters(self.buffer.len);
        const last = @min(total, self.first + visible);
        for (self.first..@max(self.first, last)) |index| {
            const x = rect.x + 12 + @as(f64, @floatFromInt(index - self.first)) * self.advance;
            if (index >= @min(cursor, anchor) and index < @max(cursor, anchor)) canvas.draw(&.{.{ .rounded_rect = .{ .rect = .{ .x = x, .y = rect.y + 9, .width = self.advance, .height = rect.height - 18 }, .radius = 0 } }}, color(0x3584e4));
            var glyph: ?text.Mask = null;
            defer if (glyph) |mask| mask.deinit(self.allocator);
            if (self.echo) {
                const start = self.buffer.byteOffset(index);
                const end = self.buffer.byteOffset(index + 1);
                glyph = try self.renderer.renderLayout(self.allocator, self.buffer.bytes[start..end], .{ .mono = true, .size = 14.666, .scale = canvas.scale, .width = @intFromFloat(self.advance * canvas.scale), .lines = 1 });
            }
            const mask = glyph orelse self.bullet.?;
            mask.paint(canvas, x, rect.y + (rect.height - @as(f64, @floatFromInt(mask.logical_height)) / canvas.scale) / 2, color(0xffffff));
        }
        const caret_x = rect.x + 12 + @as(f64, @floatFromInt(cursor - self.first)) * self.advance;
        if (self.focused and self.caret) canvas.draw(&.{.{ .line = .{ .start = .{ .x = caret_x, .y = rect.y + 11 }, .end = .{ .x = caret_x, .y = rect.y + rect.height - 11 }, .radius = 0.65 } }}, color(0xffffff));
    }
    fn paintFrame(self: *const Entry, canvas: raster.Canvas) void {
        const rect = self.rect;
        canvas.draw(&.{rect.shape(9)}, color(0x242427));
        canvas.draw(&.{.{ .rounded_stroke = .{ .rect = .{ .x = rect.x + 1, .y = rect.y + 1, .width = rect.width - 2, .height = rect.height - 2 }, .radius = 8, .width = if (self.focused) 2 else 1 } }}, color(if (self.focused) 0x78aeed else 0x606066));
    }
    fn publicAdvance(self: *Entry, offset: usize, scale: u32) !f64 {
        const factor: f64 = @floatFromInt(scale);
        const mask = try self.renderer.renderLayout(self.allocator, self.buffer.bytes[0..offset], .{ .size = 14.6666666667, .scale = factor });
        defer mask.deinit(self.allocator);
        return @as(f64, @floatFromInt(mask.logical_width)) / factor;
    }
    pub fn paintStrip(self: *Entry, target: raster.Buffer, scale: u32, area: Rect, placeholder: []const u8, fg: u32, caret_inset: f64) !void {
        const factor: f64 = @floatFromInt(scale);
        self.text_scale = scale;
        const cursor = try self.publicAdvance(self.buffer.cursor, scale);
        const anchor = if (self.buffer.anchor == self.buffer.cursor) cursor else try self.publicAdvance(self.buffer.anchor, scale);
        const available = @max(1, area.width);
        if (cursor - self.text_offset > available - 1) self.text_offset = @max(0, cursor - available + 1);
        if (cursor < self.text_offset) self.text_offset = cursor;
        if (self.buffer.len == 0) self.text_offset = 0;
        const shown = if (self.buffer.len == 0) placeholder else self.buffer.value();
        const mask = try self.renderer.renderLayout(self.allocator, shown, .{ .size = 14.6666666667, .scale = factor });
        defer mask.deinit(self.allocator);
        const width: u32 = @intFromFloat(available * factor);
        const height: u32 = @intFromFloat(@max(1, area.height) * factor);
        const pixels = try self.allocator.alloc(u32, @as(usize, width) * height);
        defer self.allocator.free(pixels);
        @memset(pixels, 0);
        const strip: raster.Buffer = .{ .pixels = pixels, .width = width, .height = height };
        const canvas: raster.Canvas = .{ .target = strip, .scale = factor };
        const y = (area.height - @as(f64, @floatFromInt(mask.logical_height)) / factor) / 2;
        if (self.focused and self.buffer.selected()) canvas.draw(&.{.{ .rounded_rect = .{ .rect = .{ .x = @min(cursor, anchor) - self.text_offset, .y = y, .width = @abs(cursor - anchor), .height = @as(f64, @floatFromInt(mask.logical_height)) / factor }, .radius = 0 } }}, color(0x36577d));
        mask.paint(canvas, -self.text_offset, y, color(if (self.buffer.len == 0) 0xb6b6b9 else fg));
        if (self.focused and self.caret) canvas.draw(&.{.{ .rounded_rect = .{ .rect = .{ .x = cursor - self.text_offset, .y = caret_inset, .width = 1, .height = @max(1, area.height - 2 * caret_inset) }, .radius = 0 } }}, color(fg));
        try raster.blit(target, .{ .pixels = std.mem.sliceAsBytes(pixels), .width = width, .height = height, .stride = width * 4, .format = .argb }, .{ .x = area.x * factor, .y = area.y * factor, .width = @floatFromInt(width), .height = @floatFromInt(height) }, null);
    }
    fn paintPublic(self: *Entry, target: raster.Buffer, scale: u32) !void {
        try self.paintStrip(target, scale, .{ .x = self.rect.x + 12, .y = self.rect.y, .width = @max(1, self.rect.width - 24), .height = self.rect.height }, "", 0xffffff, 7);
    }
    pub fn destroy(self: *Entry) void {
        self.dead = true;
        self.clear();
        self.loop.cancel(&self.blink);
        self.release();
    }
    fn release(self: *Entry) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        if (self.buffer.locked) self.buffer.destroy() else self.allocator.destroy(self.buffer);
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
    try std.testing.expectEqual(@as(usize, 3), buffer.characters(buffer.len));
    buffer.backspace();
    try std.testing.expectEqualStrings("x日", buffer.value());
    buffer.clear();
    try std.testing.expectEqual(@as(usize, 0), buffer.len);
    for (buffer.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "native password pixels depend on character count rather than plaintext" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var env: testing.Env = undefined;
    try env.init();
    defer env.deinit();
    const Callback = struct {
        fn changed(_: ?*anyopaque) void {}
    };
    const entry = try Entry.create(std.testing.allocator, &env.loop, &env.resources, true, &Callback.changed, null);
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
    try std.testing.expect(entry.key('a', keyboard.control));
    try entry.insert("x");
    try std.testing.expectEqualStrings("x", entry.buffer.value());
    for (entry.buffer.bytes[1..]) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}
