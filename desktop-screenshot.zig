//! Wayland screenshot selection, capture, and in-process shell service.
const native = @import("desktop-surface.zig");
const std = @import("std");
const linux = std.os.linux;
pub const wl = @import("wayland-client");
const mainloop = @import("desktop-loop");
pub const png = @import("desktop-png.zig");
const raster = @import("desktop-raster.zig");
const fonts = @import("desktop-text.zig");
const Resources = @import("desktop-resources.zig").Resources;

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn between(start_x: f64, start_y: f64, current_x: f64, current_y: f64, width: u32, height: u32) Rect {
        const max_x: f64 = @floatFromInt(@min(width, 16384));
        const max_y: f64 = @floatFromInt(@min(height, 16384));
        const x1 = std.math.clamp(start_x, 0, max_x);
        const x2 = std.math.clamp(current_x, 0, max_x);
        const y1 = std.math.clamp(start_y, 0, max_y);
        const y2 = std.math.clamp(current_y, 0, max_y);
        return .{ .x = @intFromFloat(@min(x1, x2)), .y = @intFromFloat(@min(y1, y2)), .w = @intFromFloat(@abs(x2 - x1)), .h = @intFromFloat(@abs(y2 - y1)) };
    }
};

fn writeFile(io: std.Io, path: []const u8, bytes: []const u8) !void {
    var file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true }) catch return error.WriteFailed;
    defer file.close(io);
    file.writeStreamingAll(io, bytes) catch return error.WriteFailed;
}

