//! The panel's indicators as macOS menu bar items. Each widget keeps the
//! Linux panel's view and data; the panel view paints it into a bitmap that
//! becomes the status item's image. Usage widgets open the Linux usage popup
//! in a borderless panel; the others open their tooltip text as a menu.
//! AppKit is reached through the Objective-C runtime, so this is a binding module.
const std = @import("std");
const Resources = @import("desktop-resources.zig").Resources;
const Zone = @import("desktop-datetime.zig").Zone;
const data = @import("desktop-panel-data.zig");
const native = @import("desktop-panel-view.zig");
const widgets = @import("desktop-widgets.zig");
const raster = @import("desktop-raster.zig");

// Objective-C runtime.
const Id = ?*anyopaque;
const Sel = ?*anyopaque;
extern "c" fn objc_getClass(name: [*:0]const u8) Id;
extern "c" fn sel_registerName(name: [*:0]const u8) Sel;
extern "c" fn objc_msgSend() void;
extern "c" fn objc_allocateClassPair(superclass: Id, name: [*:0]const u8, extra: usize) Id;
extern "c" fn objc_registerClassPair(class: Id) void;
extern "c" fn class_addMethod(class: Id, name: Sel, imp: *const anyopaque, types: [*:0]const u8) bool;

/// Sends `selector` with up to five arguments; arm64 needs the exact signature, not varargs.
fn send(comptime R: type, target: Id, selector: [*:0]const u8, args: anytype) R {
    const s = sel_registerName(selector);
    const T = @TypeOf(args);
    const fields = @typeInfo(T).@"struct".field_types;
    return switch (fields.len) {
        0 => @as(*const fn (Id, Sel) callconv(.c) R, @ptrCast(&objc_msgSend))(target, s),
        1 => @as(*const fn (Id, Sel, fields[0]) callconv(.c) R, @ptrCast(&objc_msgSend))(target, s, args[0]),
        2 => @as(*const fn (Id, Sel, fields[0], fields[1]) callconv(.c) R, @ptrCast(&objc_msgSend))(target, s, args[0], args[1]),
        3 => @as(*const fn (Id, Sel, fields[0], fields[1], fields[2]) callconv(.c) R, @ptrCast(&objc_msgSend))(target, s, args[0], args[1], args[2]),
        4 => @as(*const fn (Id, Sel, fields[0], fields[1], fields[2], fields[3]) callconv(.c) R, @ptrCast(&objc_msgSend))(target, s, args[0], args[1], args[2], args[3]),
        5 => @as(*const fn (Id, Sel, fields[0], fields[1], fields[2], fields[3], fields[4]) callconv(.c) R, @ptrCast(&objc_msgSend))(target, s, args[0], args[1], args[2], args[3], args[4]),
        else => @compileError("too many arguments"),
    };
}
fn class(name: [*:0]const u8) Id {
    return objc_getClass(name);
}
fn string(value: [*:0]const u8) Id {
    return send(Id, class("NSString"), "stringWithUTF8String:", .{value});
}
fn stringOf(allocator: std.mem.Allocator, value: []const u8) Id {
    const z = allocator.dupeSentinel(u8, value, 0) catch return string("");
    defer allocator.free(z);
    return string(z);
}
/// Defines an Objective-C subclass with the given methods.
fn subclass(superclass: [*:0]const u8, name: [*:0]const u8, methods: []const struct { [*:0]const u8, *const anyopaque, [*:0]const u8 }) Id {
    const result = objc_allocateClassPair(class(superclass), name, 0);
    for (methods) |method| _ = class_addMethod(result, sel_registerName(method[0]), method[1], method[2]);
    objc_registerClassPair(result);
    return result;
}

