//! Live, per-window captures; no screenshots of the composed desktop.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const linux = std.os.linux;
const wl = @import("wayland-client");
const wire = @import("wayland-wire");
const helpers = @import("desktop-wayland-client.zig");
const decode = @import("desktop-decode.zig");
const icons = @import("desktop-icons.zig");
const mainloop = @import("desktop-loop.zig");
const Resources = @import("desktop-resources.zig").Resources;
pub const Image = @import("desktop-image.zig").Image;
const formats = wl.wl_shm.Format;
pub const Rect = struct { x: f64 = 0, y: f64 = 0, w: f64 = 1, h: f64 = 1 };
pub const Workspace = struct { name: [128:0]u8 = @splat(0) };

pub const Window = struct {
    client: *Client,
    handle: wl.ext_foreign_toplevel_handle_v1,
    id: [*c]u8 = null,
    title: [*c]u8 = null,
    app_id: [*c]u8 = null,
    workspace: u32 = 0,
    sticky: bool = false,
    stacking: usize = 0,
    geometry: Rect = .{},
    target: Rect = .{},
    icon: ?decode.Image = null,
    image: ?Image = null,
    thumbnail: ?*Thumbnail = null,
    source: ?wl.ext_image_capture_source_v1 = null,
    session: ?wl.ext_image_copy_capture_session_v1 = null,
    frame: ?wl.ext_image_copy_capture_frame_v1 = null,
    buffer: ?wl.wl_buffer = null,
    mapped: ?*anyopaque = null,
    length: usize = 0,
    buffer_width: u32 = 0,
    buffer_height: u32 = 0,
    buffer_format: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    format: u32 = formats.xrgb8888,
    supported: bool = false,
    constraints: bool = false,

    fn stop(self: *Window) void {
        if (self.thumbnail) |thumbnail| {
            // A worker may still be reading this completed capture. Detach its
            // owner and transfer the mapping so hide/close never unmaps it early.
            thumbnail.owner = null;
            thumbnail.owns_mapping = true;
            self.mapped = null;
            self.length = 0;
            self.thumbnail = null;
        }
        if (self.frame) |frame| frame.destroy();
        self.frame = null;
        if (self.session) |session| session.destroy();
        self.session = null;
        if (self.source) |source| source.destroy();
        self.source = null;
        self.freeBuffer();
        self.constraints = false;
        self.supported = false;
    }
    fn freeBuffer(self: *Window) void {
        if (self.buffer) |buffer| buffer.destroy();
        self.buffer = null;
        if (self.mapped) |memory| _ = linux.munmap(@ptrCast(memory), self.length);
        self.mapped = null;
        self.length = 0;
    }
    fn destroy(self: *Window) void {
        self.stop();
        if (self.image) |image| image.deinit(self.client.allocator);
        if (self.icon) |icon| decode.free(self.client.allocator, icon);
        const a = self.client.allocator;
        freeString(a, self.id);
        freeString(a, self.title);
        freeString(a, self.app_id);
        self.handle.destroy();
        self.client.allocator.destroy(self);
    }
    fn capture(self: *Window) void {
        const client = self.client;
        if (self.session == null) {
            const source = client.sources.?.create_source(self.handle);
            self.source = source;
            const session = client.captures.?.create_session(source, 0);
            self.session = session;
            session.listen(Window, self, sessionEvent);
            return;
        }
        if (!self.constraints or !self.supported or self.frame != null or self.thumbnail != null) return;
        if (self.width == 0 or self.height == 0 or self.width > 8192 or self.height > 8192) return;
        const stride = captureStride(self.width, self.format);
        const length: usize = @as(usize, stride) * self.height;
        if (length > 64 * 1024 * 1024) return;
        if (self.buffer != null and (self.buffer_width != self.width or self.buffer_height != self.height or self.buffer_format != self.format)) self.freeBuffer();
        if (self.buffer == null) {
            const shm = helpers.shmBufferLayout(client.shm.?, "desktop-overview", length, self.width, self.height, stride, self.format) catch return;
            self.mapped = shm.memory;
            self.length = length;
            self.buffer_width = self.width;
            self.buffer_height = self.height;
            self.buffer_format = self.format;
            self.buffer = shm.buffer;
        }
        const frame = self.session.?.create_frame();
        self.frame = frame;
        frame.listen(Window, self, frameEvent);
        frame.attach_buffer(self.buffer.?);
        frame.damage_buffer(0, 0, @intCast(self.width), @intCast(self.height));
        frame.capture();
    }
    fn handleEvent(self: *Window, _: wl.ext_foreign_toplevel_handle_v1, event: wl.ext_foreign_toplevel_handle_v1.Event) void {
        switch (event) {
            .closed => closed(self),
            .done => self.client.changed(self.client.context),
            .title => |value| setString(self.client.allocator, &self.title, value.title),
            .app_id => |value| appId(self.client.environ, self, value.app_id),
            .identifier => |value| setString(self.client.allocator, &self.id, value.identifier),
        }
    }
    fn sessionEvent(self: *Window, _: wl.ext_image_copy_capture_session_v1, event: wl.ext_image_copy_capture_session_v1.Event) void {
        switch (event) {
            .buffer_size => |value| {
                self.width = value.width;
                self.height = value.height;
            },
            .shm_format => |value| shmFormat(self, value.format),
            .done => {
                self.constraints = true;
                if (self.client.active) {
                    self.capture();
                    self.client.flush();
                }
            },
            .stopped => self.stop(),
            else => {},
        }
    }
    fn frameEvent(self: *Window, frame: wl.ext_image_copy_capture_frame_v1, event: wl.ext_image_copy_capture_frame_v1.Event) void {
        switch (event) {
            .ready => {
                frame.destroy();
                self.frame = null;
                ready(self);
            },
            .failed => {
                frame.destroy();
                self.frame = null;
                self.freeBuffer();
            },
            else => {},
        }
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    /// Application entries and icons for window icons.
    resources: *Resources,
    connection: *wire.Connection,
    registry: wl.wl_registry,
    shm: ?wl.wl_shm = null,
    list: ?wl.ext_foreign_toplevel_list_v1 = null,
    sources: ?wl.ext_foreign_toplevel_image_capture_source_manager_v1 = null,
    captures: ?wl.ext_image_copy_capture_manager_v1 = null,
    control: ?wl.dotfiles_overview_v1 = null,
    windows: std.ArrayList(*Window) = .empty,
    thumbnails: usize = 0,
    workspaces: [32]Workspace = @splat(.{}),
    count: u32 = 0,
    current: u32 = 0,
    pending_count: u32 = 0,
    pending_current: u32 = 0,
    pending_stacking: usize = 0,
    snapshot_dirty: bool = false,
    active: bool = false,
    streaming: bool = false,
    connected: bool = true,
    fd_source: u32 = 0,
    context: ?*anyopaque,
    changed: *const fn (?*anyopaque) void,

    pub fn create(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources, context: ?*anyopaque, changed: *const fn (?*anyopaque) void) !*Client {
        const connection = wire.Connection.connect(a, io, environ) catch return error.NoWaylandDisplay;
        const self = a.create(Client) catch |err| {
            connection.deinit();
            return err;
        };
        const display: wl.wl_display = .{ .proxy = connection.display() };
        self.* = .{ .allocator = a, .io = io, .environ = environ, .loop = loop, .resources = resources, .connection = connection, .registry = display.get_registry(), .context = context, .changed = changed };
        errdefer self.destroy();
        self.registry.listen(Client, self, registryEvent);
        connection.roundtrip() catch return error.WaylandDisconnected;
        connection.roundtrip() catch return error.WaylandDisconnected;
        if (self.shm == null or self.list == null or self.sources == null or self.captures == null or self.control == null) return error.OverviewProtocolUnavailable;
        self.fd_source = loop.watch(connection.getFd(), self, dispatch);
        return self;
    }
    pub fn destroy(self: *Client) void {
        if (self.fd_source != 0) _ = self.loop.remove(self.fd_source);
        self.connected = false;
        for (self.windows.items) |window| window.stop();
        self.drainThumbnails();
        for (self.windows.items) |window| window.destroy();
        self.windows.deinit(self.allocator);
        if (self.control) |control| control.destroy();
        if (self.captures) |manager| manager.destroy();
        if (self.sources) |manager| manager.destroy();
        if (self.list) |list| list.destroy();
        if (self.shm) |shm| shm.destroy();
        self.registry.destroy();
        self.connection.deinit();
        self.allocator.destroy(self);
    }
    fn drainThumbnails(self: *Client) void {
        while (self.thumbnails != 0) _ = self.loop.iteration(true);
    }
    pub fn visible(self: *Client, active: bool) void {
        self.active = active;
        self.streaming = false;
        if (!active) for (self.windows.items) |window| window.stop();
        self.flush();
    }
    pub fn refresh(self: *Client) void {
        if (!self.connected) return;
        self.pending_count = 0;
        self.pending_current = self.current;
        self.snapshot_dirty = false;
        self.control.?.refresh();
        self.flush();
    }
    pub fn tick(self: *Client) void {
        if (!self.connected or !self.active) return;
        self.streaming = true;
        for (self.windows.items) |window| {
            if (window.workspace == self.current or window.sticky or window.image == null) window.capture();
        }
        self.flush();
    }
    /// Resolve desktop geometry and stacking before mapping the opening frame.
    pub fn refreshBeforeShow(self: *Client) void {
        self.refresh();
        if (self.connected) self.connection.roundtrip() catch self.disconnect();
    }
    /// Seed previews on first open without recapturing existing thumbnails
    /// during a transition. Regular live updates resume after the animation.
    pub fn captureMissing(self: *Client) void {
        if (!self.connected or !self.active) return;
        for (self.windows.items) |window| if (window.image == null) window.capture();
        self.flush();
    }
    pub fn flush(self: *Client) void {
        if (self.connected) self.connection.flush() catch self.disconnect();
    }
    fn disconnect(self: *Client) void {
        self.connected = false;
        if (self.fd_source != 0) _ = self.loop.remove(self.fd_source);
        self.fd_source = 0;
    }
    pub fn activate(self: *Client, window: *Window) void {
        if (window.id == null) return;
        self.control.?.activate(std.mem.span(window.id));
        // The closing transition must already have the newly raised window
        // above its neighbours, even before the next periodic refresh.
        self.refreshBeforeShow();
    }
    pub fn close(self: *Client, window: *Window) void {
        if (window.id == null) return;
        self.control.?.close(std.mem.span(window.id));
        self.flush();
    }
    pub fn switchWorkspace(self: *Client, index: u32) void {
        self.control.?.switch_workspace(index);
        self.flush();
        self.refresh();
    }
    pub fn move(self: *Client, window: *Window, index: u32) void {
        if (window.id == null) return;
        self.control.?.move(std.mem.span(window.id), index);
        self.flush();
        self.refresh();
    }
    fn registryEvent(self: *Client, registry: wl.wl_registry, event: wl.wl_registry.Event) void {
        const value = switch (event) {
            .global => |global| global,
            .global_remove => return,
        };
        const s = value.interface;
        if (std.mem.eql(u8, s, "wl_shm")) {
            self.shm = registry.bind(value.name, wl.wl_shm, 1);
        } else if (std.mem.eql(u8, s, "ext_foreign_toplevel_list_v1")) {
            const list = registry.bind(value.name, wl.ext_foreign_toplevel_list_v1, 1);
            self.list = list;
            list.listen(Client, self, listEvent);
        } else if (std.mem.eql(u8, s, "ext_foreign_toplevel_image_capture_source_manager_v1")) {
            self.sources = registry.bind(value.name, wl.ext_foreign_toplevel_image_capture_source_manager_v1, 1);
        } else if (std.mem.eql(u8, s, "ext_image_copy_capture_manager_v1")) {
            self.captures = registry.bind(value.name, wl.ext_image_copy_capture_manager_v1, 1);
        } else if (std.mem.eql(u8, s, "dotfiles_overview_v1")) {
            const control = registry.bind(value.name, wl.dotfiles_overview_v1, 1);
            self.control = control;
            control.listen(Client, self, controlEvent);
        }
    }
    fn listEvent(self: *Client, _: wl.ext_foreign_toplevel_list_v1, event: wl.ext_foreign_toplevel_list_v1.Event) void {
        switch (event) {
            .toplevel => |value| {
                const window = self.allocator.create(Window) catch @panic("out of memory");
                window.* = .{ .client = self, .handle = value.toplevel };
                self.windows.append(self.allocator, window) catch @panic("out of memory");
                value.toplevel.listen(Window, window, Window.handleEvent);
            },
            .finished => {},
        }
    }
    fn controlEvent(self: *Client, _: wl.dotfiles_overview_v1, event: wl.dotfiles_overview_v1.Event) void {
        switch (event) {
            .workspace => |value| workspace(self, value.index, value.name, value.active),
            .window => |value| placement(self, value.identifier, value.workspace, value.x, value.y, value.width, value.height, value.sticky),
            .done => snapshotDone(self),
            .overview => {},
        }
    }
};

fn dispatch(self: *Client, _: c_int, condition: u32) bool {
    const ok = condition & (mainloop.HUP | mainloop.ERR) == 0 and if (self.connection.readAndDispatch()) |_| true else |_| false;
    if (!ok) {
        self.connected = false;
        self.fd_source = 0;
        self.changed(self.context);
        return false;
    }
    return true;
}
fn closed(window: *Window) void {
    const client = window.client;
    for (client.windows.items, 0..) |item, i| if (item == window) {
        _ = client.windows.orderedRemove(i);
        break;
    };
    window.destroy();
    client.changed(client.context);
}
fn appId(environ: *Environment, w: *Window, value: [:0]const u8) void {
    setString(w.client.allocator, &w.app_id, value);
    if (w.icon) |icon| decode.free(w.client.allocator, icon);
    w.icon = null;
    var filename: [1024]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&filename, "{s}.desktop", .{value}, 0) catch return;
    const appinfo = @import("desktop-appinfo.zig");
    const info = appinfo.lookup(environ, w.client.allocator, w.client.resources, path) orelse appinfo.lookup(environ, w.client.allocator, w.client.resources, value);
    defer if (info) |app| app.unref();
    w.icon = icons.loadApp(w.client.resources, w.client.allocator, if (info) |app| app.icon else null, 128, null, "application-x-executable");
}
fn workspace(self: *Client, index: u32, name: [:0]const u8, active: u32) void {
    if (index >= self.workspaces.len) return;
    if (index == 0) {
        self.pending_count = 0;
        self.pending_stacking = 0;
    }
    if (!std.mem.eql(u8, std.mem.sliceTo(&self.workspaces[index].name, 0), name)) {
        const slot = &self.workspaces[index].name;
        const len = @min(name.len, slot.len - 1);
        @memcpy(slot[0..len], name[0..len]);
        slot[len] = 0;
        self.snapshot_dirty = true;
    }
    self.pending_count = @max(self.pending_count, index + 1);
    if (active != 0) self.pending_current = index;
}
fn placement(self: *Client, id: [:0]const u8, index: u32, x: i32, y: i32, width: i32, height: i32, sticky: u32) void {
    const stacking = self.pending_stacking;
    self.pending_stacking += 1;
    for (self.windows.items) |w| if (std.mem.eql(u8, std.mem.span(w.id), id)) {
        if (w.stacking != stacking) {
            w.stacking = stacking;
            self.snapshot_dirty = true;
        }
        const is_sticky = sticky != 0;
        const geom = Rect{ .x = @floatFromInt(x), .y = @floatFromInt(y), .w = @floatFromInt(@max(1, width)), .h = @floatFromInt(@max(1, height)) };
        if (w.workspace != index or w.sticky != is_sticky or w.geometry.x != geom.x or w.geometry.y != geom.y or w.geometry.w != geom.w or w.geometry.h != geom.h) {
            w.workspace = index;
            w.sticky = is_sticky;
            w.geometry = geom;
            self.snapshot_dirty = true;
        }
        break;
    };
}
fn snapshotDone(self: *Client) void {
    if (self.count != self.pending_count or self.current != self.pending_current) {
        self.count = self.pending_count;
        self.current = self.pending_current;
        self.snapshot_dirty = true;
    }
    if (self.snapshot_dirty) {
        self.snapshot_dirty = false;
        self.changed(self.context);
    }
}
fn shmFormat(w: *Window, value: u32) void {
    if (value == formats.argb8888 or value == formats.xrgb8888 or value == formats.abgr8888 or value == formats.xbgr8888 or value == formats.bgr888) {
        w.format = value;
        w.supported = true;
    }
}
fn captureStride(width: u32, format_value: u32) u32 {
    // NVIDIA can prefer packed RGB readback. Keep every SHM row aligned.
    const bytes: u32 = if (format_value == formats.bgr888) 3 else 4;
    return std.mem.alignForward(u32, width * bytes, 4);
}
// Filtering a large capture can exceed a high-refresh display's frame budget.
// Workers only read pixels and create owned thumbnails. Wayland objects and
// window state stay on the main context. Until completion, capture() cannot
// submit another frame into the borrowed mapping.
const Thumbnail = struct {
    client: *Client,
    owner: ?*Window,
    source: @import("desktop-raster.zig").Image,
    result: ?Image = null,
    owns_mapping: bool = false,

    fn start(window: *Window, source: @import("desktop-raster.zig").Image) void {
        const client = window.client;
        const a = client.allocator;
        const self = a.create(Thumbnail) catch return;
        self.* = .{ .client = client, .owner = window, .source = source };
        window.thumbnail = self;
        client.thumbnails += 1;
        client.loop.background(self, work, completed);
    }

    fn work(self: *Thumbnail) void {
        self.result = makeImage(self.client.allocator, self.source) catch null;
    }
    fn makeImage(allocator: std.mem.Allocator, source: @import("desktop-raster.zig").Image) !Image {
        const normalized = try Image.normalize(allocator, source);
        if (@max(source.width, source.height) <= 1024) return normalized;
        defer normalized.deinit(allocator);
        const ratio = 1024.0 / @as(f64, @floatFromInt(@max(source.width, source.height)));
        const width: u32 = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(source.width)) * ratio)));
        const height: u32 = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(source.height)) * ratio)));
        // Area filtering keeps text in large windows legible when minified.
        return @import("desktop-image.zig").resample(allocator, normalized, width, height);
    }
    fn completed(self: *Thumbnail) void {
        const window = self.owner orelse return self.destroy();
        window.thumbnail = null;
        const image = self.result orelse return self.destroy();
        self.result = null;
        const client = self.client;
        self.destroy();
        if (window.image) |old| old.deinit(client.allocator);
        window.image = image;
        // Re-arm as soon as filtering releases the shared buffer. Waiting for
        // the overview's housekeeping timer caps video at 30 Hz and adds an
        // extra timer interval whenever filtering misses a tick. The capture
        // protocol waits for source damage; static windows stay idle.
        if (client.streaming and client.active and client.connected and (window.workspace == client.current or window.sticky)) {
            window.capture();
            client.flush();
        }
        window.client.changed(window.client.context);
    }
    fn destroy(self: *Thumbnail) void {
        const client = self.client;
        if (self.result) |image| image.deinit(client.allocator);
        if (self.owns_mapping) _ = linux.munmap(self.source.pixels.ptr, self.source.pixels.len);
        client.allocator.destroy(self);
        client.thumbnails -= 1;
    }
};

