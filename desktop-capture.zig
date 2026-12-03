//! The overview's model of the desktop: windows, workspaces and window actions.
//! The compositor draws live window previews itself (dotfiles_overview_v1).
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const wl = @import("wayland-client");
const wire = @import("wayland-wire");
const decode = @import("desktop-decode.zig");
const icons = @import("desktop-icons.zig");
const mainloop = @import("desktop-loop.zig");
const Resources = @import("desktop-resources.zig").Resources;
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
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    /// Application entries and icons for window icons.
    resources: *Resources,
    connection: *wire.Connection,
    registry: wl.wl_registry,
    list: ?wl.ext_foreign_toplevel_list_v1 = null,
    control: ?wl.dotfiles_overview_v1 = null,
    windows: std.ArrayList(*Window) = .empty,
    workspaces: [32]Workspace = @splat(.{}),
    count: u32 = 0,
    current: u32 = 0,
    pending_count: u32 = 0,
    pending_current: u32 = 0,
    pending_stacking: usize = 0,
    snapshot_dirty: bool = false,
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
        if (self.list == null or self.control == null) return error.OverviewProtocolUnavailable;
        self.fd_source = loop.watch(connection.getFd(), self, dispatch);
        return self;
    }
    pub fn destroy(self: *Client) void {
        if (self.fd_source != 0) _ = self.loop.remove(self.fd_source);
        self.connected = false;
        for (self.windows.items) |window| window.destroy();
        self.windows.deinit(self.allocator);
        if (self.control) |control| control.destroy();
        if (self.list) |list| list.destroy();
        self.registry.destroy();
        self.connection.deinit();
        self.allocator.destroy(self);
    }
    pub fn refresh(self: *Client) void {
        if (!self.connected) return;
        self.pending_count = 0;
        self.pending_current = self.current;
        self.snapshot_dirty = false;
        self.control.?.refresh();
        self.flush();
    }
    /// Resolve desktop geometry and stacking before mapping the opening frame.
    pub fn refreshBeforeShow(self: *Client) void {
        self.refresh();
        if (self.connected) self.connection.roundtrip() catch self.disconnect();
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
        if (std.mem.eql(u8, s, "ext_foreign_toplevel_list_v1")) {
            const list = registry.bind(value.name, wl.ext_foreign_toplevel_list_v1, 1);
            self.list = list;
            list.listen(Client, self, listEvent);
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

/// Replaces a window string owned by the client's allocator.
fn setString(a: std.mem.Allocator, slot: *[*c]u8, value: []const u8) void {
    freeString(a, slot.*);
    slot.* = if (a.dupeSentinel(u8, std.mem.sliceTo(value, 0), 0)) |copy| copy.ptr else |_| null;
}

fn freeString(a: std.mem.Allocator, value: [*c]u8) void {
    if (value != null) a.free(std.mem.span(value));
}
