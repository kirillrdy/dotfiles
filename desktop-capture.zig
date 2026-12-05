//! The overview's model of the desktop: windows, workspaces and window actions,
//! all read from and applied through the compositor's desk in this process,
//! which also draws live window previews itself.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const decode = @import("desktop-decode.zig");
const icons = @import("desktop-icons.zig");
const mainloop = @import("desktop-loop");
const Desk = @import("desktop-compositor.zig").Desk;
const Resources = @import("desktop-resources.zig").Resources;
pub const Rect = struct { x: f64 = 0, y: f64 = 0, w: f64 = 1, h: f64 = 1 };

pub const Window = struct {
    client: *Client,
    id: [:0]const u8 = "",
    title: [:0]const u8 = "",
    app_id: [:0]const u8 = "",
    workspace: u32 = 0,
    stacking: usize = 0,
    geometry: Rect = .{},
    target: Rect = .{},
    icon: ?decode.Image = null,

    fn destroy(self: *Window) void {
        const a = self.client.allocator;
        if (self.icon) |icon| decode.free(a, icon);
        for ([_][:0]const u8{ self.id, self.title, self.app_id }) |value| freeString(a, value);
        a.destroy(self);
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    environ: *Environment,
    /// Application entries and icons for window icons.
    resources: *Resources,
    desk: ?*Desk = null,
    /// Windows in the order the overview first saw them, which keeps picker order stable.
    windows: std.ArrayList(*Window) = .empty,
    /// The last snapshot, reused between refreshes.
    snapshot: Desk.Snapshot = .{},
    count: u32 = Desk.workspaces,
    current: u32 = 0,
    context: ?*anyopaque,
    changed: *const fn (?*anyopaque) void,

    pub fn create(allocator: std.mem.Allocator, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources, context: ?*anyopaque, changed: *const fn (?*anyopaque) void) !*Client {
        const desk = loop.getShared(Desk, Desk.key) orelse return error.NoCompositorInProcess;
        const self = try allocator.create(Client);
        self.* = .{ .allocator = allocator, .environ = environ, .resources = resources, .desk = desk, .context = context, .changed = changed };
        self.refresh();
        return self;
    }
    pub fn destroy(self: *Client) void {
        for (self.windows.items) |window| window.destroy();
        self.windows.deinit(self.allocator);
        self.snapshot.deinit(self.allocator);
        self.allocator.destroy(self);
    }
    /// Reads windows, names and placement from the compositor, calling `changed` if any differ.
    pub fn refresh(self: *Client) void {
        const desk = self.desk orelse return;
        if (!desk.snapshot(self.allocator, &self.snapshot)) return;
        self.apply(self.snapshot);
    }
    pub fn activate(self: *Client, window: *Window) void {
        const desk = self.desk orelse return;
        desk.activate(window.id);
        // The closing transition must already have the newly raised window
        // above its neighbours, even before the next periodic refresh.
        self.refresh();
    }
    pub fn close(self: *Client, window: *Window) void {
        const desk = self.desk orelse return;
        desk.close(window.id);
    }
    pub fn switchWorkspace(self: *Client, index: u32) void {
        const desk = self.desk orelse return;
        desk.switchWorkspace(index);
        self.refresh();
    }
    pub fn move(self: *Client, window: *Window, index: u32) void {
        const desk = self.desk orelse return;
        desk.move(window.id, index);
        self.refresh();
    }
    fn find(self: *Client, id: []const u8) ?*Window {
        for (self.windows.items) |window| if (std.mem.eql(u8, window.id, id)) return window;
        return null;
    }
    /// Brings the known windows in line with a snapshot, calling `changed` if anything differs.
    fn apply(self: *Client, snapshot: Desk.Snapshot) void {
        var dirty = self.current != snapshot.current;
        self.current = snapshot.current;
        // Closed windows leave; the rest keep their order.
        var index: usize = 0;
        while (index < self.windows.items.len) {
            const window = self.windows.items[index];
            const open = for (snapshot.windows.items) |placed| {
                if (std.mem.eql(u8, placed.identifier(), window.id)) break true;
            } else false;
            if (open) {
                index += 1;
            } else {
                _ = self.windows.orderedRemove(index);
                window.destroy();
                dirty = true;
            }
        }
        for (snapshot.windows.items, 0..) |*placed, stacking| {
            const known = self.find(placed.identifier());
            const window = known orelse created: {
                const window = self.allocator.create(Window) catch return;
                window.* = .{ .client = self };
                window.id = dupeString(self.allocator, placed.identifier()) catch {
                    self.allocator.destroy(window);
                    return;
                };
                self.windows.append(self.allocator, window) catch {
                    window.destroy();
                    return;
                };
                dirty = true;
                break :created window;
            };
            if (!std.mem.eql(u8, window.title, placed.name())) {
                setString(self.allocator, &window.title, placed.name());
                dirty = true;
            }
            if (!std.mem.eql(u8, window.app_id, placed.appId()) or known == null) {
                setString(self.allocator, &window.app_id, placed.appId());
                self.loadIcon(window);
                dirty = true;
            }
            const geom = Rect{ .x = @floatFromInt(placed.x), .y = @floatFromInt(placed.y), .w = @floatFromInt(@max(1, placed.width)), .h = @floatFromInt(@max(1, placed.height)) };
            if (window.stacking != stacking or window.workspace != placed.workspace or !std.meta.eql(window.geometry, geom)) {
                window.stacking = stacking;
                window.workspace = placed.workspace;
                window.geometry = geom;
                dirty = true;
            }
        }
        if (dirty) self.changed(self.context);
    }
    fn loadIcon(self: *Client, window: *Window) void {
        if (window.icon) |icon| decode.free(self.allocator, icon);
        window.icon = null;
        const appinfo = @import("desktop-appinfo.zig");
        var filename: [1024]u8 = undefined;
        const info = if (std.fmt.bufPrintSentinel(&filename, "{s}.desktop", .{window.app_id}, 0)) |path|
            appinfo.lookup(self.environ, self.allocator, self.resources, path) orelse appinfo.lookup(self.environ, self.allocator, self.resources, window.app_id)
        else |_|
            null;
        defer if (info) |app| app.unref();
        window.icon = icons.loadApp(self.resources, self.allocator, if (info) |app| app.icon else null, 128, null, "application-x-executable");
    }
};

/// Window strings are owned by the client's allocator, except the shared empty string.
fn dupeString(a: std.mem.Allocator, value: []const u8) ![:0]const u8 {
    return if (value.len == 0) "" else try a.dupeSentinel(u8, value, 0);
}
fn setString(a: std.mem.Allocator, slot: *[:0]const u8, value: []const u8) void {
    freeString(a, slot.*);
    slot.* = dupeString(a, value) catch "";
}
fn freeString(a: std.mem.Allocator, value: [:0]const u8) void {
    if (value.len > 0) a.free(value);
}

test "overview snapshots add, rename and remove windows and track stacking without changing picker order" {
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
    defer {
        for (client.windows.items) |window| window.destroy();
        client.windows.deinit(std.testing.allocator);
    }
    const placed = struct {
        fn window(id: []const u8, title: []const u8) Desk.Window {
            var value: Desk.Window = .{ .workspace = 0, .x = 0, .y = 32, .width = 800, .height = 600 };
            value.setText(.id, id);
            value.setText(.title, title);
            return value;
        }
    };
    var snapshot: Desk.Snapshot = .{};
    defer snapshot.deinit(std.testing.allocator);
    try snapshot.windows.appendSlice(std.testing.allocator, &.{ placed.window("older", "Older"), placed.window("newer", "Newer") });
    client.apply(snapshot);
    try std.testing.expectEqual(@as(usize, 2), client.windows.items.len);
    const older = client.windows.items[0];
    const newer = client.windows.items[1];
    try std.testing.expectEqualStrings("Older", older.title);
    try std.testing.expect(older.stacking < newer.stacking);
    state.changes = 0;

    // Reactivate the older window with identical geometry.
    snapshot.windows.clearRetainingCapacity();
    try snapshot.windows.appendSlice(std.testing.allocator, &.{ placed.window("newer", "Newer"), placed.window("older", "Older") });
    client.apply(snapshot);
    try std.testing.expect(older.stacking > newer.stacking);
    try std.testing.expectEqual(@as(usize, 1), state.changes);
    try std.testing.expectEqual(older, client.windows.items[0]);
    try std.testing.expectEqual(newer, client.windows.items[1]);
    client.apply(snapshot);
    try std.testing.expectEqual(@as(usize, 1), state.changes);

    // A retitled window keeps its place; a closed one leaves.
    snapshot.windows.items[1] = placed.window("older", "Renamed");
    client.apply(snapshot);
    try std.testing.expectEqual(@as(usize, 2), state.changes);
    try std.testing.expectEqualStrings("Renamed", older.title);
    try std.testing.expectEqual(older, client.windows.items[0]);
    _ = snapshot.windows.orderedRemove(0);
    client.apply(snapshot);
    try std.testing.expectEqual(@as(usize, 3), state.changes);
    try std.testing.expectEqual(@as(usize, 1), client.windows.items.len);
    try std.testing.expectEqual(older, client.windows.items[0]);
}
