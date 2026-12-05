//! Toplevel windows on the loop's shared Wayland connection, with explicit lifetimes.
//! Owner callbacks run outside Wayland dispatch so they may destroy windows.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const mainloop = @import("desktop-loop");
pub const wire = @import("desktop-surface.zig");
const Resources = @import("desktop-resources.zig").Resources;

/// The windows on one loop and their hold on its shared connection.
/// The loop keeps it under `key` while it exists.
const Display = struct {
    allocator: std.mem.Allocator,
    loop: *mainloop.MainLoop,
    client: *wire.Client,
    listener: wire.Listener = undefined,
    windows: std.ArrayList(*Window) = .empty,

    const key = "desktop-window.display";

    fn create(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop) !*Display {
        const self = try a.create(Display);
        errdefer a.destroy(self);
        const client = try wire.Client.acquire(a, io, environ, loop);
        errdefer client.release();
        self.* = .{ .allocator = a, .loop = loop, .client = client };
        self.listener = .{ .callbacks = .{ .removed = &removed }, .data = self };
        try client.subscribe(&self.listener);
        errdefer client.unsubscribe(&self.listener);
        try loop.setShared(key, self);
        return self;
    }

    fn destroy(self: *Display) void {
        self.loop.setShared(key, null) catch unreachable;
        self.windows.deinit(self.allocator);
        self.client.unsubscribe(&self.listener);
        self.client.release();
        self.allocator.destroy(self);
    }

    fn removed(context: ?*anyopaque, output: *wire.Output) void {
        const self: *Display = @ptrCast(@alignCast(context));
        for (self.windows.items) |window| if (window.surface) |surface| if (surface.output == output) {
            window.surface = null; // Client owns destruction after this callback.
            window.close();
        };
    }
};

/// Releases the connection that `loop`'s windows kept for clipboard ownership
/// after the last of them closed.
pub fn deinit(loop: *mainloop.MainLoop) void {
    const display = loop.getShared(Display, Display.key) orelse return;
    std.debug.assert(display.windows.items.len == 0);
    display.destroy();
}

pub const Window = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    /// Fonts, icons and directories for what the window shows.
    resources: *Resources,
    display: *Display,
    surface: ?*wire.Surface,
    context: ?*anyopaque,
    closed: ?*const fn (?*anyopaque) void = null,
    parent: ?*Window = null,
    closing: bool = false,
    idle: u32 = 0,

    pub fn create(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources, title: [:0]const u8, namespace: [:0]const u8, width: u32, height: u32, paint: wire.PixelPaint, context: ?*anyopaque) !*Window {
        const self = try a.create(Window);
        errdefer a.destroy(self);
        const existing = loop.getShared(Display, Display.key);
        const fresh = existing == null;
        const display = existing orelse try Display.create(a, io, environ, loop);
        errdefer if (fresh) display.destroy();
        const client = display.client;
        if (client.outputs.items.len == 0) return error.DisplayUnavailable;
        const output = client.outputs.items[0];
        const surface = try wire.Surface.createPixels(output, .{ .namespace = namespace, .title = title, .role = .toplevel, .width = width, .height = @min(height, @as(u32, @intCast(@max(120, output.height() - 60)))), .interactive = true, .cursor = .arrow }, paint, context);
        errdefer surface.destroy();
        self.* = .{ .allocator = a, .io = io, .environ = environ, .loop = loop, .resources = resources, .display = display, .surface = surface, .context = context };
        try display.windows.append(display.allocator, self);
        errdefer _ = display.windows.pop();
        return self;
    }
    pub fn show(self: *Window) !void {
        if (self.closing) return;
        const surface = self.surface orelse return error.DisplayUnavailable;
        const mapped = surface.role != null;
        try surface.show();
        if (mapped) surface.present();
        if (self.parent) |parent| if (parent.surface) |other| if (other.toplevel != null and surface.toplevel != null) {
            surface.toplevel.?.set_parent(other.toplevel);
            surface.client.flush();
        };
    }
    pub fn hide(self: *Window) void {
        if (self.surface) |surface| surface.hide();
    }
    pub fn blocked(self: *Window) bool {
        for (self.display.windows.items) |child| if (child.parent == self and !child.closing) {
            if (child.surface) |surface| if (surface.role != null) return true;
        };
        return false;
    }
    pub fn redraw(self: *Window) void {
        if (!self.closing) if (self.surface) |surface| surface.redraw();
    }
    pub fn setTitle(self: *Window, title: [:0]const u8) void {
        const surface = self.surface orelse return;
        surface.options.title = title;
        if (surface.toplevel) |toplevel| {
            toplevel.set_title(title);
            surface.client.flush();
        }
    }
    pub fn setSize(self: *Window, width: u32, height: u32) void {
        if (self.surface) |surface| {
            surface.options.width = width;
            surface.options.height = height;
            surface.pending_width = width;
            surface.pending_height = height;
            if (surface.configured) {
                surface.width = width;
                surface.height = height;
                surface.redraw();
            }
        }
    }
    pub fn close(self: *Window) void {
        if (self.closing) return;
        self.closing = true;
        for (self.display.windows.items) |child| if (child.parent == self) child.close();
        if (self.surface) |surface| if (!surface.rendering) surface.hide();
        self.idle = self.loop.idle(self, deliverClose);
    }
    fn deliverClose(self: *Window) bool {
        self.idle = 0;
        self.hide();
        if (self.closed) |callback| callback(self.context);
        return false;
    }
    pub fn destroy(self: *Window) void {
        if (self.idle != 0) _ = self.loop.remove(self.idle);
        for (self.display.windows.items) |child| if (child.parent == self) {
            child.parent = null;
            child.close();
        };
        if (self.surface) |surface| surface.destroy();
        for (self.display.windows.items, 0..) |window, index| if (window == self) {
            _ = self.display.windows.orderedRemove(index);
            break;
        };
        const display = self.display;
        self.allocator.destroy(self);
        if (display.windows.items.len == 0) {
            // Clipboard ownership survives closing the last form, just as it
            // does for a toolkit display. Reuse that connection for later UI.
            var serving_clipboard = false;
            for (display.client.seats.items) |seat| if (seat.clipboard) |device| {
                serving_clipboard = serving_clipboard or device.source != null;
            };
            display.windows.clearAndFree(display.allocator);
            if (!serving_clipboard) display.destroy();
        }
    }
};