// Core Graphics and Core Foundation.
const NSSize = extern struct { width: f64, height: f64 };
const NSPoint = extern struct { x: f64, y: f64 };
const NSRect = extern struct { x: f64, y: f64, width: f64, height: f64 };
extern "c" fn CGColorSpaceCreateDeviceRGB() ?*anyopaque;
extern "c" fn CGColorSpaceRelease(space: ?*anyopaque) void;
extern "c" fn CFDataCreate(allocator: ?*anyopaque, bytes: [*]const u8, length: isize) ?*anyopaque;
extern "c" fn CFRelease(value: ?*anyopaque) void;
extern "c" fn CGDataProviderCreateWithCFData(value: ?*anyopaque) ?*anyopaque;
extern "c" fn CGDataProviderRelease(provider: ?*anyopaque) void;
extern "c" fn CGImageCreate(width: usize, height: usize, bits_per_component: usize, bits_per_pixel: usize, bytes_per_row: usize, space: ?*anyopaque, info: u32, provider: ?*anyopaque, decode: ?[*]const f64, interpolate: bool, intent: i32) ?*anyopaque;
extern "c" fn CGImageRelease(image: ?*anyopaque) void;

/// A CGImage of premultiplied native-endian ARGB pixels; the caller releases it.
fn cgImage(pixels: raster.Buffer) ?*anyopaque {
    const bytes = std.mem.sliceAsBytes(pixels.pixels);
    const copy = CFDataCreate(null, bytes.ptr, @intCast(bytes.len)) orelse return null;
    defer CFRelease(copy);
    const provider = CGDataProviderCreateWithCFData(copy) orelse return null;
    defer CGDataProviderRelease(provider);
    const space = CGColorSpaceCreateDeviceRGB();
    defer CGColorSpaceRelease(space);
    // kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little.
    return CGImageCreate(pixels.width, pixels.height, 8, 32, pixels.width * 4, space, 2 | (2 << 12), provider, null, false, 0);
}

/// An NSImage of the pixels, `scale` pixels per point.
fn image(pixels: raster.Buffer, scale: u32) Id {
    const cg = cgImage(pixels) orelse return null;
    defer CGImageRelease(cg);
    const points: f64 = @floatFromInt(scale);
    const size: NSSize = .{ .width = @as(f64, @floatFromInt(pixels.width)) / points, .height = @as(f64, @floatFromInt(pixels.height)) / points };
    const result = send(Id, send(Id, class("NSImage"), "alloc", .{}), "initWithCGImage:size:", .{ cg, size });
    return send(Id, result, "autorelease", .{});
}

/// Left to right; macOS hides the leftmost items first when the menu bar is full.
const Kind = enum { claude, monitors, disk };
/// Widgets whose readings come from the network, fetched off the main thread.
const usage_kinds = [_]Kind{.claude};

/// The Linux usage popup: the same view, in a borderless panel under the item.
const Popup = struct {
    view: native.Usage,
    window: Id = null,
    content: Id = null,
    open: bool = false,
    /// When it last closed; a click on the item that closed it must not reopen it.
    closed_at: i96 = 0,
};

const Widget = struct {
    kind: Kind,
    view: native.View,
    item: Id = null,
    menu: Id = null,
    popup: ?Popup = null,
    /// Menu lines: the tooltip, then usage details.
    lines: std.ArrayList([]u8) = .empty,
    dirty: bool = true,

    fn source(self: *const Widget) []const u8 {
        return @tagName(self.kind);
    }
    fn button(self: *const Widget) Id {
        return send(Id, self.item, "button", .{});
    }

    fn apply(self: *Widget, allocator: std.mem.Allocator, update: data.Update) void {
        if (update.monitors) |graphs| {
            for (graphs[0..@min(3, graphs.len)], &self.view.graphs) |graph, *shown| _ = widgets.update_graph(allocator, shown, graph);
        } else if (update.items) |items| widgets.setItems(allocator, &self.view, items);
        if (self.view.usage) widgets.setWindows(&self.view, update.windows);
        if (self.popup) |*popup| widgets.setUsage(allocator, &popup.view, update);
        self.clearLines(allocator);
        if (update.monitors) |graphs| {
            for (graphs) |graph| self.addLines(allocator, graph.tooltip);
        } else if (update.tooltip.len != 0) self.addLines(allocator, update.tooltip) else if (update.items) |items| {
            for (items) |entry| self.addLines(allocator, entry.tooltip);
        }
        self.dirty = true;
    }
    fn clearLines(self: *Widget, allocator: std.mem.Allocator) void {
        for (self.lines.items) |line| allocator.free(line);
        self.lines.clearRetainingCapacity();
    }
    fn addLines(self: *Widget, allocator: std.mem.Allocator, value: []const u8) void {
        var parts = std.mem.splitScalar(u8, value, '\n');
        while (parts.next()) |part| self.addLine(allocator, allocator.dupe(u8, part) catch return);
    }
    fn addLine(self: *Widget, allocator: std.mem.Allocator, line: []u8) void {
        self.lines.append(allocator, line) catch allocator.free(line);
    }

    fn deinit(self: *Widget, allocator: std.mem.Allocator) void {
        self.clearLines(allocator);
        self.lines.deinit(allocator);
        self.view.deinit(allocator);
        if (self.popup) |*popup| popup.view.deinit(allocator);
    }
};