fn ready(w: *Window) void {
    const memory: [*]const u8 = @ptrCast(w.mapped orelse return);
    Thumbnail.start(w, .{
        .pixels = memory[0..w.length],
        .width = w.buffer_width,
        .height = w.buffer_height,
        .stride = captureStride(w.buffer_width, w.buffer_format),
        .format = switch (w.buffer_format) {
            formats.argb8888 => .argb,
            formats.xrgb8888 => .xrgb,
            formats.abgr8888 => .abgr,
            formats.xbgr8888 => .xbgr,
            // DRM BGR888 is stored as R, G, B bytes on our little-endian hosts.
            formats.bgr888 => .rgb,
            else => return,
        },
    });
}

test "NVIDIA packed RGB capture negotiates and preserves colors across padded rows" {
    var window: Window = .{ .client = undefined, .handle = undefined };
    shmFormat(&window, formats.bgr888);
    try std.testing.expect(window.supported);
    try std.testing.expectEqual(@as(u32, formats.bgr888), window.format);
    const stride = captureStride(1, window.format);
    try std.testing.expectEqual(@as(u32, 4), stride);
    try std.testing.expectEqual(@as(u32, 12), captureStride(3, window.format));
    const pixels = [_]u8{ 255, 0, 0, 0xde, 0, 0, 255, 0xad };
    const image = try Thumbnail.makeImage(std.testing.allocator, .{
        .pixels = &pixels,
        .width = 1,
        .height = 2,
        .stride = stride,
        .format = .rgb,
    });
    defer image.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u32, &.{ 0xffff0000, 0xff0000ff }, std.mem.bytesAsSlice(u32, image.pixels));
}

