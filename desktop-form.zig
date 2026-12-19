//! Raster form controls hosted directly in native Wayland windows.
const std = @import("std");
const testing = @import("desktop-testing.zig");
const keyboard = @import("desktop-xkb.zig");
const mainloop = @import("desktop-loop");
const raster = @import("desktop-raster.zig");
const text = @import("desktop-text.zig");
const input = @import("desktop-password-entry.zig");
pub const host = @import("desktop-window.zig");
const Resources = @import("desktop-resources.zig").Resources;
const wire = host.wire;
pub const Rect = raster.Rect;
pub const Kind = enum { label, entry, toggle, button, choice };
pub const Option = struct { id: []const u8, label: []const u8 };
pub const Item = struct {
    owner: *Form,
    id: usize,
    kind: Kind,
    title: []u8,
    entry: ?*input.Entry = null,
    checked: bool = false,
    entry_hash: u64 = std.hash.Wyhash.hash(0, ""),
    enabled: bool = true,
    visible: bool = true,
    clip: ?Rect = null,
    always_enabled: bool = false,
    options: std.ArrayList(Option) = .empty,
    selected: ?usize = null,
    title_mask: ?text.Mask = null,
    bounds: Rect = .{ .x = 24, .y = 0, .width = 512, .height = 40 },
    fn invalidate(self: *Item) void {
        if (self.title_mask) |m| m.deinit(self.owner.allocator);
        self.title_mask = null;
    }
    fn clearOptions(self: *Item) void {
        self.invalidate();
        for (self.options.items) |option| {
            self.owner.allocator.free(option.id);
            self.owner.allocator.free(option.label);
        }
        self.options.clearRetainingCapacity();
    }
    pub fn value(self: *const Item) []const u8 {
        return if (self.entry) |entry| entry.buffer.value() else "";
    }
    pub fn selectedId(self: *const Item) ?[]const u8 {
        return if (self.selected) |index| self.options.items[index].id else null;
    }
};