/// Usage replies, handed from the fetching thread to the main thread.
const Mailbox = struct {
    mutex: std.Io.Mutex = .init,
    replies: [usage_kinds.len]?Reply = @splat(null),
    refresh: std.atomic.Value(bool) = .init(false),

    const Reply = struct { arena: std.heap.ArenaAllocator, update: data.Update };
};

const App = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    resources: *Resources,
    zone: Zone,
    widgets: [@typeInfo(Kind).@"enum".field_names.len]Widget,
    monitor: data.Monitor,
    mailbox: Mailbox = .{},
    disk_ticks: u32 = 0,
    dark: ?bool = null,
    height: f64 = 24,
    scale: u32 = 2,

    fn widget(self: *App, kind: Kind) *Widget {
        return &self.widgets[@backingInt(kind)];
    }

    fn tick(self: *App) void {
        self.followAppearance();
        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer arena.deinit();
        if (self.monitor.sample(arena.allocator(), self.io, false)) |update| {
            self.widget(.monitors).apply(self.allocator, update);
        } else |err| std.log.warn("monitors: {s}", .{@errorName(err)});
        if (self.disk_ticks == 0) {
            if (data.sample(arena.allocator(), self.io, self.environ, &self.zone, "disk", false)) |update| {
                self.widget(.disk).apply(self.allocator, update);
            } else |_| {}
        }
        self.disk_ticks = (self.disk_ticks + 1) % 30;
        self.mailbox.mutex.lockUncancelable(self.io);
        var replies = self.mailbox.replies;
        self.mailbox.replies = @splat(null);
        self.mailbox.mutex.unlock(self.io);
        for (&replies, usage_kinds) |*reply, kind| if (reply.*) |*value| {
            const w = self.widget(kind);
            w.apply(self.allocator, value.update);
            value.arena.deinit();
            if (w.popup) |*popup| if (popup.open) self.paintPopup(w, popup);
        };
        for (&self.widgets) |*w| if (w.dirty) self.render(w);
    }

    /// Menu bar text is dark on a light bar and light on a dark one.
    fn followAppearance(self: *App) void {
        const appearance = send(Id, self.widgets[0].button(), "effectiveAppearance", .{});
        const name = send(?[*:0]const u8, send(Id, appearance, "name", .{}), "UTF8String", .{}) orelse return;
        const dark = std.mem.indexOf(u8, std.mem.span(name), "Dark") != null;
        if (self.dark == dark) return;
        self.dark = dark;
        const color: raster.Color = if (dark) .{ .red = 1, .green = 1, .blue = 1 } else .{ .red = 0, .green = 0, .blue = 0, .alpha = 0.85 };
        for (&self.widgets) |*w| {
            w.view.setForeground(color);
            w.dirty = true;
        }
    }

    /// A buffer of `width` by `height` points at the screen's scale; the caller frees its pixels.
    fn buffer(self: *App, width: u32, height: u32) ?raster.Buffer {
        const pixel_width = width * self.scale;
        const pixel_height = height * self.scale;
        const pixels = self.allocator.alloc(u32, @as(usize, pixel_width) * pixel_height) catch return null;
        return .{ .pixels = pixels, .width = pixel_width, .height = pixel_height };
    }

    fn render(self: *App, w: *Widget) void {
        w.dirty = false;
        w.view.prepare(self.allocator, self.scale, self.height) catch |err| {
            std.log.warn("{s} layout: {s}", .{ w.source(), @errorName(err) });
            return;
        };
        const target = self.buffer(w.view.width, @intFromFloat(self.height)) orelse return;
        defer self.allocator.free(target.pixels);
        w.view.paint(target);
        self.dump(w.source(), target, w.lines.items);
        send(void, w.button(), "setImage:", .{image(target, self.scale)});
        if (w.menu != null) self.fillMenu(w);
    }

    /// With DESKTOP_MACOS_DUMP set, writes `name`.png and its menu lines as `name`.txt there.
    fn dump(self: *App, name: []const u8, pixels: raster.Buffer, lines: []const []const u8) void {
        const dir = self.environ.get("DESKTOP_MACOS_DUMP") orelse return;
        const encoded = @import("desktop-png.zig").encode(self.allocator, .{
            .pixels = std.mem.sliceAsBytes(pixels.pixels),
            .width = pixels.width,
            .height = pixels.height,
            .stride = @as(usize, pixels.width) * 4,
            .alpha = true,
        }) catch return;
        defer self.allocator.free(encoded);
        const path = std.fmt.allocPrint(self.allocator, "{s}/{s}.png", .{ dir, name }) catch return;
        defer self.allocator.free(path);
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = encoded }) catch |err| std.log.warn("dump {s}: {s}", .{ path, @errorName(err) });
        const text = std.mem.join(self.allocator, "\n", lines) catch return;
        defer self.allocator.free(text);
        const text_path = std.fmt.allocPrint(self.allocator, "{s}/{s}.txt", .{ dir, name }) catch return;
        defer self.allocator.free(text_path);
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = text_path, .data = text }) catch {};
    }

    fn fillMenu(self: *App, w: *Widget) void {
        send(void, w.menu, "removeAllItems", .{});
        for (w.lines.items) |line| {
            if (line.len == 0) continue;
            const entry = send(Id, send(Id, class("NSMenuItem"), "alloc", .{}), "initWithTitle:action:keyEquivalent:", .{ stringOf(self.allocator, std.mem.trim(u8, line, " ")), @as(Sel, null), string("") });
            send(void, w.menu, "addItem:", .{entry});
            send(void, entry, "release", .{});
        }
        send(void, w.menu, "addItem:", .{send(Id, class("NSMenuItem"), "separatorItem", .{})});
        const quit = send(Id, send(Id, class("NSMenuItem"), "alloc", .{}), "initWithTitle:action:keyEquivalent:", .{ string("Quit"), sel_registerName("terminate:"), string("q") });
        send(void, w.menu, "addItem:", .{quit});
        send(void, quit, "release", .{});
    }

    /// The widget whose popup is open, if any.
    fn openPopup(self: *App) ?*Widget {
        for (&self.widgets) |*w| if (w.popup) |popup| if (popup.open) return w;
        return null;
    }

    fn toggle(self: *App, w: *Widget) void {
        const popup = &(w.popup orelse return);
        if (popup.open) return self.hide(w);
        // The click that took focus from an open popup arrives after it closed.
        const now = std.Io.Clock.awake.now(self.io).nanoseconds;
        if (now - popup.closed_at < 300 * std.time.ns_per_ms) return;
        self.show(w, popup);
    }

    fn show(self: *App, w: *Widget, popup: *Popup) void {
        if (self.openPopup()) |other| self.hide(other);
        popup.view.pressed = false;
        popup.view.hovered = false;
        popup.view.keyboard_focus = true;
        if (popup.window == null) {
            const window = send(Id, send(Id, panel_class, "alloc", .{}), "initWithContentRect:styleMask:backing:defer:", .{
                NSRect{ .x = 0, .y = 0, .width = 1, .height = 1 },
                @as(usize, 0), // NSWindowStyleMaskBorderless
                @as(usize, 2), // NSBackingStoreBuffered
                false,
            });
            send(void, window, "setOpaque:", .{false});
            send(void, window, "setBackgroundColor:", .{send(Id, class("NSColor"), "clearColor", .{})});
            send(void, window, "setHasShadow:", .{true});
            // NSPopUpMenuWindowLevel, above the menu bar like a menu.
            send(void, window, "setLevel:", .{@as(isize, 101)});
            send(void, window, "setReleasedWhenClosed:", .{false});
            send(void, window, "setDelegate:", .{receiver});
            const content = send(Id, send(Id, popup_view_class, "alloc", .{}), "initWithFrame:", .{NSRect{ .x = 0, .y = 0, .width = 1, .height = 1 }});
            send(void, content, "setWantsLayer:", .{true});
            // Mouse moved, entered and exited, always, over the visible rect.
            const tracking = send(Id, send(Id, class("NSTrackingArea"), "alloc", .{}), "initWithRect:options:owner:userInfo:", .{ NSRect{ .x = 0, .y = 0, .width = 0, .height = 0 }, @as(usize, 0x1 | 0x2 | 0x80 | 0x200), content, @as(Id, null) });
            send(void, content, "addTrackingArea:", .{tracking});
            send(void, tracking, "release", .{});
            send(void, window, "setContentView:", .{content});
            send(void, content, "release", .{});
            popup.window = window;
            popup.content = content;
        }
        popup.open = true;
        self.paintPopup(w, popup);
        const ns_app = send(Id, class("NSApplication"), "sharedApplication", .{});
        send(void, ns_app, "activateIgnoringOtherApps:", .{true});
        send(void, popup.window, "makeKeyAndOrderFront:", .{@as(Id, null)});
        _ = send(bool, popup.window, "makeFirstResponder:", .{popup.content});
    }

    fn hide(self: *App, w: *Widget) void {
        const popup = &(w.popup orelse return);
        if (!popup.open) return;
        popup.open = false;
        popup.closed_at = std.Io.Clock.awake.now(self.io).nanoseconds;
        send(void, popup.window, "orderOut:", .{@as(Id, null)});
    }

    /// Paints the popup and places it under its item, inside the screen.
    fn paintPopup(self: *App, w: *Widget, popup: *Popup) void {
        popup.view.prepare(self.allocator, self.scale) catch |err| {
            std.log.warn("{s} popup layout: {s}", .{ w.source(), @errorName(err) });
            return;
        };
        const target = self.buffer(popup.view.width, popup.view.height) orelse return;
        defer self.allocator.free(target.pixels);
        popup.view.paint(target);
        self.dump("usage-popup", target, &.{});
        const width: f64 = @floatFromInt(popup.view.width);
        const height: f64 = @floatFromInt(popup.view.height);
        const item = send(NSRect, send(Id, w.button(), "window", .{}), "frame", .{});
        const screen = send(NSRect, send(Id, send(Id, w.button(), "window", .{}), "screen", .{}), "visibleFrame", .{});
        const x = std.math.clamp(item.x + item.width / 2 - width / 2, screen.x + 8, screen.x + screen.width - width - 8);
        const frame: NSRect = .{ .x = x, .y = screen.y + screen.height - height - 4, .width = width, .height = height };
        send(void, popup.window, "setFrame:display:", .{ frame, true });
        send(void, popup.content, "setFrame:", .{NSRect{ .x = 0, .y = 0, .width = width, .height = height }});
        const cg = cgImage(target) orelse return;
        defer CGImageRelease(cg);
        const layer = send(Id, popup.content, "layer", .{});
        send(void, layer, "setContentsScale:", .{@as(f64, @floatFromInt(self.scale))});
        send(void, layer, "setContents:", .{cg});
    }

    /// Asks the fetcher for fresh usage, as the popup's refresh button does on Linux.
    fn refresh(self: *App) void {
        for (usage_kinds) |kind| {
            const w = self.widget(kind);
            const popup = &(w.popup orelse continue);
            if (!popup.view.enabled) continue;
            popup.view.enabled = false;
            popup.view.checked.set(self.allocator, "Refreshing…");
            if (popup.open) self.paintPopup(w, popup);
        }
        self.mailbox.refresh.store(true, .release);
    }

    /// Fetches usage every two minutes, or sooner when asked.
    fn fetchUsage(self: *App) void {
        while (true) {
            for (usage_kinds, 0..) |kind, i| {
                var arena: std.heap.ArenaAllocator = .init(self.allocator);
                const update = data.sample(arena.allocator(), self.io, self.environ, &self.zone, @tagName(kind), false) catch |err| {
                    std.log.warn("{t} usage: {s}", .{ kind, @errorName(err) });
                    arena.deinit();
                    continue;
                };
                self.mailbox.mutex.lockUncancelable(self.io);
                if (self.mailbox.replies[i]) |*old| old.arena.deinit();
                self.mailbox.replies[i] = .{ .arena = arena, .update = update };
                self.mailbox.mutex.unlock(self.io);
            }
            var waited: u32 = 0;
            while (waited < 120 and !self.mailbox.refresh.swap(false, .acq_rel)) : (waited += 1) {
                self.io.sleep(.fromSeconds(1), .awake) catch return;
            }
        }
    }
};