test "worker thumbnails downsample premultiplied capture pixels into independent storage" {
    const allocator = std.testing.allocator;
    const words = try allocator.alloc(u32, 2048 * 2);
    defer allocator.free(words);
    for (words, 0..) |*word, index| word.* = if (index % 2 == 0) 0x80800000 else 0x80000080;
    const image = try Thumbnail.makeImage(allocator, .{
        .pixels = std.mem.sliceAsBytes(words),
        .width = 2048,
        .height = 2,
        .stride = 2048 * 4,
        .format = .argb,
    });
    defer image.deinit(allocator);
    @memset(words, 0xff00ff00);
    try std.testing.expectEqual(@as(u32, 1024), image.width);
    try std.testing.expectEqual(@as(u32, 1), image.height);
    for (std.mem.bytesAsSlice(u32, image.pixels)) |word| try std.testing.expectEqual(@as(u32, 0x80400040), word);
}

test "overview snapshots track focus stacking changes without changing picker order" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const State = struct {
        changes: usize = 0,
        fn change(data: ?*anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(data))).changes += 1;
        }
    };
    var state: State = .{};
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    var client: Client = .{ .allocator = std.testing.allocator, .io = std.testing.io, .environ = environ, .loop = loop, .resources = &resources, .connection = undefined, .registry = undefined, .context = &state, .changed = &State.change };
    var older: Window = .{ .client = &client, .handle = undefined, .id = @constCast("older") };
    var newer: Window = .{ .client = &client, .handle = undefined, .id = @constCast("newer") };
    defer client.windows.deinit(std.testing.allocator);
    try client.windows.appendSlice(std.testing.allocator, &.{ &older, &newer });

    workspace(&client, 0, "1", 1);
    placement(&client, "older", 0, 0, 32, 800, 600, 0);
    placement(&client, "newer", 0, 0, 32, 800, 600, 0);
    snapshotDone(&client);
    try std.testing.expect(older.stacking < newer.stacking);
    state.changes = 0;

    // Reactivate the older window with identical geometry.
    workspace(&client, 0, "1", 1);
    placement(&client, "newer", 0, 0, 32, 800, 600, 0);
    placement(&client, "older", 0, 0, 32, 800, 600, 0);
    snapshotDone(&client);
    try std.testing.expect(older.stacking > newer.stacking);
    try std.testing.expectEqual(@as(usize, 1), state.changes);
    try std.testing.expectEqual(&older, client.windows.items[0]);
    try std.testing.expectEqual(&newer, client.windows.items[1]);
}

