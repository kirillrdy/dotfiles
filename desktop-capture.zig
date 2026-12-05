//! The overview's model of the desktop: windows, workspaces and window actions.
//! Window names and icons come from ext-foreign-toplevel-list; placement and
//! actions from the compositor's desk in this process, which also draws live
//! window previews itself.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const wl = @import("wayland-client");
const native_surface = @import("desktop-surface.zig");
const decode = @import("desktop-decode.zig");
const icons = @import("desktop-icons.zig");
const Desk = @import("desktop-compositor.zig").Desk;
const Resources = @import("desktop-resources.zig").Resources;
pub const Rect = struct { x: f64 = 0, y: f64 = 0, w: f64 = 1, h: f64 = 1 };

pub const Window = struct {
    client: *Client,
    handle: wl.ext_foreign_toplevel_handle_v1,
    id: [*c]u8 = null,
    title: [*c]u8 = null,
    app_id: [*c]u8 = null,
    workspace: u32 = 0,
    stacking: usize = 0,
    geometry: Rect = .{},
    target: Rect = .{},
    icon: ?decode.Image = null,

    fn destroy(self: *Window) void {
        if (self.icon) |icon| decode.free(self.client.allocator, icon);
        const a = self.client.allocator;
        freeString(a, self.id);
        freeString(a, self.title);
        freeString(a, self.app_id);
        self.handle.destroy();
        self.client.allocator.destroy(self);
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
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    environ: *Environment,
    /// Application entries and icons for window icons.
    resources: *Resources,
    /// Shared native Wayland connection owned by the overview.
    native: ?*native_surface.Client = null,
    desk: ?*Desk = null,
    list: ?wl.ext_foreign_toplevel_list_v1 = null,
    windows: std.ArrayList(*Window) = .empty,
    /// The last placement snapshot, reused between refreshes.
    snapshot: Desk.Snapshot = .{},
    count: u32 = Desk.workspaces,
    current: u32 = 0,
    context: ?*anyopaque,
    changed: *const fn (?*anyopaque) void,

    pub fn create(native: *native_surface.Client, resources: *Resources, context: ?*anyopaque, changed: *const fn (?*anyopaque) void) !*Client {
        if (native.toplevel_list_global == 0) return error.ToplevelListUnavailable;
        const desk = native.loop.getShared(Desk, Desk.key) orelse return error.NoCompositorInProcess;
        const self = try native.allocator.create(Client);
        self.* = .{ .allocator = native.allocator, .environ = native.environ, .resources = resources, .native = native, .desk = desk, .context = context, .changed = changed };
        errdefer self.destroy();
        const list = native.registry.bind(native.toplevel_list_global, wl.ext_foreign_toplevel_list_v1, 1);
        self.list = list;
        list.listen(Client, self, listEvent);
        native.roundtrip();
        if (native.failed) return error.WaylandDisconnected;
        return self;
    }
    pub fn destroy(self: *Client) void {
        for (self.windows.items) |window| window.destroy();
        self.windows.deinit(self.allocator);
        self.snapshot.deinit(self.allocator);
        if (self.list) |list| list.destroy();
        self.allocator.destroy(self);
    }
    /// Reads placement and stacking from the compositor, calling `changed` if they moved.
    pub fn refresh(self: *Client) void {
        const desk = self.desk orelse return;
        if (!desk.snapshot(self.allocator, &self.snapshot)) return;
        self.apply(self.snapshot);
    }
    /// Takes in windows the compositor announced since the last refresh, then refreshes.
    pub fn refreshBeforeShow(self: *Client) void {
        if (self.native) |native| native.roundtrip();
        self.refresh();
    }
    pub fn flush(self: *Client) void {
        if (self.native) |native| native.flush();
    }
    pub fn activate(self: *Client, window: *Window) void {
        if (window.id == null) return;
        const desk = self.desk orelse return;
        desk.activate(std.mem.span(window.id));
        // The closing transition must already have the newly raised window
        // above its neighbours, even before the next periodic refresh.
        self.refresh();
    }
    pub fn close(self: *Client, window: *Window) void {
        if (window.id == null) return;
        const desk = self.desk orelse return;
        desk.close(std.mem.span(window.id));
    }
    pub fn switchWorkspace(self: *Client, index: u32) void {
        const desk = self.desk orelse return;
        desk.switchWorkspace(index);
        self.refresh();
    }
    pub fn move(self: *Client, window: *Window, index: u32) void {
        if (window.id == null) return;
        const desk = self.desk orelse return;
        desk.move(std.mem.span(window.id), index);
        self.refresh();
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
    /// Applies a snapshot to the known windows, calling `changed` if anything moved.
    fn apply(self: *Client, snapshot: Desk.Snapshot) void {
        var dirty = self.current != snapshot.current;
        self.current = snapshot.current;
        for (snapshot.windows.items, 0..) |placed, stacking| {
            for (self.windows.items) |w| if (w.id != null and std.mem.eql(u8, std.mem.span(w.id), placed.identifier())) {
                const geom = Rect{ .x = @floatFromInt(placed.x), .y = @floatFromInt(placed.y), .w = @floatFromInt(@max(1, placed.width)), .h = @floatFromInt(@max(1, placed.height)) };
                if (w.stacking != stacking or w.workspace != placed.workspace or !std.meta.eql(w.geometry, geom)) {
                    w.stacking = stacking;
                    w.workspace = placed.workspace;
                    w.geometry = geom;
                    dirty = true;
                }
                break;
            };
        }
        if (dirty) self.changed(self.context);
    }
};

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
test "overview snapshots track focus stacking changes without changing picker order" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    const State = struct {
        changes: usize = 0,
        fn change(data: ?*anyopaque) void {
            @as(*@This(), @ptrCast(@alignCast(data))).changes += 1;
        }
    };
    var state: State = .{};
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    var client: Client = .{ .allocator = std.testing.allocator, .environ = environ, .resources = &resources, .context = &state, .changed = &State.change };
    var older: Window = .{ .client = &client, .handle = undefined, .id = @constCast("older") };
    var newer: Window = .{ .client = &client, .handle = undefined, .id = @constCast("newer") };
    defer client.windows.deinit(std.testing.allocator);
    try client.windows.appendSlice(std.testing.allocator, &.{ &older, &newer });
    const placed = struct {
        fn window(id: []const u8) Desk.Window {
            var value: Desk.Window = .{ .id_len = id.len, .workspace = 0, .x = 0, .y = 32, .width = 800, .height = 600 };
            @memcpy(value.id[0..id.len], id);
            return value;
        }
    };
    var snapshot: Desk.Snapshot = .{};
    defer snapshot.deinit(std.testing.allocator);
    try snapshot.windows.appendSlice(std.testing.allocator, &.{ placed.window("older"), placed.window("newer") });
    client.apply(snapshot);
    try std.testing.expect(older.stacking < newer.stacking);
    state.changes = 0;

    // Reactivate the older window with identical geometry.
    snapshot.windows.clearRetainingCapacity();
    try snapshot.windows.appendSlice(std.testing.allocator, &.{ placed.window("newer"), placed.window("older") });
    client.apply(snapshot);
    try std.testing.expect(older.stacking > newer.stacking);
    try std.testing.expectEqual(@as(usize, 1), state.changes);
    try std.testing.expectEqual(&older, client.windows.items[0]);
    try std.testing.expectEqual(&newer, client.windows.items[1]);
    client.apply(snapshot);
    try std.testing.expectEqual(@as(usize, 1), state.changes);
}

/// Replaces a window string owned by the client's allocator.
fn setString(a: std.mem.Allocator, slot: *[*c]u8, value: []const u8) void {
    freeString(a, slot.*);
    slot.* = if (a.dupeSentinel(u8, std.mem.sliceTo(value, 0), 0)) |copy| copy.ptr else |_| null;
}

fn freeString(a: std.mem.Allocator, value: [*c]u8) void {
    if (value != null) a.free(std.mem.span(value));
}
