//! Native capture requests on the portal's MainLoop.
const native = @import("desktop-surface.zig");
const form = @import("desktop-form.zig");
const std = @import("std");
const fdio = @import("desktop-fd");
const keyboard = @import("desktop-keyboard.zig");
const mainloop = @import("desktop-loop");
const Resources = @import("desktop-resources.zig").Resources;
const sc = @import("desktop-screenshot.zig");
pub const Image = @import("desktop-image.zig").Image;
const portal_options = @import("desktop-portal-options.zig");
const dbus = @import("dbus");
const Options = portal_options.Options(error.InvalidScreenshotOptions);
pub const Completion = portal_options.Completion;

/// Captures through the loop's shared Wayland connection, finishing from the
/// main loop once the frame is ready.
pub const Capture = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    client: *native.Client,
    frame: ?sc.FrameCapture = null,
    /// Completes the capture after the dispatch that finished its frame.
    complete_idle: u32 = 0,
    timeout: u32 = 0,
    // A successful callback owns the image and frees it with this allocator.
    callback: *const fn (?*anyopaque, ?Image) void,
    data: ?*anyopaque,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, name: []const u8, cursor: bool, callback: *const fn (?*anyopaque, ?Image) void, data: ?*anyopaque) !*Capture {
        const self = try allocator.create(Capture);
        errdefer allocator.destroy(self);
        const client = try native.Client.acquire(allocator, io, environ, loop);
        errdefer client.release();
        self.* = .{ .allocator = allocator, .io = io, .loop = loop, .client = client, .callback = callback, .data = data };
        try self.next(name, cursor);
        return self;
    }
    pub fn next(self: *Capture, name: []const u8, cursor: bool) !void {
        self.clearFrame();
        if (!self.client.hasCapture()) return error.NoScreencopy;
        const target = for (self.client.outputs.items) |item| {
            if (std.mem.eql(u8, std.mem.sliceTo(&item.label, 0), name)) break item;
        } else return error.OutputUnavailable;
        self.frame = .{ .shm = self.client.shm.?, .finished = &finished, .finished_context = self };
        try self.frame.?.start(self.client, target.proxy, cursor);
        self.client.flush();
        if (self.client.failed) return error.CaptureFailed;
        self.timeout = self.loop.timeoutSeconds(10, self, expired);
    }
    /// Whether a frame is still on its way.
    pub fn busy(self: *const Capture) bool {
        return self.timeout != 0 or self.complete_idle != 0;
    }
    fn clearFrame(self: *Capture) void {
        if (self.complete_idle != 0) _ = self.loop.remove(self.complete_idle);
        self.complete_idle = 0;
        if (self.frame) |*frame| frame.deinit();
        self.frame = null;
    }
    pub fn destroy(self: *Capture) void {
        if (self.timeout != 0) _ = self.loop.remove(self.timeout);
        self.clearFrame();
        self.client.release();
        self.allocator.destroy(self);
    }
    fn expired(self: *Capture) bool {
        self.timeout = 0;
        if (self.complete_idle != 0) _ = self.loop.remove(self.complete_idle);
        self.complete_idle = 0;
        self.callback(self.data, null);
        return false;
    }
    fn finished(context: ?*anyopaque) void {
        const self: *Capture = @ptrCast(@alignCast(context));
        if (self.complete_idle == 0) self.complete_idle = self.loop.idle(self, complete);
    }
    fn complete(self: *Capture) bool {
        self.complete_idle = 0;
        if (self.timeout != 0) _ = self.loop.remove(self.timeout);
        self.timeout = 0;
        const frame = &self.frame.?;
        const result = if (frame.done and !frame.failed) image(self.allocator, frame) catch null else null;
        // Ownership passes to the callback, which may destroy this capture.
        self.callback(self.data, result);
        return false;
    }
};

/// Copy XRGB/ARGB capture pixels into an owned, top-down Zig image.
pub fn image(allocator: std.mem.Allocator, frame: *const sc.FrameCapture) !Image {
    if (frame.memory == null) return error.InvalidFrame;
    if (frame.format != sc.wl.wl_shm.Format.xrgb8888 and frame.format != sc.wl.wl_shm.Format.argb8888) return error.UnsupportedFormat;
    return Image.copy(allocator, .{
        .pixels = frame.memory.?[0..frame.length],
        .width = frame.width,
        .height = frame.height,
        .stride = frame.stride,
        .y_invert = frame.y_invert,
    });
}