pub const FrameCapture = struct {
    shm: wl.wl_shm,
    source: ?wl.ext_image_capture_source_v1 = null,
    session: ?wl.ext_image_copy_capture_session_v1 = null,
    frame: ?wl.ext_image_copy_capture_frame_v1 = null,
    format: u32 = 0,
    has_format: bool = false,
    width: u32 = 0,
    height: u32 = 0,
    stride: u32 = 0,
    buffer: ?wl.wl_buffer = null,
    memory: ?[*]u8 = null,
    length: usize = 0,
    done: bool = false,
    failed: bool = false,
    y_invert: bool = false,
    /// Called once, during Wayland dispatch, when the frame is done or has failed.
    finished: ?*const fn (?*anyopaque) void = null,
    finished_context: ?*anyopaque = null,
    reported: bool = false,

    /// Starts capturing `output`; `self` must stay at this address.
    pub fn start(self: *FrameCapture, client: *const native.Client, output: wl.wl_output, paint_cursors: bool) !void {
        const source_mgr = client.output_capture orelse return error.NoScreencopy;
        const copy_mgr = client.copy_capture orelse return error.NoScreencopy;
        const source = source_mgr.create_source(output);
        const options: u32 = if (paint_cursors) wl.ext_image_copy_capture_manager_v1.Options.paint_cursors else 0;
        const session = copy_mgr.create_session(source, options);
        self.source = source;
        self.session = session;
        session.listen(FrameCapture, self, sessionEvent);
    }

    /// Destroys the frame, session, source and releases any buffer it was copied into.
    pub fn deinit(self: *FrameCapture) void {
        if (self.frame) |frame| frame.destroy();
        if (self.session) |session| session.destroy();
        if (self.source) |source| source.destroy();
        if (self.buffer) |buffer| buffer.destroy();
        if (self.memory) |memory| _ = linux.munmap(@ptrCast(memory), self.length);
        self.frame = null;
        self.session = null;
        self.source = null;
        self.buffer = null;
        self.memory = null;
    }

    fn formatRank(format: u32) u8 {
        const formats = wl.wl_shm.Format;
        return switch (format) {
            formats.xrgb8888 => 5,
            formats.argb8888 => 4,
            formats.xbgr8888 => 3,
            formats.abgr8888 => 2,
            formats.bgr888 => 1,
            else => 0,
        };
    }

    fn report(self: *FrameCapture) void {
        if (self.reported or !(self.done or self.failed)) return;
        self.reported = true;
        if (self.finished) |callback| callback(self.finished_context);
    }

    fn sessionEvent(self: *FrameCapture, session: wl.ext_image_copy_capture_session_v1, event: wl.ext_image_copy_capture_session_v1.Event) void {
        defer self.report();
        switch (event) {
            .buffer_size => |value| {
                self.width = value.width;
                self.height = value.height;
            },
            .shm_format => |value| {
                const rank = formatRank(value.format);
                if (rank > 0 and (!self.has_format or rank > formatRank(self.format))) {
                    self.format = value.format;
                    self.has_format = true;
                }
            },
            .done => {
                if (self.frame != null or self.failed) return;
                if (!self.has_format or self.width == 0 or self.height == 0 or self.width > 16384 or self.height > 16384) {
                    self.failed = true;
                    return;
                }
                const packed_bgr = self.format == wl.wl_shm.Format.bgr888;
                const stride = self.width * @as(u32, if (packed_bgr) 3 else 4);
                if (@as(u64, @max(stride, self.width * 4)) * self.height > 256 * 1024 * 1024) {
                    self.failed = true;
                    return;
                }
                self.stride = stride;
                self.length = @as(usize, @max(stride, self.width * 4)) * self.height;
                const shm = native.shmBufferLayout(self.shm, "desktop-screenshot", self.length, self.width, self.height, stride, self.format) catch {
                    self.failed = true;
                    return;
                };
                self.memory = shm.memory;
                self.buffer = shm.buffer;
                const frame = session.create_frame();
                self.frame = frame;
                frame.listen(FrameCapture, self, frameEvent);
                frame.attach_buffer(shm.buffer);
                frame.damage_buffer(0, 0, @intCast(self.width), @intCast(self.height));
                frame.capture();
            },
            .stopped => if (!self.done) {
                self.failed = true;
            },
            else => {},
        }
    }

    fn frameEvent(self: *FrameCapture, _: wl.ext_image_copy_capture_frame_v1, event: wl.ext_image_copy_capture_frame_v1.Event) void {
        defer self.report();
        switch (event) {
            .ready => self.onReady(),
            .failed => self.failed = true,
            else => {},
        }
    }

    /// Normalizes received pixels to XRGB/ARGB; runs on the ready event.
    pub fn onReady(self: *FrameCapture) void {
        const formats = wl.wl_shm.Format;
        // GPU renderers can offer XBGR/ABGR instead of XRGB/ARGB. Normalize
        // once here so PNG, clipboard, portal images and color picking agree.
        if (self.memory) |memory| {
            if (self.format == formats.bgr888) {
                const stride = @max(self.stride, self.width * 4);
                // Expand backwards so neither later rows nor unread pixels
                // are overwritten, including when source rows have padding.
                var y: usize = self.height;
                while (y > 0) {
                    y -= 1;
                    var x: usize = self.width;
                    while (x > 0) {
                        x -= 1;
                        const source = memory[y * self.stride + x * 3 ..][0..3];
                        // BGR888 stores R, G, B bytes in increasing addresses.
                        const value = @as(u32, source[0]) << 16 | @as(u32, source[1]) << 8 | source[2] | 0xff000000;
                        std.mem.writeInt(u32, memory[y * stride + x * 4 ..][0..4], value, @import("builtin").cpu.arch.endian());
                    }
                }
                self.stride = stride;
                self.format = formats.xrgb8888;
            } else if (self.format == formats.xbgr8888 or self.format == formats.abgr8888) {
                for (0..self.height) |y| for (0..self.width) |x| {
                    const pixel = memory[y * self.stride + x * 4 ..][0..4];
                    const value = std.mem.readInt(u32, pixel, @import("builtin").cpu.arch.endian());
                    const swapped = (value & 0xff00ff00) | ((value & 0xff) << 16) | ((value >> 16) & 0xff);
                    std.mem.writeInt(u32, pixel, swapped, @import("builtin").cpu.arch.endian());
                };
                self.format = if (self.format == formats.xbgr8888) formats.xrgb8888 else formats.argb8888;
            }
        }
        self.done = true;
    }
};