test "thumbnail workers publish owned pixels and discard captures detached on hide" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    var test_loop: mainloop.MainLoop = .init(std.testing.allocator, std.testing.io);
    defer test_loop.deinit();
    const loop = &test_loop;
    const State = struct {
        changed: bool = false,
        fn change(data: ?*anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(data))).changed = true;
        }
    };
    var state: State = .{};
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    var client: Client = .{ .allocator = std.testing.allocator, .io = std.testing.io, .environ = environ, .loop = loop, .resources = &resources, .connection = undefined, .registry = undefined, .context = &state, .changed = &State.change };
    var window: Window = .{ .client = &client, .handle = undefined };
    defer {
        window.stop();
        client.drainThumbnails();
        if (window.image) |image| image.deinit(std.testing.allocator);
    }
    const fd_rc = linux.memfd_create("thumbnail-test", linux.MFD.CLOEXEC);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(fd_rc));
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);
    try std.testing.expect(linux.ftruncate(fd, 16) == 0);
    const mapping_rc = linux.mmap(null, 16, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (linux.errno(mapping_rc) != .SUCCESS) return error.TestUnexpectedResult;
    const mapping: [*]u8 = @ptrFromInt(mapping_rc);
    const words: [*]u32 = @ptrCast(@alignCast(mapping));
    @memset(words[0..4], 0x00604020);
    window.mapped = mapping;
    window.length = 16;
    const source: @import("desktop-raster.zig").Image = .{ .pixels = @as([*]const u8, @ptrCast(mapping))[0..16], .width = 2, .height = 2, .stride = 8, .format = .xrgb };
    Thumbnail.start(&window, source);
    const deadline = std.Io.Clock.awake.now(std.testing.io).toMicroseconds() + 2_000_000;
    while (window.thumbnail != null and std.Io.Clock.awake.now(std.testing.io).toMicroseconds() < deadline) {
        while (loop.iteration(false)) {}
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(window.thumbnail == null and state.changed);
    try std.testing.expectEqual(@as(u32, 0xff604020), std.mem.bytesAsSlice(u32, window.image.?.pixels)[0]);
    // The next capture may reuse the mapping only after filtering completes.
    @memset(words[0..4], 0x0000ff00);
    state.changed = false;
    Thumbnail.start(&window, source);
    try std.testing.expect(window.thumbnail != null);
    window.stop();
    try std.testing.expect(window.mapped == null and window.thumbnail == null);
    client.drainThumbnails();
    try std.testing.expect(!state.changed);
    try std.testing.expectEqual(@as(u32, 0xff604020), std.mem.bytesAsSlice(u32, window.image.?.pixels)[0]);
}

/// Replaces a window string owned by the client's allocator.
fn setString(a: std.mem.Allocator, slot: *[*c]u8, value: []const u8) void {
    freeString(a, slot.*);
    slot.* = if (a.dupeSentinel(u8, std.mem.sliceTo(value, 0), 0)) |copy| copy.ptr else |_| null;
}

fn freeString(a: std.mem.Allocator, value: [*c]u8) void {
    if (value != null) a.free(std.mem.span(value));
}