pub const Picked = struct { name: [:0]const u8, width: i32, height: i32 };
/// Consent and output selection are shared by screenshots and screencasts.
pub const Picker = struct {
    allocator: std.mem.Allocator,
    ui: *form.Form,
    parent: [:0]u8,
    output: usize,
    area: ?usize = null,
    cancel: usize,
    share: usize,
    responded: bool = false,
    callback: *const fn (?*anyopaque, ?Picked, bool) void,
    data: ?*anyopaque,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, app: [:0]const u8, parent: [:0]const u8, title: [:0]const u8, interactive: bool, callback: *const fn (?*anyopaque, ?Picked, bool) void, data: ?*anyopaque) !*Picker {
        const self = try allocator.create(Picker);
        errdefer allocator.destroy(self);
        const owned_parent = try allocator.dupeSentinel(u8, parent, 0);
        errdefer allocator.free(owned_parent);
        const ui = try form.Form.create(allocator, io, environ, loop, resources, title, self, &action, &changed);
        errdefer ui.deinit();
        _ = try ui.add(.label, app, "", false);
        const output = try ui.add(.choice, "Screen", "", false);
        var choices: std.ArrayList(form.Option) = .empty;
        defer choices.deinit(allocator);
        const surface = ui.window.surface orelse return error.DisplayUnavailable;
        // Checked before the consent window is shown.
        if (!surface.client.hasCapture()) return error.CaptureUnavailable;
        for (surface.client.outputs.items) |item| {
            if (item.width() <= 0 or item.height() <= 0) continue;
            const name = std.mem.sliceTo(&item.label, 0);
            if (name.len != 0) try choices.append(allocator, .{ .id = name, .label = name });
        }
        if (choices.items.len == 0) return error.CaptureUnavailable;
        try ui.setOptions(output, choices.items, true);
        const area = if (interactive) try ui.add(.toggle, "Select an area", "", false) else null;
        const cancel = try ui.add(.button, "Cancel", "", false);
        const share = try ui.add(.button, "Share", "", false);
        ui.pair(cancel, share);
        self.* = .{ .allocator = allocator, .ui = ui, .parent = owned_parent, .output = output, .area = area, .cancel = cancel, .share = share, .callback = callback, .data = data };
        surface.options.parent = owned_parent;
        ui.close_callback = &closed;
        ui.shortcut = &shortcut;
        ui.focus = cancel; // Enter never grants consent by default.
        ui.window.setSize(560, ui.height);
        try ui.window.show();
        return self;
    }
    pub fn destroy(self: *Picker) void {
        self.ui.close_callback = null;
        self.ui.deinit();
        self.allocator.free(self.parent);
        self.allocator.destroy(self);
    }
    fn changed(_: ?*anyopaque, _: usize) void {}
    fn closed(data: ?*anyopaque) void {
        @as(*Picker, @ptrCast(@alignCast(data))).respond(false);
    }
    fn action(data: ?*anyopaque, id: usize) void {
        const self: *Picker = @ptrCast(@alignCast(data));
        self.respond(id == self.share);
    }
    fn shortcut(data: ?*anyopaque, symbol: u32, modifiers: u32) bool {
        if (modifiers & keyboard.alt == 0) return false;
        const self: *Picker = @ptrCast(@alignCast(data));
        switch (symbol) {
            's', 'S' => self.ui.activate(self.share),
            'a', 'A' => if (self.area) |id| self.ui.activate(id),
            'o', 'O' => {
                self.ui.focus = self.output;
                self.ui.redraw();
            },
            else => return false,
        }
        return true;
    }
    fn respond(self: *Picker, accepted: bool) void {
        if (self.responded) return;
        self.responded = true;
        self.ui.window.hide();
        if (accepted) if (self.ui.get(self.output).selectedId()) |name| {
            if (self.ui.window.surface) |surface| for (surface.client.outputs.items) |output| {
                if (!std.mem.eql(u8, std.mem.sliceTo(&output.label, 0), name)) continue;
                if (output.width() <= 0 or output.height() <= 0) break;
                const area = if (self.area) |id| self.ui.get(id).checked else false;
                self.callback(self.data, .{ .name = name, .width = output.width(), .height = output.height() }, area);
                return; // The callback may destroy both the picker and form.
            };
        };
        self.callback(self.data, null, false);
    }
};

