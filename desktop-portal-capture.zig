//! Native capture requests on the portal's MainLoop.
const native = @import("desktop-surface.zig");
const form = @import("desktop-form.zig");
const std = @import("std");
const raster = @import("desktop-raster.zig");
const prefs = @import("desktop-preferences-view.zig");
const Image = raster.Image;
const keyboard = @import("desktop-xkb.zig");
const mainloop = @import("desktop-loop");
const Resources = @import("desktop-resources.zig").Resources;
const sc = @import("desktop-screenshot.zig");
const portal_options = @import("desktop-portal-options.zig");
const dbus = @import("dbus");
const Options = portal_options.Options(error.InvalidScreenshotOptions);
const Request = @import("desktop-portal.zig").Request;

pub const Capture = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    client: *native.Client,
    frame: ?sc.FrameCapture = null,
    complete_idle: u32 = 0,
    timeout: u32 = 0,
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
        self.frame = .{ .io = self.client.io, .shm = self.client.shm.?, .owner = self };
        try self.frame.?.start(self.client, target.proxy, cursor);
        self.client.flush();
        if (self.client.failed) return error.CaptureFailed;
        self.loop.after(&self.timeout, 10 * 1000, self, expired);
    }
    pub fn busy(self: *const Capture) bool {
        return self.timeout != 0 or self.complete_idle != 0;
    }
    fn clearFrame(self: *Capture) void {
        self.loop.cancel(&self.complete_idle);
        if (self.frame) |*frame| frame.deinit();
        self.frame = null;
    }
    pub fn destroy(self: *Capture) void {
        self.loop.cancel(&self.timeout);
        self.clearFrame();
        self.client.release();
        self.allocator.destroy(self);
    }
    fn expired(self: *Capture) void {
        self.loop.cancel(&self.complete_idle);
        self.callback(self.data, null);
    }
    pub fn finished(self: *Capture) void {
        self.loop.later(&self.complete_idle, self, complete);
    }
    fn complete(self: *Capture) void {
        self.loop.cancel(&self.timeout);
        const frame = &self.frame.?;
        const result = if (frame.done and !frame.failed) image(self.allocator, frame) catch null else null;
        self.callback(self.data, result);
    }
};

pub fn image(allocator: std.mem.Allocator, frame: *const sc.FrameCapture) !Image {
    const mapped = frame.mapped orelse return error.InvalidFrame;
    if (frame.format != sc.wl.wl_shm.Format.xrgb8888 and frame.format != sc.wl.wl_shm.Format.argb8888) return error.UnsupportedFormat;
    if (frame.width == 0 or frame.height == 0 or frame.width > 16384 or frame.height > 16384) return error.InvalidFrame;
    const stride = @as(usize, frame.width) * 4;
    if (frame.stride < stride or mapped.size < @as(usize, frame.stride) * frame.height) return error.InvalidFrame;
    const pixels = try allocator.alignedAlloc(u8, .of(u32), stride * frame.height);
    const endian = @import("builtin").cpu.arch.endian();
    for (0..frame.height) |y| {
        const row = pixels[y * stride ..][0..stride];
        @memcpy(row, mapped.memory[y * frame.stride ..][0..stride]);
        for (0..frame.width) |x| {
            const pixel = row[x * 4 ..][0..4];
            std.mem.writeInt(u32, pixel, std.mem.readInt(u32, pixel, endian) | 0xff000000, endian);
        }
    }
    return .{ .pixels = pixels, .width = frame.width, .height = frame.height, .stride = stride };
}

pub fn encodeCropPng(allocator: std.mem.Allocator, source: Image, x: u32, y: u32, width: u32, height: u32) ![]u8 {
    if (width == 0 or height == 0 or x >= source.width or y >= source.height) return error.InvalidFrame;
    const offset = @as(usize, y) * source.stride + @as(usize, x) * 4;
    const length = @as(usize, height - 1) * source.stride + @as(usize, width) * 4;
    return sc.png.encode(allocator, .{
        .pixels = @alignCast(source.pixels[offset..][0..length]),
        .width = width,
        .height = height,
        .stride = source.stride,
        .format = .xrgb,
    });
}