pub const Form = struct {
    allocator: std.mem.Allocator,
    window: *host.Window,
    viewport_height: u32 = 700,
    previous: []u32 = &.{},
    previous_width: u32 = 0,
    close_callback: ?*const fn (?*anyopaque) void = null,
    actions: std.ArrayList(usize) = .empty,
    dispatching: bool = false,
    action_idle: u32 = 0,
    last_click: i64 = 0,
    last_item: ?usize = null,
    last_x: f64 = 0,
    last_y: f64 = 0,
    keyboard_focused: bool = true,
    title: []u8,
    items: std.ArrayList(*Item) = .empty,
    context: ?*anyopaque,
    action: *const fn (?*anyopaque, usize) void,
    changed: *const fn (?*anyopaque, usize) void,
    shortcut: ?*const fn (?*anyopaque, u32, u32) bool = null,
    layout: ?*const fn (*Form) void = null,
    painter: ?*const fn (*Form, raster.Buffer, u32) anyerror!void = null,
    scrolled: ?*const fn (?*anyopaque, f64) void = null,
    double_clicked: ?*const fn (?*anyopaque, usize) void = null,
    pressed_hook: ?*const fn (?*anyopaque, u32, ?usize, f64, f64) bool = null,
    reveal: ?*const fn (?*anyopaque, usize) void = null,
    focus: ?usize = null,
    hover: ?usize = null,
    pressed: ?usize = null,
    input_modifiers: u32 = 0,
    expanded: ?usize = null,
    option_cursor: usize = 0,
    width: u32 = 560,
    height: u32 = 200,
    scale: u32 = 0,
    enabled: bool = true,
    updating: bool = false,
    closed: bool = false,
    renderer: text.Renderer,
    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, title: []const u8, context: ?*anyopaque, action: *const fn (?*anyopaque, usize) void, changed: *const fn (?*anyopaque, usize) void) !*Form {
        const self = try allocator.create(Form);
        errdefer allocator.destroy(self);
        const owned_title = try allocator.dupe(u8, title);
        errdefer allocator.free(owned_title);
        const window = try host.Window.create(allocator, io, environ, loop, resources, owned_title, "desktop-form", 620, 700, mainloop.erase(draw), self);
        self.* = .{ .allocator = allocator, .window = window, .renderer = .{ .resources = resources }, .title = owned_title, .context = context, .action = action, .changed = changed };
        window.context = self;
        window.closed = mainloop.erase(destroyed);
        window.surface.?.options.min_width = 480;
        window.surface.?.options.min_height = 200;
        window.surface.?.close = mainloop.erase(close);
        window.surface.?.input = .{ .button = mainloop.erase(button), .motion = mainloop.erase(motion), .leave = mainloop.erase(leave), .scroll = mainloop.erase(scrollEvent), .symbol = mainloop.erase(key), .text = mainloop.erase(commit), .focus = mainloop.erase(focusChanged) };
        return self;
    }
    fn destroyItem(self: *Form, item: *Item) void {
        if (item.entry) |entry| entry.destroy();
        item.clearOptions();
        item.options.deinit(self.allocator);
        self.allocator.free(item.title);
        self.allocator.destroy(item);
    }
    pub fn deinit(self: *Form) void {
        self.closed = true;
        self.window.loop.cancel(&self.action_idle);
        self.actions.deinit(self.allocator);
        for (self.items.items) |item| self.destroyItem(item);
        self.items.deinit(self.allocator);
        self.renderer.deinit();
        self.window.destroy();
        self.allocator.free(self.previous);
        self.allocator.free(self.title);
        self.allocator.destroy(self);
    }
    pub fn add(self: *Form, kind: Kind, title: []const u8, secret: bool) !usize {
        try self.items.ensureUnusedCapacity(self.allocator, 1);
        const item = try self.allocator.create(Item);
        errdefer self.allocator.destroy(item);
        const owned_title = try self.allocator.dupe(u8, title);
        errdefer self.allocator.free(owned_title);
        item.* = .{ .owner = self, .id = self.items.items.len, .kind = kind, .title = owned_title };
        if (kind == .entry) {
            item.entry = try input.Entry.create(self.allocator, self.window.io, self.window.loop, self.window.resources, mainloop.erase(entryChanged), item);
            item.entry.?.client = self.window.surface.?.client;
            if (!secret) item.entry.?.makePublic();
        }
        self.items.appendAssumeCapacity(item);
        self.relayout();
        return item.id;
    }
    pub fn get(self: *Form, id: usize) *Item {
        return self.items.items[id];
    }
    pub fn truncate(self: *Form, count: usize) void {
        std.debug.assert(count <= self.items.items.len);
        self.actions.clearRetainingCapacity();
        self.window.loop.cancel(&self.action_idle);
        for ([_]*?usize{ &self.focus, &self.hover, &self.pressed, &self.expanded }) |slot| {
            if (slot.*) |id| if (id >= count) {
                slot.* = null;
            };
        }
        for (self.items.items[count..]) |item| self.destroyItem(item);
        self.items.shrinkRetainingCapacity(count);
        self.relayout();
    }
    pub fn setText(self: *Form, id: usize, value: []const u8) !void {
        const field = self.get(id);
        if (field.entry) |entry| {
            if (std.mem.eql(u8, entry.buffer.value(), value)) return;
            if (value.len > input.Buffer.capacity or !std.unicode.utf8ValidateSlice(value) or std.mem.indexOfAny(u8, value, "\r\n") != null) return error.InvalidText;
            self.updating = true;
            defer self.updating = false;
            entry.clear();
            try entry.insert(value);
        } else {
            const copy = try self.allocator.dupe(u8, value);
            self.allocator.free(field.title);
            field.title = copy;
            field.invalidate();
        }
        self.redraw();
    }
    pub fn setChecked(self: *Form, id: usize, checked: bool) void {
        self.get(id).checked = checked;
        self.redraw();
    }
    pub fn setEnabled(self: *Form, enabled: bool) void {
        self.enabled = enabled;
        if (!enabled) self.expanded = null;
        self.updateFocus();
        self.relayout();
    }
    pub fn setOptions(self: *Form, id: usize, options: []const Option) !void {
        const field = self.get(id);
        var next: std.ArrayList(Option) = .empty;
        errdefer {
            for (next.items) |option| {
                self.allocator.free(option.id);
                self.allocator.free(option.label);
            }
            next.deinit(self.allocator);
        }
        try next.ensureTotalCapacity(self.allocator, options.len);
        var selected: ?usize = null;
        const previous = field.selectedId();
        for (options, 0..) |option, index| {
            const key_copy = try self.allocator.dupe(u8, option.id);
            errdefer self.allocator.free(key_copy);
            const label_copy = try self.allocator.dupe(u8, option.label);
            next.appendAssumeCapacity(.{ .id = key_copy, .label = label_copy });
            if (previous) |key_value| if (std.mem.eql(u8, key_value, option.id)) {
                selected = index;
            };
        }
        field.clearOptions();
        field.options.deinit(self.allocator);
        field.options = next;
        field.selected = selected orelse if (options.len != 0) @as(?usize, 0) else null;
        if (self.expanded == id) self.option_cursor = @min(self.option_cursor, options.len -| 1);
        self.relayout();
    }
    pub fn select(self: *Form, id: usize, selected_id: ?[]const u8) bool {
        const field = self.get(id);
        field.selected = null;
        if (selected_id) |wanted| for (field.options.items, 0..) |option, index| {
            if (std.mem.eql(u8, wanted, option.id)) {
                field.selected = index;
                break;
            }
        };
        self.redraw();
        return field.selected != null;
    }
    fn entryChanged(field: *Item) void {
        const self = field.owner;
        if (self.closed) return;
        self.redraw();
        const hash = std.hash.Wyhash.hash(0, field.entry.?.buffer.value());
        const edited = hash != field.entry_hash;
        field.entry_hash = hash;
        if (!self.updating and edited) self.changed(self.context, field.id);
    }
    pub fn active(self: *const Form, id: usize) bool {
        const field = self.items.items[id];
        return field.visible and (self.enabled or field.always_enabled) and field.enabled and field.kind != .label and (field.kind != .choice or field.options.items.len != 0);
    }
    pub fn relayout(self: *Form) void {
        if (self.updating) return;
        if (self.layout) |layout| layout(self);
        self.updateFocus();
        self.redraw();
    }
    pub fn redraw(self: *Form) void {
        if (!self.closed) self.window.redraw();
    }
    pub fn show(self: *Form) void {
        self.relayout();
        self.window.show() catch self.window.close();
    }
    pub fn close(self: *Form) void {
        self.window.close();
    }
    pub fn focusItem(self: *Form, id: usize) void {
        self.focus = id;
        self.updateFocus();
        if (self.reveal) |reveal| reveal(self.context, id);
        self.redraw();
    }
    fn updateFocus(self: *Form) void {
        for (self.items.items) |field| if (field.entry) |entry| entry.focus(!self.closed and self.keyboard_focused and self.active(field.id) and self.focus == field.id);
    }
    fn optionHit(self: *const Form, x: f64, y: f64) ?usize {
        const id = self.expanded orelse return null;
        const field = self.items.items[id];
        const top = self.optionTop(field);
        if (x < field.bounds.x or x >= field.bounds.x + field.bounds.width or y < top) return null;
        const index: usize = @intFromFloat((y - top) / 36);
        return if (index < field.options.items.len) index else null;
    }
    fn hitItem(self: *const Form, x: f64, y: f64) ?usize {
        for (self.items.items) |field| if (self.active(field.id) and field.bounds.contains(x, y)) {
            if (field.clip) |clip| if (!clip.contains(x, y)) continue;
            return field.id;
        };
        return null;
    }
    pub fn optionTop(self: *const Form, field: *const Item) f64 {
        const space: f64 = @floatFromInt(field.options.items.len * 36);
        if (field.bounds.y + field.bounds.height + 8 + space > @as(f64, @floatFromInt(self.height))) return @max(46, field.bounds.y - space - 8);
        return field.bounds.y + field.bounds.height + 8;
    }
    pub fn activate(self: *Form, id: usize) void {
        if (self.closed or self.window.closing or !self.active(id)) return;
        const field = self.get(id);
        switch (field.kind) {
            .button => {
                if (self.dispatching) {
                    self.actions.append(self.allocator, id) catch return self.close();
                    self.window.loop.later(&self.action_idle, self, deliverAction);
                } else self.action(self.context, id);
            },
            .toggle => {
                field.checked = !field.checked;
                self.changed(self.context, id);
                self.redraw();
            },
            .choice => {
                self.expanded = if (self.expanded == id) null else id;
                self.option_cursor = field.selected orelse 0;
                self.relayout();
            },
            else => {},
        }
    }
    pub fn handleKey(self: *Form, symbol: u32, modifiers: keyboard.Modifiers) bool {
        self.input_modifiers = modifiers;
        if (self.closed or self.window.closing) return false;
        if (symbol == 0xff1b) {
            if (self.expanded != null) {
                self.expanded = null;
                self.relayout();
            } else self.close();
            return true;
        }
        if (symbol == 0xff09 or symbol == 0xfe20) {
            self.expanded = null;
            self.relayout();
            const n = self.items.items.len;
            if (n == 0) return true;
            const backwards = symbol == 0xfe20 or modifiers & keyboard.shift != 0;
            const start = self.focus orelse if (backwards) @as(usize, 0) else n - 1;
            for (1..n + 1) |step| {
                const id = if (backwards) (start + n - step) % n else (start + step) % n;
                if (self.active(id)) {
                    self.focusItem(id);
                    break;
                }
            }
            return true;
        }
        const id = self.focus orelse return false;
        if (!self.active(id)) return false;
        const field = self.get(id);
        if (field.kind == .choice and (symbol == 0xff52 or symbol == 0xff54 or symbol == 0xff0d or symbol == 0x20)) {
            if (self.expanded == id and (symbol == 0xff0d or symbol == 0x20)) {
                const key_value = field.options.items[self.option_cursor].id;
                _ = self.select(id, key_value);
                self.expanded = null;
                self.relayout();
                self.changed(self.context, id);
            } else if (self.expanded == id) {
                const n = field.options.items.len;
                self.option_cursor = if (symbol == 0xff52) (self.option_cursor + n - 1) % n else (self.option_cursor + 1) % n;
                self.redraw();
            } else self.activate(id);
            return true;
        }
        if (field.entry) |entry| {
            if (entry.key(symbol, modifiers)) return true;
            const codepoint = @import("desktop-xkb.zig").toUnicode(symbol);
            if (modifiers & (keyboard.control | keyboard.alt) != 0 or codepoint < 32 or codepoint == 127) return false;
            var bytes: [4]u8 = @splat(0);
            defer std.crypto.secureZero(u8, &bytes);
            const len = std.unicode.utf8Encode(@intCast(codepoint), &bytes) catch return false;
            entry.insert(bytes[0..len]) catch return true;
            return true;
        }
        if (symbol == 0xff0d or symbol == 0x20) {
            self.activate(id);
            return true;
        }
        return false;
    }
    fn destroyed(self: *Form) void {
        self.closed = true;
        self.updateFocus();
        if (self.close_callback) |callback| callback(self.context);
    }
    fn focusedEntry(self: *Form) ?*input.Entry {
        const id = self.focus orelse return null;
        return if (!self.closed and !self.window.closing and self.active(id)) self.get(id).entry else null;
    }
    fn key(self: *Form, _: *wire.Surface, symbol: u32, modifiers: u32, pressed: bool) bool {
        self.input_modifiers = modifiers;
        if (!pressed or self.closed or self.window.blocked()) return true;
        self.dispatching = true;
        defer self.dispatching = false;
        if (self.shortcut) |callback| if (callback(self.context, symbol, modifiers)) return true;
        if (self.focusedEntry()) |entry| {
            if (symbol != 0xff09 and symbol != 0xfe20 and symbol != 0xff1b) return entry.key(symbol, modifiers);
        }
        return self.handleKey(symbol, modifiers);
    }
    fn deliverAction(self: *Form) void {
        const id = self.actions.orderedRemove(0);
        if (self.actions.items.len != 0) self.window.loop.later(&self.action_idle, self, deliverAction);
        if (!self.closed and id < self.items.items.len) self.activate(id);
    }
    fn commit(self: *Form, _: *wire.Surface, value: []const u8) void {
        if (!self.window.blocked()) if (self.focusedEntry()) |entry| entry.insert(value) catch {};
    }
    fn focusChanged(self: *Form, _: *wire.Surface, focused: bool) void {
        self.keyboard_focused = focused;
        self.pressed = null;
        self.updateFocus();
    }
    pub fn pointerButton(self: *Form, pressed: bool, x: f64, y: f64) void {
        if (self.closed or self.window.closing or self.window.blocked()) return;
        if (pressed) {
            if (self.optionHit(x, y)) |index| {
                self.option_cursor = index;
                self.pressed = self.expanded;
                return;
            }
            const id = self.hitItem(x, y) orelse {
                self.expanded = null;
                self.relayout();
                return;
            };
            const now = std.Io.Clock.awake.now(self.window.io).toMicroseconds();
            const double = self.last_item == id and now - self.last_click < 400_000 and @abs(x - self.last_x) < 5 and @abs(y - self.last_y) < 5;
            self.last_item = id;
            self.last_click = now;
            self.last_x = x;
            self.last_y = y;
            if (double) if (self.double_clicked) |callback| {
                self.last_item = null;
                self.pressed = null;
                callback(self.context, id);
                return;
            };
            if (self.expanded != null and self.expanded != id) {
                self.expanded = null;
                self.relayout();
            }
            self.pressed = id;
            self.focusItem(id);
            if (self.get(id).entry) |entry| {
                entry.dragging = true;
                entry.point(x, self.input_modifiers & 1 != 0);
            }
        } else {
            const id = self.pressed orelse return;
            self.pressed = null;
            if (self.get(id).entry) |entry| {
                entry.dragging = false;
                return;
            }
            if (self.expanded == id) if (self.optionHit(x, y)) |index| {
                if (index == self.option_cursor) {
                    _ = self.select(id, self.get(id).options.items[index].id);
                    self.expanded = null;
                    self.relayout();
                    self.changed(self.context, id);
                }
                return;
            };
            if (self.hitItem(x, y) == id) self.activate(id);
        }
    }
    fn button(self: *Form, surface: *wire.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
        if (code != 0x110 and self.pressed_hook == null) return;
        self.dispatching = true;
        defer self.dispatching = false;
        for (surface.client.seats.items) |seat| if (seat.pointer_focus == surface) {
            self.input_modifiers = seat.xkb.modifiers();
            break;
        };
        if (pressed and !self.closed and !self.window.closing and !self.window.blocked()) if (self.pressed_hook) |hook| {
            if (hook(self.context, code, self.hitItem(x, y), x, y)) return;
        };
        if (code == 0x110) self.pointerButton(pressed, x, y);
    }
    fn motion(self: *Form, _: *wire.Surface, x: f64, y: f64) void {
        self.hover = self.hitItem(x, y);
        if (self.focusedEntry()) |entry| if (entry.dragging) entry.point(x, true);
        self.redraw();
    }
    fn leave(self: *Form, _: *wire.Surface) void {
        self.hover = null;
        if (self.focusedEntry()) |entry| entry.dragging = false;
        self.redraw();
    }
    fn scrollEvent(self: *Form, _: *wire.Surface, axis: u32, delta: f64) void {
        if (axis == 0) if (self.scrolled) |callback| callback(self.context, delta * 3);
    }
    fn draw(self: *Form, target: wire.Pixels) void {
        self.paintWindow(target) catch return self.close();
        const surface = self.window.surface orelse return;
        surface.damage_hint = self.trackDamage(target, surface.output.scale);
    }
    fn trackDamage(self: *Form, target: raster.Buffer, scale: u32) ?raster.IntRect {
        const pixels = target.pixels[0 .. @as(usize, target.width) * target.height];
        const damage = if (self.previous.len == pixels.len and self.previous_width == target.width)
            changedRegion(self.previous, pixels, target.width, target.height, scale)
        else
            null;
        if (damage) |rect| {
            const s: usize = @max(scale, 1);
            const width: usize = target.width;
            const top = @as(usize, @intCast(rect.y)) * s;
            const bottom = @min((@as(usize, @intCast(rect.y)) + @as(usize, @intCast(rect.height))) * s, target.height);
            @memcpy(self.previous[top * width .. bottom * width], pixels[top * width .. bottom * width]);
            return damage;
        }
        if (self.previous.len != pixels.len) {
            self.allocator.free(self.previous);
            self.previous = self.allocator.alloc(u32, pixels.len) catch &.{};
        }
        if (self.previous.len == pixels.len) {
            @memcpy(self.previous, pixels);
            self.previous_width = target.width;
        }
        return damage;
    }
    fn paintWindow(self: *Form, target: wire.Pixels) !void {
        const surface = self.window.surface orelse return;
        const scale = surface.output.scale;
        const width = target.width / scale;
        self.viewport_height = target.height / scale;
        self.height = self.viewport_height;
        if (self.scale != scale or self.width != width) {
            for (self.items.items) |field| field.invalidate();
            self.scale = scale;
            self.width = width;
        }
        self.relayout();
        if (self.painter) |painter| try painter(self, target, scale) else @memset(target.pixels, 0xff222226);
    }
};
fn changedRegion(old: []const u32, new: []const u32, width: usize, height: usize, scale: u32) raster.IntRect {
    var top: usize = 0;
    while (top < height and std.mem.eql(u32, old[top * width ..][0..width], new[top * width ..][0..width])) top += 1;
    if (top == height) return .{};
    var bottom = height;
    while (std.mem.eql(u32, old[(bottom - 1) * width ..][0..width], new[(bottom - 1) * width ..][0..width])) bottom -= 1;
    var left = width;
    var right: usize = 0;
    for (top..bottom) |row| {
        const a = old[row * width ..][0..width];
        const b = new[row * width ..][0..width];
        const first = std.mem.indexOfDiff(u32, a, b) orelse continue;
        left = @min(left, first);
        var last = width;
        while (a[last - 1] == b[last - 1]) last -= 1;
        right = @max(right, last);
    }
    const s: usize = @max(scale, 1);
    const x = left / s;
    const y = top / s;
    return .{ .x = @intCast(x), .y = @intCast(y), .width = @intCast((right + s - 1) / s - x), .height = @intCast((bottom + s - 1) / s - y) };
}

