//! Media-key controller and passive Wayland overlays. Device calls are serialized
//! asynchronously; repeated steps coalesce while a backend is busy.
const native = @import("desktop-surface.zig");
const raster = @import("desktop-raster.zig");
const std = @import("std");
const mainloop = @import("desktop-loop");
const audio = @import("desktop-audio.zig");
const backlight = @import("desktop-backlight.zig");

pub const Kind = enum { volume, microphone, brightness };
pub const Work = struct { kind: Kind, delta: i16 = 0 };
pub const State = audio.State;

const osd_width = 240;
const osd_height = 50;

pub fn parseCommand(args: []const []const u8) ?Work {
    if (args.len != 2) return null;
    const k: Kind = if (std.mem.eql(u8, args[0], "volume"))
        .volume
    else if (std.mem.eql(u8, args[0], "microphone"))
        .microphone
    else if (std.mem.eql(u8, args[0], "brightness"))
        .brightness
    else
        return null;
    if (std.mem.eql(u8, args[1], "mute") and k != .brightness) return .{ .kind = k };
    if (k == .microphone) return null;
    const delta: i16 = if (std.mem.eql(u8, args[1], "up")) 5 else if (std.mem.eql(u8, args[1], "down")) -5 else return null;
    return .{ .kind = k, .delta = delta };
}

pub fn target(state: State, work: Work) f64 {
    const minimum: f64 = if (work.kind == .brightness) 5 else 0;
    return std.math.clamp(state.percent + @as(f64, @floatFromInt(work.delta)), minimum, 100);
}

const Overlay = struct {
    surface: *native.Surface,
    kind: Kind = .volume,
    state: State = .{ .percent = 0 },

    fn create(output: *native.Output) !*Overlay {
        const allocator = output.client.allocator;
        const self = try allocator.create(Overlay);
        errdefer allocator.destroy(self);
        self.* = .{ .surface = try native.Surface.createPixels(output, .{
            .namespace = "desktop-osd",
            .layer = 3,
            .anchors = native.bottom,
            .width = osd_width,
            .height = osd_height,
            .bottom_margin = @divTrunc(output.height() * 6, 100),
        }, &draw, self) };
        return self;
    }
    fn draw(data: ?*anyopaque, buffer: native.Pixels) void {
        const self: *Overlay = @ptrCast(@alignCast(data));
        paint(buffer, self.surface.output.scale, self.kind, self.state.percent, self.state.muted);
    }
    fn show(self: *Overlay, kind: Kind, state: State) void {
        self.kind = kind;
        self.state = state;
        self.surface.setBottomMargin(@divTrunc(self.surface.output.height() * 6, 100));
        self.surface.show() catch |err| std.log.err("desktop-osd: {s}", .{@errorName(err)});
    }
    fn destroy(self: *Overlay) void {
        const allocator = self.surface.client.allocator;
        self.surface.destroy();
        allocator.destroy(self);
    }
};