pub const SelectionOverlay = struct {
    pub const Config = struct {
        requested: ?[]const u8 = null,
        namespace: []const u8 = "desktop-selection",
        point: bool = false,
        hint: ?[]const u8 = null,
        min_size: i32 = 4,
        cancel_on_other_button: bool = false,
    };
    pub const Result = struct {
        rect: Rect,
        output_name: [64:0]u8,
        width: i32 = 0,
        height: i32 = 0,
    };
    const Layer = struct {
        owner: *SelectionOverlay,
        surface: *native.Surface,
        renderer: fonts.Renderer,
        label: ?fonts.Mask = null,
        label_size: [2]i32 = .{ 0, 0 },
        label_scale: u32 = 0,
        hint: ?fonts.Mask = null,
        hint_scale: u32 = 0,
        fn create(owner: *SelectionOverlay, output: *native.Output) !*Layer {
            const allocator = owner.allocator;
            const self = try allocator.create(Layer);
            errdefer allocator.destroy(self);
            self.* = .{ .owner = owner, .renderer = .{ .resources = owner.resources }, .surface = try native.Surface.createPixels(output, .{
                .namespace = owner.options.namespace,
                .layer = 3,
                .anchors = native.top | native.bottom | native.left | native.right,
                .interactive = true,
                .keyboard = .exclusive,
            }, &paint, self) };
            errdefer self.surface.destroy();
            self.surface.input = .{ .motion = &motion, .button = &button, .key = &key };
            self.surface.close = &closed;
            try self.surface.show();
            return self;
        }
        fn destroy(self: *Layer) void {
            if (self.label) |label| label.deinit(self.owner.allocator);
            if (self.hint) |mask| mask.deinit(self.owner.allocator);
            self.renderer.deinit();
            self.surface.destroy();
            self.owner.allocator.destroy(self);
        }
        fn paint(data: ?*anyopaque, buffer: native.Pixels) void {
            const self: *Layer = @ptrCast(@alignCast(data));
            self.owner.draw(self, buffer);
        }
        fn closed(data: ?*anyopaque) void {
            const owner = @as(*Layer, @ptrCast(@alignCast(data))).owner;
            owner.cancel();
        }
        fn updateLabel(self: *Layer, rect: Rect) void {
            const scale = self.surface.output.scale;
            const size: [2]i32 = .{ rect.w, rect.h };
            if (std.mem.eql(i32, &self.label_size, &size) and self.label_scale == scale) return;
            var buffer: [64]u8 = undefined;
            const value = std.fmt.bufPrint(&buffer, "{d} × {d}", .{ rect.w, rect.h }) catch return;
            const next = self.renderer.render(self.owner.allocator, "Adwaita Sans Bold", 11 * scale, value) catch |err| {
                std.log.warn("selection label: {s}", .{@errorName(err)});
                return;
            };
            if (self.label) |old| old.deinit(self.owner.allocator);
            self.label = next;
            self.label_size = size;
            self.label_scale = scale;
        }
        fn motion(data: ?*anyopaque, _: *native.Surface, x: f64, y: f64) void {
            const self: *Layer = @ptrCast(@alignCast(data));
            if (self.owner.done or !self.owner.dragging or self.owner.active != self) return;
            self.owner.current_x = x;
            self.owner.current_y = y;
            self.surface.redraw();
        }
        fn button(data: ?*anyopaque, _: *native.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
            const self: *Layer = @ptrCast(@alignCast(data));
            const owner = self.owner;
            if (owner.done) return;
            if (code != 272) { // BTN_LEFT, independent of keyboard layout.
                if (pressed and owner.options.cancel_on_other_button) owner.cancel();
                return;
            }
            if (pressed) {
                if (owner.dragging) return;
                owner.active = self;
                owner.start_x = x;
                owner.start_y = y;
                owner.current_x = x;
                owner.current_y = y;
                owner.dragging = true;
                self.surface.redraw();
            } else if (owner.dragging and owner.active == self) {
                owner.current_x = x;
                owner.current_y = y;
                const rect = if (owner.options.point) Rect{
                    .x = @intFromFloat(std.math.clamp(x, 0, @as(f64, @floatFromInt(self.surface.width -| 1)))),
                    .y = @intFromFloat(std.math.clamp(y, 0, @as(f64, @floatFromInt(self.surface.height -| 1)))),
                    .w = 1,
                    .h = 1,
                } else owner.rectangle(self.surface.width, self.surface.height);
                const min_size = if (owner.options.point) 0 else owner.options.min_size;
                if (rect.w > min_size and rect.h > min_size) owner.selected = .{
                    .rect = rect,
                    .output_name = self.surface.output.label,
                    .width = @intCast(self.surface.width),
                    .height = @intCast(self.surface.height),
                };
                owner.dragging = false;
                owner.done = true;
            }
        }
        fn key(data: ?*anyopaque, _: *native.Surface, code: u32, pressed: bool) void {
            if (code != 1 or !pressed) return; // KEY_ESC.
            @as(*Layer, @ptrCast(@alignCast(data))).owner.cancel();
        }
    };
    allocator: std.mem.Allocator = undefined,
    /// Fonts for the size labels and optional prompt hint.
    resources: *Resources = undefined,
    client: ?*native.Client = null,
    layers: std.ArrayList(*Layer) = .empty,
    options: Config = .{},
    active: ?*Layer = null,
    start_x: f64 = 0,
    start_y: f64 = 0,
    current_x: f64 = 0,
    current_y: f64 = 0,
    dragging: bool = false,
    selected: ?Result = null,
    done: bool = false,

    pub fn start(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, options: Config) !*SelectionOverlay {
        const self = try allocator.create(SelectionOverlay);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .resources = resources, .options = options };
        const client = try native.Client.createInteractive(allocator, io, environ, loop, .{ .added = &added, .removed = &removed }, self);
        self.client = client;
        errdefer self.destroy();
        try client.start();
        if (!self.hasLayers()) return error.NoOutputs;
        return self;
    }
    pub fn hide(self: *SelectionOverlay) void {
        for (self.layers.items) |layer| layer.surface.hide();
    }
    pub fn destroy(self: *SelectionOverlay) void {
        const allocator = self.allocator;
        self.done = true;
        while (self.layers.pop()) |layer| layer.destroy();
        self.layers.deinit(allocator);
        self.layers = .empty;
        if (self.client) |client| {
            // Ensure overlays are gone before a new connection captures pixels.
            client.roundtrip();
            client.destroy();
        }
        allocator.destroy(self);
    }
    pub fn isActive(self: *SelectionOverlay) bool {
        const client = self.client orelse return false;
        if (client.failed or !client.hasInput() or !self.hasLayers()) {
            self.cancel();
            return false;
        }
        return !self.done;
    }
    fn cancel(self: *SelectionOverlay) void {
        if (self.done) return;
        self.dragging = false;
        self.selected = null;
        self.done = true;
    }
    fn hasLayers(self: *SelectionOverlay) bool {
        for (self.layers.items) |layer| if (layer.surface.role != null) return true;
        return false;
    }
    fn added(data: ?*anyopaque, output: *native.Output) void {
        const self: *SelectionOverlay = @ptrCast(@alignCast(data));
        if (self.done) return;
        if (self.options.requested) |name| if (!std.mem.eql(u8, name, std.mem.sliceTo(&output.label, 0))) return;
        const layer = Layer.create(self, output) catch |err| {
            std.log.err("screenshot selection: {s}", .{@errorName(err)});
            self.done = true;
            return;
        };
        self.layers.append(self.allocator, layer) catch @panic("out of memory");
    }
    fn removed(data: ?*anyopaque, output: *native.Output) void {
        const self: *SelectionOverlay = @ptrCast(@alignCast(data));
        for (self.layers.items, 0..) |layer, i| if (layer.surface.output == output) {
            if (self.active == layer) {
                self.active = null;
                self.selected = null;
                self.done = true;
            }
            _ = self.layers.orderedRemove(i);
            layer.destroy();
            return;
        };
    }
    fn rectangle(self: *const SelectionOverlay, width: u32, height: u32) Rect {
        return Rect.between(self.start_x, self.start_y, self.current_x, self.current_y, width, height);
    }
    fn draw(self: *SelectionOverlay, layer: *Layer, buffer: native.Pixels) void {
        const selected = if (self.dragging and self.active == layer and !self.options.point) self.rectangle(layer.surface.width, layer.surface.height) else null;
        if (self.options.hint) |text| {
            const scale = layer.surface.buffer_scale;
            paintSelectionRegion(buffer, scale, selected);
            if (layer.hint == null or layer.hint_scale != scale) {
                const mask = layer.renderer.render(self.allocator, "Adwaita Sans Bold", 16 * scale, text) catch return;
                if (layer.hint) |old| old.deinit(self.allocator);
                layer.hint = mask;
                layer.hint_scale = scale;
            }
            layer.hint.?.paint(.{ .target = buffer, .scale = 1 }, @floatFromInt(32 * scale), @floatFromInt(40 * scale), raster.hex(0xffffff));
            return;
        }
        if (selected) |rect| if (rect.w > 1 and rect.h > 1) layer.updateLabel(rect);
        paintSelection(buffer, layer.surface.output.scale, selected, layer.label);
    }
};