pub const Operation = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    resources: *Resources,
    picker: ?*Picker = null,
    capture: ?*Capture = null,
    selection: ?*sc.SelectionOverlay = null,
    timer: u32 = 0,
    name: ?[:0]u8 = null,
    point: bool,
    region: ?sc.Rect = null,
    width: i32 = 0,
    height: i32 = 0,
    callback: Completion,
    data: ?*anyopaque,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, app: [:0]const u8, parent: [:0]const u8, method: []const u8, options: portal_options.Dict, callback: Completion, data: ?*anyopaque) !*Operation {
        const interactive = try Options.boolean(options, "interactive", false);
        _ = try Options.boolean(options, "modal", true);
        const self = try allocator.create(Operation);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = resources, .point = std.mem.eql(u8, method, "PickColor"), .callback = callback, .data = data };
        self.picker = try Picker.create(allocator, io, environ, loop, resources, app, parent, if (self.point) "Pick a color" else "Share a screenshot", interactive and !self.point, &picked, self);
        return self;
    }
    pub fn destroy(self: *Operation) void {
        if (self.timer != 0) _ = self.loop.remove(self.timer);
        if (self.capture) |capture| capture.destroy();
        if (self.picker) |picker| picker.destroy();
        if (self.selection) |selection| selection.destroy();
        if (self.name) |name| self.allocator.free(name);
        self.allocator.destroy(self);
    }
    fn picked(data: ?*anyopaque, output: ?Picked, area: bool) void {
        const self: *Operation = @ptrCast(@alignCast(data));
        const chosen = output orelse return self.finish(1, null);
        self.name = self.allocator.dupeSentinel(u8, chosen.name, 0) catch return self.finish(2, null);
        self.width = chosen.width;
        self.height = chosen.height;
        if (area or self.point) {
            self.selection = sc.SelectionOverlay.start(self.allocator, self.io, self.environ, self.loop, self.resources, .{
                .requested = self.name.?,
                .namespace = "desktop-portal-selection",
                .point = self.point,
                .hint = if (self.point) "Click to pick a color. Esc to cancel." else "Drag to select an area. Esc to cancel.",
                .min_size = 0,
                .cancel_on_other_button = true,
            }) catch return self.finish(2, null);
            // Completion runs outside Wayland dispatch: callbacks can destroy
            // the operation, its input seats, and the private connection.
            self.timer = self.loop.timeout(16, self, selectionFinished);
        } else self.schedule();
    }
    fn selectionFinished(self: *Operation) bool {
        const selection = self.selection.?;
        if (selection.isActive()) return true;
        self.timer = 0;
        selection.hide();
        if (selection.selected) |result| {
            self.width = result.width;
            self.height = result.height;
            self.region = result.rect;
            self.schedule();
        } else self.finish(1, null);
        return false;
    }
    fn schedule(self: *Operation) void {
        self.timer = self.loop.timeout(150, self, startCapture);
    }
    fn startCapture(self: *Operation) bool {
        self.timer = 0;
        self.capture = Capture.create(self.allocator, self.io, self.environ, self.loop, self.name.?, false, &captured, self) catch {
            self.finish(2, null);
            return false;
        };
        return false;
    }
    fn captured(data: ?*anyopaque, source: ?Image) void {
        const self: *Operation = @ptrCast(@alignCast(data));
        const surface = source orelse return self.finish(2, null);
        const allocator = self.allocator;
        defer surface.deinit(allocator);
        const width: i32 = @intCast(surface.width);
        const height: i32 = @intCast(surface.height);
        var x: i32 = 0;
        var y: i32 = 0;
        var w = width;
        var h = height;
        if (self.region) |region| {
            // Native surface coordinates are logical; screencopy pixels are physical.
            x = @intCast(@divFloor(@as(i64, region.x) * width, self.width));
            y = @intCast(@divFloor(@as(i64, region.y) * height, self.height));
            w = @intCast(@divFloor(@as(i64, region.w) * width, self.width));
            h = @intCast(@divFloor(@as(i64, region.h) * height, self.height));
            x = std.math.clamp(x, 0, width - 1);
            y = std.math.clamp(y, 0, height - 1);
            w = std.math.clamp(w, 1, width - x);
            h = std.math.clamp(h, 1, height - y);
        }
        var color: [3]dbus.Value = undefined;
        var entry: portal_options.Dict.Entry = undefined;
        if (self.point) {
            const pixels = surface.pixels;
            const stride = surface.stride;
            const pixel = std.mem.readInt(u32, pixels[@as(usize, @intCast(y)) * stride + @as(usize, @intCast(x)) * 4 ..][0..4], @import("builtin").cpu.arch.endian());
            const channel = struct {
                fn value(bits: u32) dbus.Value {
                    return .{ .double = @as(f64, @floatFromInt(bits & 255)) / 255 };
                }
            }.value;
            color = .{ channel(pixel >> 16), channel(pixel >> 8), channel(pixel) };
            entry = .{ .key = "color", .value = .{ .structure = &color } };
        } else {
            const stride = surface.stride;
            const pixels = surface.pixels;
            const offset = @as(usize, @intCast(y)) * stride + @as(usize, @intCast(x)) * 4;
            const length = @as(usize, @intCast(h - 1)) * stride + @as(usize, @intCast(w)) * 4;
            const encoded = sc.png.encode(allocator, .{
                .pixels = pixels[offset..][0..length],
                .width = @intCast(w),
                .height = @intCast(h),
                .stride = stride,
            }) catch return self.finish(2, null);
            defer allocator.free(encoded);
            const files = @import("desktop-paths.zig");
            const prefix = std.fmt.allocPrint(allocator, "{s}/desktop-screenshot-", .{self.resources.dirs().runtime}) catch return self.finish(2, null);
            defer allocator.free(prefix);
            const created = files.createTemporary(allocator, self.io, prefix) catch return self.finish(2, null);
            const filename = created.path;
            defer allocator.free(filename);
            const io = self.io;
            const file = fdio.blockingFile(created.fd);
            defer file.close(io);
            file.writeStreamingAll(io, encoded) catch {
                std.Io.Dir.cwd().deleteFile(io, filename) catch {};
                return self.finish(2, null);
            };
            const uri = files.fileUri(allocator, filename) catch {
                std.Io.Dir.cwd().deleteFile(io, filename) catch {};
                return self.finish(2, null);
            };
            defer allocator.free(uri);
            entry = .{ .key = "uri", .value = .{ .string = uri } };
            return self.finish(0, .{ .entries = (&entry)[0..1] });
        }
        self.finish(0, .{ .entries = (&entry)[0..1] });
    }
    fn finish(self: *Operation, code: u32, results: ?portal_options.Dict) void {
        self.callback(self.data, code, results orelse portal_options.empty);
    }
};