pub const Server = struct {
    allocator: std.mem.Allocator,
    backlight_backend: backlight.Backend = .{},
    ready: bool = false,
    dead: bool = false,
    overlays: std.ArrayList(*Overlay) = .empty,
    client: ?*native.Client = null,
    listener: native.Listener = undefined,
    queue: std.ArrayList(Work) = .empty,
    active: ?Work = null,
    state: State = .{ .percent = 0 },
    last_kind: Kind = .volume,
    last_state: State = .{ .percent = 0 },
    audio_service: ?*audio.Service = null,
    /// False when the session lends its device service's connection.
    owns_audio: bool = false,
    audio_busy: bool = false,
    hide_timer: u32 = 0,
    feedback_player: audio.Feedback,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop) Server {
        return .{ .allocator = allocator, .feedback_player = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop } };
    }

    /// Uses `shared` for volume keys when the session has one; otherwise opens its own.
    pub fn start(self: *Server, shared: ?*audio.Service) !void {
        const client = try native.Client.acquire(self.allocator, self.feedback_player.io, self.feedback_player.environ, self.feedback_player.loop);
        self.client = client;
        self.listener = .{ .callbacks = .{ .added = &added, .removed = &removed, .changed = &changed }, .data = self };
        errdefer {
            client.unsubscribe(&self.listener);
            for (self.overlays.items) |overlay| overlay.destroy();
            self.overlays.clearRetainingCapacity();
            client.release();
            self.client = null;
        }
        try client.subscribe(&self.listener);
        self.audio_service = shared orelse try audio.Service.create(self.allocator, self.feedback_player.io, self.feedback_player.environ, self.feedback_player.loop, &audioChanged, self);
        self.owns_audio = shared == null;
        self.ready = true;
    }

    fn added(data: ?*anyopaque, output: *native.Output) void {
        const self: *Server = @ptrCast(@alignCast(data));
        if (self.dead) return;
        const overlay = Overlay.create(output) catch |err| {
            std.log.err("desktop-osd: {s}", .{@errorName(err)});
            return;
        };
        self.overlays.append(self.allocator, overlay) catch @panic("out of memory");
        if (self.hide_timer != 0) overlay.show(self.last_kind, self.last_state);
    }
    fn changed(data: ?*anyopaque, output: *native.Output) void {
        const self: *Server = @ptrCast(@alignCast(data));
        for (self.overlays.items) |overlay| if (overlay.surface.output == output) {
            overlay.surface.setBottomMargin(@divTrunc(output.height() * 6, 100));
        };
    }
    fn removed(data: ?*anyopaque, output: *native.Output) void {
        const self: *Server = @ptrCast(@alignCast(data));
        for (self.overlays.items, 0..) |overlay, i| if (overlay.surface.output == output) {
            _ = self.overlays.orderedRemove(i);
            overlay.destroy();
            return;
        };
    }

    pub fn enqueue(self: *Server, work: Work) bool {
        if (self.queue.items.len > 0 and work.delta != 0) {
            const last = &self.queue.items[self.queue.items.len - 1];
            if (last.kind == work.kind and (last.delta > 0 and work.delta > 0 or last.delta < 0 and work.delta < 0)) {
                last.delta = std.math.clamp(last.delta + work.delta, -100, 100);
                return true;
            }
        }
        if (self.queue.items.len == 64) return false;
        self.queue.append(self.allocator, work) catch @panic("out of memory");
        self.next();
        return true;
    }

    fn next(self: *Server) void {
        if (self.dead or self.active != null or self.queue.items.len == 0) return;
        self.active = self.queue.orderedRemove(0);
        if (self.active.?.kind == .brightness) {
            if (self.backlight_backend.step(self.feedback_player.io, self.active.?.delta)) |device| {
                self.present(.brightness, .{ .percent = device.percent() });
            } else |err| {
                std.log.warn("desktop-osd: brightness: {s}", .{@errorName(err)});
            }
            self.finish();
            return;
        }
        const service = self.audio_service orelse {
            self.finish();
            return;
        };
        self.audio_busy = true;
        const work = self.active.?;
        service.apply(if (work.kind == .microphone) .input else .output, if (work.delta == 0) .toggle else .{ .step = work.delta }, &audioDone, self);
    }
    fn audioChanged(_: ?*anyopaque, _: *audio.Service) void {}
    fn audioDone(ptr: ?*anyopaque, result: audio.Result) void {
        const self: *Server = @ptrCast(@alignCast(ptr));
        self.audio_busy = false;
        if (self.dead) return;
        switch (result) {
            .value => |value| self.present(self.active.?.kind, value),
            .failure => |err| std.log.warn("desktop-osd: audio: {s}", .{@errorName(err)}),
        }
        self.finish();
    }

    fn present(self: *Server, kind: Kind, state: State) void {
        self.last_kind = kind;
        self.last_state = state;
        for (self.overlays.items) |overlay| overlay.show(kind, state);
        if (self.hide_timer != 0) _ = self.feedback_player.loop.remove(self.hide_timer);
        self.hide_timer = self.feedback_player.loop.timeout(1500, self, hide);
        if (kind == .volume and self.active.?.delta != 0 and !state.muted and state.percent > 0) self.feedback();
    }

    fn finish(self: *Server) void {
        self.active = null;
        self.next();
    }

    fn hide(self: *Server) bool {
        self.hide_timer = 0;
        for (self.overlays.items) |overlay| overlay.surface.hide();
        return false;
    }

    fn feedback(self: *Server) void {
        self.feedback_player.play(@import("options").SOUND_FILE);
    }

    pub fn deinit(self: *Server) void {
        self.dead = true;
        if (self.hide_timer != 0) _ = self.feedback_player.loop.remove(self.hide_timer);
        if (self.audio_service) |service| service.cancel(self);
        if (self.owns_audio) if (self.audio_service) |service| service.destroy();
        self.feedback_player.deinit();
        while (self.audio_busy) _ = self.feedback_player.loop.iteration(true);
        self.audio_service = null;
        if (self.client) |client| client.unsubscribe(&self.listener);
        for (self.overlays.items) |overlay| overlay.destroy();
        self.overlays.deinit(self.allocator);
        if (self.client) |client| client.release();
        self.client = null;
        self.queue.deinit(self.allocator);
    }
};