pub fn paintSelectionRegion(buffer: raster.Buffer, scale: u32, selected: ?Rect) void {
    @memset(buffer.pixels, 0x59000000); // 35% black, including inactive outputs.
    const rect = selected orelse return;
    if (rect.w <= 1 or rect.h <= 1) return;
    const factor: i32 = @intCast(scale);
    const x = rect.x * factor;
    const y = rect.y * factor;
    const w: u32 = @intCast(rect.w * factor);
    const h: u32 = @intCast(rect.h * factor);
    raster.fill(buffer, .{ .x = x, .y = y, .width = w, .height = h }, 0, .source);
    const blue: u32 = 0xff3584e4;
    const horizontal = w + 2 * scale;
    raster.fill(buffer, .{ .x = x - factor, .y = y - factor, .width = horizontal, .height = 2 * scale }, blue, .source);
    raster.fill(buffer, .{ .x = x - factor, .y = y + @as(i32, @intCast(h)) - factor, .width = horizontal, .height = 2 * scale }, blue, .source);
    raster.fill(buffer, .{ .x = x - factor, .y = y + factor, .width = 2 * scale, .height = h - 2 * scale }, blue, .source);
    raster.fill(buffer, .{ .x = x + @as(i32, @intCast(w)) - factor, .y = y + factor, .width = 2 * scale, .height = h - 2 * scale }, blue, .source);
}