var app: *App = undefined;
var receiver: Id = null;
var panel_class: Id = null;
var popup_view_class: Id = null;

fn onTick(_: Id, _: Sel, _: Id) callconv(.c) void {
    app.tick();
}
fn onToggle(_: Id, _: Sel, sender: Id) callconv(.c) void {
    for (&app.widgets) |*w| if (w.button() == sender) return app.toggle(w);
}
fn onResignKey(_: Id, _: Sel, _: Id) callconv(.c) void {
    if (app.openPopup()) |w| app.hide(w);
}
fn yes(_: Id, _: Sel) callconv(.c) bool {
    return true;
}
fn acceptsFirstMouse(_: Id, _: Sel, _: Id) callconv(.c) bool {
    return true;
}

/// The open popup and the pointer in its view's points, top-left origin.
fn pointer(event: Id) ?struct { *Widget, *Popup, NSPoint } {
    const w = app.openPopup() orelse return null;
    const popup = &w.popup.?;
    const location = send(NSPoint, event, "locationInWindow", .{});
    return .{ w, popup, send(NSPoint, popup.content, "convertPoint:fromView:", .{ location, @as(Id, null) }) };
}
fn onRefreshButton(popup: *const Popup, point: NSPoint) bool {
    return popup.view.refreshRect().contains(point.x, point.y);
}
fn mouseDown(_: Id, _: Sel, event: Id) callconv(.c) void {
    const w, const popup, const point = pointer(event) orelse return;
    popup.view.keyboard_focus = false;
    popup.view.pressed = popup.view.enabled and onRefreshButton(popup, point);
    app.paintPopup(w, popup);
}
fn mouseUp(_: Id, _: Sel, event: Id) callconv(.c) void {
    const w, const popup, const point = pointer(event) orelse return;
    const activate = popup.view.pressed and onRefreshButton(popup, point);
    popup.view.pressed = false;
    if (activate) app.refresh() else app.paintPopup(w, popup);
}
fn mouseMoved(_: Id, _: Sel, event: Id) callconv(.c) void {
    const w, const popup, const point = pointer(event) orelse return;
    const hovered = onRefreshButton(popup, point);
    if (popup.view.hovered == hovered) return;
    popup.view.hovered = hovered;
    app.paintPopup(w, popup);
}
fn mouseExited(_: Id, _: Sel, _: Id) callconv(.c) void {
    const w = app.openPopup() orelse return;
    const popup = &w.popup.?;
    if (!popup.view.hovered) return;
    popup.view.hovered = false;
    app.paintPopup(w, popup);
}
fn keyDown(_: Id, _: Sel, event: Id) callconv(.c) void {
    const w = app.openPopup() orelse return;
    const popup = &w.popup.?;
    switch (send(u16, event, "keyCode", .{})) {
        53 => app.hide(w), // Escape
        48 => popup.view.keyboard_focus = true, // Tab
        36, 76, 49 => app.refresh(), // Return, keypad Enter, Space
        else => return,
    }
    if (popup.open) app.paintPopup(w, popup);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const environ = init.environ_map;
    try @import("desktop-paths.zig").setupDataDirs(environ, allocator);
    var resources: Resources = .init(allocator, std.heap.page_allocator, io, environ);
    defer resources.deinit();

    const ns_app = send(Id, class("NSApplication"), "sharedApplication", .{});
    // NSApplicationActivationPolicyAccessory: no Dock icon or menu.
    _ = send(bool, ns_app, "setActivationPolicy:", .{@as(isize, 1)});

    receiver = send(Id, subclass("NSObject", "DesktopZigTarget", &.{
        .{ "tick:", @ptrCast(&onTick), "v@:@" },
        .{ "toggle:", @ptrCast(&onToggle), "v@:@" },
        .{ "windowDidResignKey:", @ptrCast(&onResignKey), "v@:@" },
    }), "new", .{});
    // Borderless windows refuse key status, which keyboard input and closing on focus loss need.
    panel_class = subclass("NSPanel", "DesktopZigPanel", &.{
        .{ "canBecomeKeyWindow", @ptrCast(&yes), "B@:" },
    });
    popup_view_class = subclass("NSView", "DesktopZigUsageView", &.{
        .{ "isFlipped", @ptrCast(&yes), "B@:" },
        .{ "acceptsFirstResponder", @ptrCast(&yes), "B@:" },
        .{ "acceptsFirstMouse:", @ptrCast(&acceptsFirstMouse), "B@:@" },
        .{ "mouseDown:", @ptrCast(&mouseDown), "v@:@" },
        .{ "mouseUp:", @ptrCast(&mouseUp), "v@:@" },
        .{ "mouseMoved:", @ptrCast(&mouseMoved), "v@:@" },
        .{ "mouseExited:", @ptrCast(&mouseExited), "v@:@" },
        .{ "keyDown:", @ptrCast(&keyDown), "v@:@" },
    });

    var state: App = .{
        .allocator = allocator,
        .io = io,
        .environ = environ,
        .resources = &resources,
        .zone = Zone.load(allocator, io, environ),
        .monitor = try data.Monitor.init(allocator, io),
        .widgets = undefined,
    };
    defer state.zone.deinit();
    for (&state.widgets, 0..) |*w, i| {
        const kind: Kind = @fromBackingInt(@intCast(i));
        const usage = data.isUsage(@tagName(kind));
        w.* = .{
            .kind = kind,
            .view = .{
                .resources = &resources,
                .renderer = .{ .resources = &resources },
                .monitors = kind == .monitors,
                .compact = true,
                // The menu bar is shared with other items: unlabeled graphs of the latest 30 samples.
                .graph_width = 30,
                .usage = usage,
                .disk = kind == .disk,
            },
            .popup = if (usage) .{ .view = .{ .resources = &resources, .renderer = .{ .resources = &resources }, .checked = .{ .value = "Loading…" } } } else null,
        };
    }
    defer for (&state.widgets) |*w| w.deinit(allocator);
    app = &state;

    const bar = send(Id, class("NSStatusBar"), "systemStatusBar", .{});
    state.height = @min(send(f64, bar, "thickness", .{}), 24);
    const screen = send(Id, class("NSScreen"), "mainScreen", .{});
    state.scale = @intFromFloat(@max(1, @round(send(f64, screen, "backingScaleFactor", .{}))));
    // Status items fill in from the right, so add the rightmost first.
    var order = std.mem.reverseIterator(&state.widgets);
    while (order.nextPtr()) |w| {
        // NSVariableStatusItemLength.
        w.item = send(Id, send(Id, bar, "statusItemWithLength:", .{@as(f64, -1)}), "retain", .{});
        if (w.popup != null) {
            send(void, w.button(), "setTarget:", .{receiver});
            send(void, w.button(), "setAction:", .{sel_registerName("toggle:")});
        } else {
            w.menu = send(Id, send(Id, class("NSMenu"), "alloc", .{}), "init", .{});
            send(void, w.item, "setMenu:", .{w.menu});
        }
    }
    for (usage_kinds) |kind| {
        widgets.setItems(allocator, &state.widget(kind).view, &.{.{ .icon = data.usageIcon(@tagName(kind)), .text = "…" }});
    }

    var fetcher = try io.concurrent(App.fetchUsage, .{&state});
    defer fetcher.cancel(io);
    state.tick();
    _ = send(Id, class("NSTimer"), "scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:", .{ @as(f64, 1), receiver, sel_registerName("tick:"), @as(Id, null), true });
    send(void, ns_app, "run", .{});
}