fn rgba(value: raster.Color, opacity: f64) raster.Color {
    return .{ .red = value.red, .green = value.green, .blue = value.blue, .alpha = value.alpha * opacity };
}
fn capsule(canvas: raster.Canvas, value: raster.Color, opacity: f64, x: f64, y: f64, width: f64, height: f64) void {
    if (width <= 0 or height <= 0) return;
    canvas.draw(&.{.{ .rounded = .{ .x = x, .y = y, .width = width, .height = height } }}, rgba(value, opacity));
}
fn paint(target_buffer: raster.Buffer, scale: u32, kind: Kind, percent: f64, muted: bool) void {
    const width = @as(f64, @floatFromInt(target_buffer.width)) / @as(f64, @floatFromInt(scale));
    const height = @as(f64, @floatFromInt(target_buffer.height)) / @as(f64, @floatFromInt(scale));
    const canvas: raster.Canvas = .{ .target = target_buffer, .scale = @floatFromInt(scale) };
    const level = if (std.math.isFinite(percent)) std.math.clamp(percent, 0, 100) else 0;
    const white: raster.Color = .{ .red = 1, .green = 1, .blue = 1, .alpha = 1 };
    capsule(canvas, .{ .red = 1, .green = 1, .blue = 1, .alpha = 0.02 }, 1, 0, 0, width, height);
    capsule(canvas, .{ .red = 46.0 / 255.0, .green = 46.0 / 255.0, .blue = 51.0 / 255.0, .alpha = 1 }, 1, 1, 1, width - 2, height - 2);
    const opacity: f64 = if (muted) 0.5 else 1;
    capsule(canvas, .{ .red = 1, .green = 1, .blue = 1, .alpha = 0.1 }, opacity, 55, (height - 6) / 2, 160, 6);
    capsule(canvas, white, opacity, 55, (height - 6) / 2, 160 * level / 100, 6);
    icon(.{ .target = target_buffer, .scale = canvas.scale, .origin = .{ .x = 19, .y = (height - 24) / 2 } }, rgba(white, opacity), kind, level, muted);
}
fn line(x0: f64, y0: f64, x1: f64, y1: f64) raster.Shape {
    return .{ .line = .{ .start = .{ .x = x0, .y = y0 }, .end = .{ .x = x1, .y = y1 } } };
}
fn icon(canvas: raster.Canvas, foreground: raster.Color, kind: Kind, percent: f64, muted: bool) void {
    switch (kind) {
        .brightness => {
            canvas.draw(&.{.{ .circle = .{ .center = .{ .x = 12, .y = 12 }, .radius = 4 } }}, foreground);
            var rays: [8]raster.Shape = undefined;
            for (&rays, 0..) |*ray, i| {
                const angle = @as(f64, @floatFromInt(i)) * std.math.pi / 4;
                ray.* = line(12 + @cos(angle) * 7, 12 + @sin(angle) * 7, 12 + @cos(angle) * 10, 12 + @sin(angle) * 10);
            }
            canvas.draw(&rays, foreground);
        },
        .microphone => {
            canvas.draw(&.{.{ .rounded = .{ .x = 8, .y = 2, .width = 8, .height = 12 } }}, foreground);
            canvas.draw(&.{ .{ .arc = .{ .center = .{ .x = 12, .y = 10 }, .radius = 7, .start = 0, .end = std.math.pi } }, line(12, 17, 12, 22), line(8, 22, 16, 22) }, foreground);
        },
        .volume => {
            canvas.draw(&.{.{ .polygon = &.{ .{ .x = 3, .y = 9 }, .{ .x = 7, .y = 9 }, .{ .x = 12, .y = 4 }, .{ .x = 12, .y = 20 }, .{ .x = 7, .y = 15 }, .{ .x = 3, .y = 15 } } }}, foreground);
            if (!muted and percent > 0) for ([_]f64{ 5, 8, 11 }, 0..) |radius, i| {
                if (i > 0 and percent < @as(f64, @floatFromInt(i)) * 33) break;
                canvas.draw(&.{.{ .arc = .{ .center = .{ .x = 11, .y = 12 }, .radius = radius, .start = -std.math.pi / 3.0, .end = std.math.pi / 3.0 } }}, foreground);
            };
        },
    }
    if (muted) canvas.draw(&.{line(3, 3, 21, 21)}, foreground);
}