pub const Picked = struct { name: []const u8, width: i32, height: i32 };
pub const Picker = struct {
    allocator: std.mem.Allocator,
    ui: *form.Form,
    app_label: usize,
    output: usize,
    area: ?usize = null,
    cancel: usize,
    share: usize,
    responded: bool = false,
    callback: *const fn (?*anyopaque, ?Picked, bool) void,
    data: ?*anyopaque,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, app: []const u8, _: []const u8, title: []const u8, interactive: bool, callback: *const fn (?*anyopaque, ?Picked, bool) void, data: ?*anyopaque) !*Picker {
        const self = try allocator.create(Picker);
        errdefer allocator.destroy(self);
        const ui = try form.Form.create(allocator, io, environ, loop, resources, title, self, mainloop.erase(action), &changed);
        errdefer ui.deinit();
        const app_label = try ui.add(.label, app, false);
        const output = try ui.add(.choice, "Screen", false);
        var choices: std.ArrayList(form.Option) = .empty;
        defer choices.deinit(allocator);
        const surface = ui.window.surface orelse return error.DisplayUnavailable;
        if (!surface.client.hasCapture()) return error.CaptureUnavailable;
        for (surface.client.outputs.items) |item| {
            if (item.width() <= 0 or item.height() <= 0) continue;
            const name = std.mem.sliceTo(&item.label, 0);
            if (name.len != 0) try choices.append(allocator, .{ .id = name, .label = name });
        }
        if (choices.items.len == 0) return error.CaptureUnavailable;
        try ui.setOptions(output, choices.items);
        const area = if (interactive) try ui.add(.toggle, "Select an area", false) else null;
        const cancel = try ui.add(.button, "Cancel", false);
        const share = try ui.add(.button, "Share", false);
        self.* = .{ .allocator = allocator, .ui = ui, .app_label = app_label, .output = output, .area = area, .cancel = cancel, .share = share, .callback = callback, .data = data };
        ui.layout = &layout;
        ui.painter = &paint;
        ui.close_callback = mainloop.erase(closed);
        ui.shortcut = mainloop.erase(shortcut);
        ui.focus = cancel;
        ui.window.setSize(520, if (area != null) 280 else 225);
        ui.show();
        return self;
    }
    fn layout(ui: *form.Form) void {
        const self: *Picker = @ptrCast(@alignCast(ui.context));
        const w: f64 = @floatFromInt(ui.width);
        const inner = w - 48;
        prefs.reset(ui);
        prefs.place(ui, self.output, .{ .x = 24, .y = 92, .width = inner, .height = 55 });
        var y: f64 = 147;
        if (self.area) |id| {
            prefs.place(ui, id, .{ .x = 24, .y = y, .width = inner, .height = 55 });
            y += 55;
        }
        const half = (inner - 12) / 2;
        prefs.place(ui, self.cancel, .{ .x = 24, .y = y + 18, .width = half, .height = 38 });
        prefs.place(ui, self.share, .{ .x = 24 + half + 12, .y = y + 18, .width = half, .height = 38 });
    }
    fn paint(ui: *form.Form, target: raster.Buffer, scale: u32) !void {
        const self: *Picker = @ptrCast(@alignCast(ui.context));
        const w: f64 = @floatFromInt(ui.width);
        const inner = w - 48;
        const canvas: prefs.Canvas = .{ .target = target, .scale = @floatFromInt(scale) };
        @memset(target.pixels, 0xff222226);
        try prefs.text(ui, canvas, ui.title, .{ .x = 24, .y = 20, .width = inner, .height = 32 }, 20, true, false, 0xffffff);
        try prefs.text(ui, canvas, ui.get(self.app_label).title, .{ .x = 24, .y = 54, .width = inner, .height = 24 }, 14, false, false, prefs.secondary);
        raster.rounded(canvas, .{ .x = 24, .y = 92, .width = inner, .height = if (self.area != null) @as(f64, 110) else 55 }, 12, prefs.card);
        try prefs.field(ui, canvas, self.output);
        if (self.area) |id| {
            prefs.line(canvas, 24, 147, inner);
            try prefs.toggle(ui, canvas, id);
        }
        try prefs.button(ui, canvas, self.cancel, false);
        try prefs.button(ui, canvas, self.share, true);
        try prefs.expanded(ui, canvas);
    }
    pub fn destroy(self: *Picker) void {
        self.ui.close_callback = null;
        self.ui.deinit();
        self.allocator.destroy(self);
    }
    fn changed(_: ?*anyopaque, _: usize) void {}
    fn closed(self: *Picker) void {
        self.respond(false);
    }
    fn action(self: *Picker, id: usize) void {
        self.respond(id == self.share);
    }
    fn shortcut(self: *Picker, symbol: u32, modifiers: u32) bool {
        if (modifiers & keyboard.alt == 0) return false;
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
                return;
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
    name: ?[]u8 = null,
    point: bool,
    region: ?sc.Rect = null,
    width: i32 = 0,
    height: i32 = 0,
    request: *Request,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, app: []const u8, parent: []const u8, method: []const u8, options: portal_options.Dict, request: *Request) !*Operation {
        const interactive = try Options.boolean(options, "interactive", false);
        _ = try Options.boolean(options, "modal", true);
        const self = try allocator.create(Operation);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = resources, .point = std.mem.eql(u8, method, "PickColor"), .request = request };
        self.picker = try Picker.create(allocator, io, environ, loop, resources, app, parent, if (self.point) "Pick a color" else "Share a screenshot", interactive and !self.point, mainloop.erase(picked), self);
        return self;
    }
    pub fn destroy(self: *Operation) void {
        self.loop.cancel(&self.timer);
        if (self.capture) |capture| capture.destroy();
        if (self.picker) |picker| picker.destroy();
        if (self.selection) |selection| selection.destroy();
        if (self.name) |name| self.allocator.free(name);
        self.allocator.destroy(self);
    }
    fn picked(self: *Operation, output: ?Picked, area: bool) void {
        const chosen = output orelse return self.finish(1, null);
        self.name = self.allocator.dupe(u8, chosen.name) catch return self.finish(2, null);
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
                .done = mainloop.erase(selectionFinished),
                .done_data = self,
            }) catch return self.finish(2, null);
        } else self.loop.after(&self.timer, 150, self, startCapture);
    }
    fn selectionFinished(self: *Operation) void {
        const selection = self.selection orelse return;
        selection.hide();
        if (selection.selected) |result| {
            self.width = result.width;
            self.height = result.height;
            self.region = result.rect;
            self.loop.after(&self.timer, 150, self, startCapture);
        } else self.finish(1, null);
    }
    fn startCapture(self: *Operation) void {
        self.capture = Capture.create(self.allocator, self.io, self.environ, self.loop, self.name.?, false, mainloop.erase(captured), self) catch return self.finish(2, null);
    }
    fn captured(self: *Operation, source: ?Image) void {
        const surface = source orelse return self.finish(2, null);
        const allocator = self.allocator;
        defer allocator.free(surface.pixels);
        const width: i32 = @intCast(surface.width);
        const height: i32 = @intCast(surface.height);
        var x: i32 = 0;
        var y: i32 = 0;
        var w = width;
        var h = height;
        if (self.region) |region| {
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
            const encoded = encodeCropPng(allocator, surface, @intCast(x), @intCast(y), @intCast(w), @intCast(h)) catch return self.finish(2, null);
            defer allocator.free(encoded);
            const files = @import("desktop-paths.zig");
            const filename = std.fmt.allocPrint(allocator, "{s}/desktop-screenshot-XXXXXX", .{self.resources.dirs().runtime}) catch return self.finish(2, null);
            defer allocator.free(filename);
            const io = self.io;
            const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
            const handle = for (0..100) |_| {
                var random: [6]u8 = undefined;
                io.random(&random);
                for (random, filename[filename.len - random.len ..]) |byte, *slot| slot.* = alphabet[byte % alphabet.len];
                const created = std.Io.Dir.cwd().createFile(io, filename, .{
                    .read = true,
                    .exclusive = true,
                    .permissions = .fromMode(0o600),
                }) catch |err| switch (err) {
                    error.PathAlreadyExists => continue,
                    else => return self.finish(2, null),
                };
                break created.handle;
            } else return self.finish(2, null);
            const file = std.Io.File{ .handle = handle, .flags = .{ .nonblocking = false } };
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
        self.request.dialogFinished(code, results orelse portal_options.empty);
    }
};