test "capture images normalize inverted rows and preserve padding and RGB channels" {
    var pixels = [_]u32{ 0x00ff0000, 0x0000ff00, 0xdeadbeef, 0x000000ff, 0x00ffffff, 0xdeadbeef };
    const frame = sc.FrameCapture{
        .shm = undefined,
        .frame = undefined,
        .format = sc.wl.wl_shm.Format.xrgb8888,
        .width = 2,
        .height = 2,
        .stride = 12,
        .memory = @ptrCast(&pixels),
        .length = @sizeOf(@TypeOf(pixels)),
        .y_invert = true,
    };
    const surface = try image(std.testing.allocator, &frame);
    defer surface.deinit(std.testing.allocator);
    const bytes = surface.pixels;
    const stride = surface.stride;
    const endian = @import("builtin").cpu.arch.endian();
    try std.testing.expectEqual(@as(u32, 0xff), std.mem.readInt(u32, bytes[0..4], endian) & 0xffffff);
    try std.testing.expectEqual(@as(u32, 0xffffff), std.mem.readInt(u32, bytes[4..8], endian) & 0xffffff);
    try std.testing.expectEqual(@as(u32, 0xff0000), std.mem.readInt(u32, bytes[stride..][0..4], endian) & 0xffffff);
    var invalid = frame;
    invalid.length -= 1;
    try std.testing.expectError(error.InvalidFrame, image(std.testing.allocator, &invalid));
    invalid = frame;
    invalid.stride = 4;
    try std.testing.expectError(error.InvalidFrame, image(std.testing.allocator, &invalid));
    invalid = frame;
    invalid.format = 0xdeadbeef;
    try std.testing.expectError(error.UnsupportedFormat, image(std.testing.allocator, &invalid));
}