test "integration: native forms preserve selections, isolate passwords and navigate controls" {
    var env: testing.Env = undefined;
    try env.init();
    defer env.deinit();
    if (!@import("options").integration_tests) return error.SkipZigTest;
    defer host.deinit(&env.loop);
    const Callbacks = struct {
        edits: usize = 0,
        actions: usize = 0,
        fn changed(self: *@This(), _: usize) void {
            self.edits += 1;
        }
        fn action(self: *@This(), _: usize) void {
            self.actions += 1;
        }
    };
    var callbacks: Callbacks = .{};
    const form = try Form.create(std.testing.allocator, std.testing.io, &env.map, &env.loop, &env.resources, "Native form", &callbacks, mainloop.erase(Callbacks.action), mainloop.erase(Callbacks.changed));
    defer form.deinit();
    const name = try form.add(.entry, "Network name", false);
    const secret = try form.add(.entry, "Password", true);
    const choice = try form.add(.choice, "Saved connections", false);
    const toggle = try form.add(.toggle, "Hidden network", false);
    const button = try form.add(.button, "Connect", false);
    form.get(toggle).bounds = .{ .x = 24, .y = 100, .width = 200, .height = 40 };
    try form.setText(name, "Cafe 東京");
    try form.setText(secret, "private-secret");
    try form.setOptions(choice, &.{ .{ .id = "/one", .label = "First" }, .{ .id = "/two", .label = "Second" } });
    try std.testing.expect(form.select(choice, "/two"));
    try form.setOptions(choice, &.{ .{ .id = "/two", .label = "Renamed" }, .{ .id = "/one", .label = "First" } });
    try std.testing.expectEqualStrings("/two", form.get(choice).selectedId().?);
    try std.testing.expectEqualStrings("Cafe 東京", form.get(name).value());
    form.show();
    form.focusItem(name);
    try std.testing.expectEqual(@as(usize, 0), callbacks.edits);
    try std.testing.expect(form.handleKey('a', keyboard.control));
    try std.testing.expect(form.handleKey('c', keyboard.control));
    form.focusItem(secret);
    try std.testing.expect(form.handleKey('a', keyboard.control));
    try std.testing.expect(form.handleKey('c', keyboard.control));
    try form.setText(name, "");
    form.focusItem(name);
    try std.testing.expect(form.handleKey('v', keyboard.control));
    const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 2_000_000;
    while (form.get(name).value().len == 0 and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) {
        _ = env.loop.iteration(false);
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqualStrings("Cafe 東京", form.get(name).value());
    try std.testing.expect(!form.get(secret).entry.?.public_text);
    try std.testing.expect(!form.get(secret).entry.?.echo);
    form.focusItem(choice);
    try std.testing.expect(form.handleKey(0xff0d, 0));
    try std.testing.expect(form.expanded == choice);
    try std.testing.expect(form.handleKey(0xff54, 0));
    try std.testing.expect(form.handleKey(0xff0d, 0));
    try std.testing.expectEqualStrings("/one", form.get(choice).selectedId().?);
    try std.testing.expect(form.expanded == null);
    try std.testing.expect(form.handleKey(0xff09, 0));
    try std.testing.expectEqual(toggle, form.focus.?);
    try std.testing.expect(form.handleKey(0x20, 0));
    try std.testing.expect(form.get(toggle).checked);
    form.pointerButton(true, form.get(toggle).bounds.x + 10, form.get(toggle).bounds.y + 10);
    form.pointerButton(false, form.get(toggle).bounds.x + 10, form.get(toggle).bounds.y + 10);
    try std.testing.expect(!form.get(toggle).checked);
    form.get(toggle).enabled = false;
    form.focusItem(button);
    try std.testing.expect(form.handleKey(0xfe20, keyboard.shift));
    try std.testing.expectEqual(choice, form.focus.?);
    form.activate(button);
    try std.testing.expectEqual(@as(usize, 1), callbacks.actions);
    const always = try form.add(.button, "Cancel", false);
    form.get(always).always_enabled = true;
    form.get(always).bounds = .{ .x = 24, .y = 160, .width = 200, .height = 40 };
    form.setEnabled(false);
    form.activate(button);
    try std.testing.expectEqual(@as(usize, 1), callbacks.actions);
    form.pointerButton(true, form.get(always).bounds.x + 10, form.get(always).bounds.y + 10);
    form.pointerButton(false, form.get(always).bounds.x + 10, form.get(always).bounds.y + 10);
    try std.testing.expectEqual(@as(usize, 2), callbacks.actions);
    form.close();
    const previous_actions = callbacks.actions;
    form.activate(button);
    try std.testing.expectEqual(previous_actions, callbacks.actions);
    while (!form.closed) _ = env.loop.iteration(true);
    try std.testing.expect(form.closed);
}

test "integration: native form children share their parent connection and close before parent teardown" {
    var env: testing.Env = undefined;
    try env.init();
    defer env.deinit();
    if (!@import("options").integration_tests) return error.SkipZigTest;
    defer host.deinit(&env.loop);
    const Owner = struct {
        closes: usize = 0,
        fn action(_: ?*anyopaque, _: usize) void {}
        fn changed(_: ?*anyopaque, _: usize) void {}
        fn closed(self: *@This()) void {
            self.closes += 1;
        }
    };
    var owner: Owner = .{};
    const parent = try Form.create(std.testing.allocator, std.testing.io, &env.map, &env.loop, &env.resources, "Parent form", &owner, &Owner.action, &Owner.changed);
    defer parent.deinit();
    const child = try Form.create(std.testing.allocator, std.testing.io, &env.map, &env.loop, &env.resources, "Child form", &owner, &Owner.action, &Owner.changed);
    defer child.deinit();
    parent.close_callback = mainloop.erase(Owner.closed);
    child.close_callback = mainloop.erase(Owner.closed);
    child.window.parent = parent.window;
    parent.show();
    child.show();
    try std.testing.expectEqual(parent.window.surface.?.client, child.window.surface.?.client);
    try std.testing.expect(parent.window.blocked());
    parent.close();
    const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 2_000_000;
    while (owner.closes != 2 and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) {
        _ = env.loop.iteration(false);
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 2), owner.closes);
    try std.testing.expect(parent.closed and child.closed);
}