test "capture images preserve padding and RGB channels" {
    var pixels = [_]u32{ 0x00ff0000, 0x0000ff00, 0xdeadbeef, 0x000000ff, 0x00ffffff, 0xdeadbeef };
    const frame = sc.FrameCapture{
        .io = std.testing.io,
        .shm = undefined,
        .frame = undefined,
        .format = sc.wl.wl_shm.Format.xrgb8888,
        .width = 2,
        .height = 2,
        .stride = 12,
        .mapped = .{ .buffer = undefined, .memory = @ptrCast(&pixels), .size = @sizeOf(@TypeOf(pixels)) },
    };
    const surface = try image(std.testing.allocator, &frame);
    defer std.testing.allocator.free(surface.pixels);
    @memset(&pixels, 0);
    try std.testing.expectEqualSlices(u32, &.{ 0xffff0000, 0xff00ff00, 0xff0000ff, 0xffffffff }, std.mem.bytesAsSlice(u32, surface.pixels));
    var invalid = frame;
    invalid.mapped.?.size -= 1;
    try std.testing.expectError(error.InvalidFrame, image(std.testing.allocator, &invalid));
    invalid = frame;
    invalid.stride = 4;
    try std.testing.expectError(error.InvalidFrame, image(std.testing.allocator, &invalid));
    invalid = frame;
    invalid.width = 0;
    try std.testing.expectError(error.InvalidFrame, image(std.testing.allocator, &invalid));
    invalid = frame;
    invalid.width = 16385;
    try std.testing.expectError(error.InvalidFrame, image(std.testing.allocator, &invalid));
    invalid = frame;
    invalid.format = 0xdeadbeef;
    try std.testing.expectError(error.UnsupportedFormat, image(std.testing.allocator, &invalid));
}