test "Zig OSD has transparent corners, distinct progress, and muted feedback at both scales" {
    for ([_]u32{ 1, 2 }) |scale| {
        const width = osd_width * scale;
        const height = osd_height * scale;
        const pixels = try std.testing.allocator.alloc(u32, width * height);
        defer std.testing.allocator.free(pixels);
        for ([_]bool{ false, true }) |muted| {
            @memset(pixels, 0);
            paint(.{ .pixels = pixels, .width = width, .height = height }, scale, .volume, 50, muted);
            const row: usize = 25 * scale;
            try std.testing.expectEqual(@as(u32, 0), pixels[0]);
            const filled = pixels[row * width + 65 * scale];
            const empty = pixels[row * width + 195 * scale];
            try std.testing.expect((filled & 255) > (empty & 255));
            if (!muted) try std.testing.expectEqual(@as(u32, 0xffffffff), filled) else try std.testing.expect((filled & 255) < 255);
        }
    }
}

test "integration: native OSD paints on the output, coalesces buffers, and restores the desktop when hidden" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const capture = @import("tests/desktop-surface-capture.zig");
    const client = try native.Client.create(std.testing.allocator, std.testing.io, environ, loop, .{}, null);
    defer client.destroy();
    try client.start();
    const overlay = try Overlay.create(client.outputs.items[0]);
    defer overlay.destroy();
    const before = try capture.capture(environ, loop);
    defer before.deinit();
    for (0..30) |_| overlay.show(.volume, .{ .percent = 75 });
    capture.pump(loop);
    try std.testing.expect(overlay.surface.configured);
    try std.testing.expect(overlay.surface.buffers[0] != null);
    const shown = try capture.capture(environ, loop);
    defer shown.deinit();
    const x = shown.width / 2;
    const y = shown.height - @as(u32, @intCast(overlay.surface.options.bottom_margin)) - osd_height / 2;
    try std.testing.expectEqual(@as(u32, 0xffffff), shown.pixel(x, y));
    try std.testing.expect(client.buffers.items.len <= 2);
    overlay.surface.hide();
    capture.pump(loop);
    const hidden = try capture.capture(environ, loop);
    defer hidden.deinit();
    try std.testing.expectEqual(before.pixel(x, y), hidden.pixel(x, y));
    try std.testing.expectEqual(@as(usize, 0), client.buffers.items.len);
}