fn paintSelection(buffer: raster.Buffer, scale: u32, selected: ?Rect, label: ?fonts.Mask) void {
    paintSelectionRegion(buffer, scale, selected);
    const rect = selected orelse return;
    if (rect.w <= 1 or rect.h <= 1) return;
    const factor: i32 = @intCast(scale);
    const width: i32 = @intCast(buffer.width / scale);
    const height: i32 = @intCast(buffer.height / scale);
    const label_x = @max(0, @min(rect.x, width - 90)) * factor;
    const label_y = @max(0, @min(rect.y + rect.h + 6, height - 22)) * factor;
    raster.fill(buffer, .{ .x = label_x, .y = label_y, .width = 90 * scale, .height = 22 * scale }, 0xd9161616, .over);
    if (label) |value| raster.mask(buffer, .{ .x = label_x + 8 * factor + value.left, .y = label_y + 15 * factor + value.top, .width = value.width, .height = value.height }, value.pixels, .{ .red = 1, .green = 1, .blue = 1 });
}

/// Interactive screenshot service running on the shell's main loop:
/// drags a selection, captures the chosen output, saves to ~/Pictures/Screenshots,
/// and places the PNG on the clipboard.
pub const Service = struct {
    const Capture = @import("desktop-portal-capture.zig").Capture;
    const Image = @import("desktop-image.zig").Image;

    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    resources: *Resources,
    selection: ?*SelectionOverlay = null,
    capture: ?*Capture = null,
    selected: ?SelectionOverlay.Result = null,
    timer: u32 = 0,

    pub fn start(self: *Service) void {
        if (self.selection != null or self.capture != null) return;
        self.selection = SelectionOverlay.start(self.allocator, self.io, self.environ, self.loop, self.resources, .{}) catch |err| {
            std.log.err("screenshot selection: {s}", .{@errorName(err)});
            return;
        };
        self.timer = self.loop.timeout(16, self, pollSelection);
    }

    pub fn deinit(self: *Service) void {
        if (self.timer != 0) _ = self.loop.remove(self.timer);
        self.timer = 0;
        if (self.selection) |overlay| overlay.destroy();
        self.selection = null;
        if (self.capture) |cap| cap.destroy();
        self.capture = null;
        self.selected = null;
    }

    fn pollSelection(self: *Service) bool {
        const overlay = self.selection orelse {
            self.timer = 0;
            return false;
        };
        if (overlay.isActive()) return true;
        self.timer = 0;
        const result = overlay.selected;
        overlay.destroy();
        self.selection = null;
        const chosen = result orelse return false;
        self.selected = chosen;
        self.capture = Capture.create(self.allocator, self.io, self.environ, self.loop, std.mem.sliceTo(&chosen.output_name, 0), true, &captured, self) catch |err| {
            std.log.err("screenshot capture: {s}", .{@errorName(err)});
            self.selected = null;
            return false;
        };
        return false;
    }

    fn captured(data: ?*anyopaque, source: ?Image) void {
        const self: *Service = @ptrCast(@alignCast(data));
        if (self.capture) |cap| cap.destroy();
        self.capture = null;
        const chosen = self.selected orelse {
            if (source) |image| image.deinit(self.allocator);
            return;
        };
        self.selected = null;
        const image = source orelse {
            std.log.err("screenshot capture: failed", .{});
            return;
        };
        defer image.deinit(self.allocator);
        self.saveAndCopy(image, chosen) catch |err| std.log.err("screenshot: {s}", .{@errorName(err)});
    }

    fn saveAndCopy(self: *Service, image: Image, chosen: SelectionOverlay.Result) !void {
        const logical_w: f64 = @floatFromInt(@max(chosen.width, 1));
        const logical_h: f64 = @floatFromInt(@max(chosen.height, 1));
        const sx = @as(f64, @floatFromInt(image.width)) / logical_w;
        const sy = @as(f64, @floatFromInt(image.height)) / logical_h;
        const rx: i32 = @intFromFloat(@floor(@as(f64, @floatFromInt(chosen.rect.x)) * sx));
        const ry: i32 = @intFromFloat(@floor(@as(f64, @floatFromInt(chosen.rect.y)) * sy));
        const rw: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(chosen.rect.w)) * sx));
        const rh: i32 = @intFromFloat(@ceil(@as(f64, @floatFromInt(chosen.rect.h)) * sy));
        const x0: u32 = @intCast(std.math.clamp(rx, 0, @as(i32, @intCast(image.width))));
        const y0: u32 = @intCast(std.math.clamp(ry, 0, @as(i32, @intCast(image.height))));
        const x1: u32 = @intCast(std.math.clamp(rx +| rw, 0, @as(i32, @intCast(image.width))));
        const y1: u32 = @intCast(std.math.clamp(ry +| rh, 0, @as(i32, @intCast(image.height))));
        if (x1 <= x0 or y1 <= y0) return error.CaptureFailed;
        const offset = @as(usize, y0) * image.stride + @as(usize, x0) * 4;
        const encoded = try png.encode(self.allocator, .{
            .pixels = image.pixels[offset..],
            .width = x1 - x0,
            .height = y1 - y0,
            .stride = image.stride,
        });
        defer self.allocator.free(encoded);

        const files = @import("desktop-paths.zig");
        const dirs = self.resources.dirs();
        const directory = try std.fmt.allocPrint(self.allocator, "{s}/Pictures/Screenshots", .{std.mem.trimEnd(u8, dirs.home, "/")});
        defer self.allocator.free(directory);
        try files.makeDirectories(self.io, directory, 0o755);
        const now = try @import("desktop-datetime.zig").DateTime.now(self.io, self.resources.localZone());
        var stamp: [64]u8 = undefined;
        const timestamp = try now.format(&stamp, "%Y-%m-%d_%H-%M-%S_%f");
        const path = try std.fmt.allocPrint(self.allocator, "{s}/Screenshot_{s}.png", .{ directory, timestamp });
        defer self.allocator.free(path);
        try writeFile(self.io, path, encoded);
        const client = try native.Client.acquire(self.allocator, self.io, self.environ, self.loop);
        defer client.release();
        if (client.seats.items.len > 0) if (client.seats.items[0].clipboard) |device| {
            device.copyBytes(encoded, &.{ "image/png", "image/x-png" });
        };
    }
};

test "selection rectangles normalize reverse drags and clamp to one output" {
    var selection: SelectionOverlay = .{ .start_x = 400, .start_y = 270, .current_x = 100, .current_y = 90 };
    try std.testing.expectEqual(Rect{ .x = 100, .y = 90, .w = 300, .h = 180 }, selection.rectangle(1280, 720));
    selection.start_x = -30;
    selection.start_y = -50;
    selection.current_x = 2000;
    selection.current_y = 1000;
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .w = 1280, .h = 720 }, selection.rectangle(1280, 720));
}

test "Escape during a drag ignores queued pointer events" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var selection: SelectionOverlay = .{ .dragging = true };
    var surface: native.Surface = undefined;
    var resources: Resources = .init(std.testing.allocator, std.testing.io, environ);
    defer resources.deinit();
    var layer: SelectionOverlay.Layer = .{ .owner = &selection, .renderer = .{ .resources = &resources }, .surface = &surface };
    selection.active = &layer;
    SelectionOverlay.Layer.key(&layer, &surface, 1, true);
    SelectionOverlay.Layer.motion(&layer, &surface, 400, 270);
    SelectionOverlay.Layer.button(&layer, &surface, 272, false, 400, 270);
    try std.testing.expect(selection.done);
    try std.testing.expect(!selection.dragging);
    try std.testing.expect(selection.selected == null);
}

test "native selection composites a cached text mask at the requested baseline" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const allocator = std.testing.allocator;
    var resources: Resources = .init(std.testing.allocator, std.testing.io, environ);
    defer resources.deinit();
    var renderer: fonts.Renderer = .{ .resources = &resources };
    defer renderer.deinit();
    const label = try renderer.render(allocator, "Adwaita Sans Bold", 11, "70 × 40");
    defer label.deinit(allocator);
    var pixels: [140 * 100]u32 = undefined;
    const target: raster.Buffer = .{ .pixels = &pixels, .width = 140, .height = 100 };
    const rect: Rect = .{ .x = 10, .y = 15, .w = 70, .h = 40 };
    paintSelection(target, 1, rect, label);
    try std.testing.expectEqual(@as(u32, 0), pixels[30 * 140 + 30]);
    var ink: usize = 0;
    for (61..83) |y| for (10..100) |x| {
        if ((pixels[y * 140 + x] & 255) > 32) ink += 1;
    };
    try std.testing.expect(ink > 20);
}
