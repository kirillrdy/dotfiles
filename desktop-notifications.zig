//! Freedesktop notification service with GNOME banners and persistent history.
const native = @import("desktop-surface.zig");
const banner = @import("desktop-notification-banner.zig");
const Resources = @import("desktop-resources.zig").Resources;
const std = @import("std");
const oom = @import("desktop-loop").oom;
const Image = @import("desktop-raster.zig").Image;
const view = banner;
const mainloop = @import("desktop-loop");
const dbus = @import("dbus");
const widgets = @import("desktop-widgets.zig");
const path = "/org/freedesktop/Notifications";
const name = "org.freedesktop.Notifications";
const xml =
    \\<node><interface name="org.freedesktop.Notifications">
    \\<method name="GetCapabilities"><arg type="as" direction="out"/></method>
    \\<method name="GetServerInformation"><arg type="s" direction="out"/><arg type="s" direction="out"/><arg type="s" direction="out"/><arg type="s" direction="out"/></method>
    \\<method name="Notify"><arg type="s" direction="in"/><arg type="u" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="as" direction="in"/><arg type="a{sv}" direction="in"/><arg type="i" direction="in"/><arg type="u" direction="out"/></method>
    \\<method name="CloseNotification"><arg type="u" direction="in"/></method>
    \\<signal name="NotificationClosed"><arg type="u"/><arg type="u"/></signal>
    \\<signal name="ActionInvoked"><arg type="u"/><arg type="s"/></signal>
    \\</interface></node>
;
const Notice = struct {
    allocator: std.mem.Allocator,
    id: u32,
    app: []const u8,
    title: []const u8,
    body: []const u8,
    icon: []const u8,
    sender: []const u8,
    actions: []view.Action,
    created: i64,
    image: ?Image = null,
    critical: bool = false,
    transient: bool = false,
    resident: bool = false,
    pending: bool = true,

    fn destroy(self: *Notice) void {
        if (self.image) |image| self.allocator.free(image.pixels);
        for (self.actions) |action| {
            self.allocator.free(action.key);
            self.allocator.free(action.label);
        }
        self.allocator.free(self.actions);
        for ([_][]const u8{ self.app, self.title, self.body, self.icon, self.sender }) |value| self.allocator.free(value);
        self.allocator.destroy(self);
    }
    fn data(self: *Notice) view.Data {
        return .{ .id = self.id, .app = self.app, .title = self.title, .body = self.body, .icon = self.icon, .image = self.image, .actions = self.actions, .created = self.created };
    }
};
pub const Service = struct {
    pub const shared_key = "desktop-notifications";
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    resources: *Resources,
    introspection: dbus.Introspection,
    source: ?*dbus.Source = null,
    lost_subscription: u32 = 0,
    name_lost: bool = false,
    connection: ?*dbus.Connection = null,
    registration: u32 = 0,
    owned: bool = false,
    notices: std.ArrayList(*Notice) = .empty,
    next_id: u32 = 1,
    active: ?*Notice = null,
    card: ?banner.View = null,
    client: ?*native.Client = null,
    output_listener: native.Listener = undefined,
    surface: ?*native.Surface = null,
    timer: u32 = 0,
    hovered: bool = false,
    calendar_open: bool = false,
    banners_enabled: bool = true,
    revision: u64 = 0,
    listeners: std.ArrayList(*widgets.Module) = .empty,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources) !*Service {
        const self = try allocator.create(Service);
        errdefer allocator.destroy(self);
        var introspection = try dbus.Introspection.parse(allocator, xml);
        errdefer introspection.deinit();
        self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .resources = resources, .introspection = introspection };
        errdefer self.cleanup();
        try self.start();
        const source = try dbus.acquire(allocator, io, environ, loop, .session);
        self.source = source;
        const connection = source.connection;
        self.connection = connection;
        self.registration = try connection.exportObject(path, &self.introspection.interfaces[0], mainloop.erase(method), null, self);
        self.lost_subscription = try connection.subscribeArg0("org.freedesktop.DBus", "org.freedesktop.DBus", "NameLost", "/org/freedesktop/DBus", name, mainloop.erase(lost), self);
        const code = connection.requestName(name, 0) catch 0;
        self.owned = code == 1;
        if (!self.owned) std.log.warn("notifications: {s} is owned by another process", .{name});
        try loop.setShared(shared_key, self);
        return self;
    }

    pub fn subscribe(self: *Service, listener: *widgets.Module) void {
        self.listeners.append(self.allocator, listener) catch |err| oom(err);
    }
    pub fn unsubscribe(self: *Service, listener: *widgets.Module) void {
        for (self.listeners.items, 0..) |entry, i| if (entry == listener) {
            _ = self.listeners.orderedRemove(i);
            return;
        };
    }
    pub fn history(self: *Service, allocator: std.mem.Allocator) ![]view.Data {
        const items = try allocator.alloc(view.Data, self.notices.items.len);
        for (items, self.notices.items) |*item, notice| {
            item.* = notice.data();
            item.image = null;
        }
        return items;
    }
    pub fn dismiss(self: *Service, id: u32) void {
        self.close(id, 2);
    }
    fn post(self: *Service, note: Note) void {
        const entries = [_]Hints.Entry{.{ .key = "urgency", .value = .{ .byte = note.urgency } }};
        _ = self.notify("", .{ note.app, 0, note.icon, note.summary, note.body, &.{}, .{ .entries = &entries }, -1 }) catch |err| std.log.err("notification: {s}", .{@errorName(err)});
    }
    pub fn destroy(self: *Service) void {
        if (self.loop.getShared(Service, shared_key) == self) self.loop.removeShared(shared_key);
        if (self.source) |source| {
            const connection = source.connection;
            if (self.lost_subscription != 0) connection.unsubscribe(self.lost_subscription);
            if (self.owned) connection.send(.{ .destination = "org.freedesktop.DBus", .path = "/org/freedesktop/DBus", .interface = "org.freedesktop.DBus", .member = "ReleaseName" }, .{name}) catch {};
        }
        self.cleanup();
        self.introspection.deinit();
        self.allocator.destroy(self);
    }
    fn lost(self: *Service, _: *const dbus.Message) void {
        self.owned = false;
        self.name_lost = true;
    }

    fn start(self: *Service) !void {
        const client = try native.Client.acquire(self.allocator, self.io, self.environ, self.loop);
        errdefer client.release();
        self.output_listener = .{ .callbacks = .{ .added = mainloop.erase(outputAdded), .removed = mainloop.erase(outputRemoved), .changed = mainloop.erase(outputChanged) }, .data = self };
        try client.subscribe(&self.output_listener);
        self.client = client;
    }
    fn outputAdded(self: *Service, _: *native.Output) void {
        if (self.active != null and self.surface == null) self.present() catch |err| std.log.err("notification output: {s}", .{@errorName(err)});
    }
    fn outputRemoved(self: *Service, output: *native.Output) void {
        if (self.surface) |surface| if (surface.output == output) {
            surface.destroy();
            self.surface = null;
            self.resetHover();
            for (self.client.?.outputs.items) |other| if (other != output) {
                self.map(other) catch |err| std.log.err("notification output: {s}", .{@errorName(err)});
                break;
            };
        };
    }
    fn outputChanged(self: *Service, output: *native.Output) void {
        if (self.surface) |surface| if (surface.output == output) self.layout() catch |err| std.log.err("notification layout: {s}", .{@errorName(err)});
    }
    fn present(self: *Service) !void {
        const client = self.client orelse return;
        if (client.outputs.items.len == 0) return;
        try self.map(client.outputs.items[0]);
    }
    fn map(self: *Service, output: *native.Output) !void {
        const notice = self.active orelse return;
        if (self.card == null) self.card = banner.View.init(self.allocator, self.io, self.resources, notice.data(), 529);
        const surface = try native.Surface.createPixels(output, .{
            .namespace = "desktop-notifications",
            .layer = 3,
            .anchors = native.top,
            .interactive = true,
            .cursor = .arrow,
            .exclusive_zone = 0,
        }, mainloop.erase(paint), self);
        errdefer surface.destroy();
        self.surface = surface;
        errdefer self.surface = null;
        surface.input = .{ .motion = mainloop.erase(motion), .leave = mainloop.erase(left), .button = mainloop.erase(button) };
        try self.layout();
        try surface.show();
    }
    fn layout(self: *Service) !void {
        const surface = self.surface orelse return;
        const card = if (self.card) |*card| card else return;
        const width: u32 = @intCast(std.math.clamp(surface.output.width(), 160, 529));
        if (card.width != width) {
            card.width = width;
            card.scale = 0;
        }
        try card.prepare(surface.output.scale);
        surface.setLayout(card.width, card.height, -4, 0);
        surface.redraw();
    }
    fn paint(self: *Service, buffer: native.Pixels) void {
        if (self.card) |*card| card.paint(buffer);
    }
    fn motion(self: *Service, surface: *native.Surface, x: f64, y: f64) void {
        const card = if (self.card) |*card| card else return;
        const target = card.hit(x, y);
        if (card.hover != target) {
            card.hover = target;
            surface.redraw();
        }
        self.hovered = true;
        self.loop.cancel(&self.timer);
    }
    fn button(self: *Service, surface: *native.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
        if (code != 272) return;
        const card = if (self.card) |*card| card else return;
        const target = card.hit(x, y);
        if (pressed) {
            card.pressed = target;
            surface.redraw();
            return;
        }
        const was_pressed = card.pressed;
        card.pressed = .none;
        surface.redraw();
        if (was_pressed != target) return;
        const id = card.notice.id;
        switch (target) {
            .close => self.close(id, 2),
            .card => activate(self, id, "default"),
            .expand => {
                card.toggle();
                self.layout() catch |err| std.log.err("notification expansion: {s}", .{@errorName(err)});
            },
            .action0, .action1, .action2 => {
                const index = @backingInt(target) - @backingInt(banner.Target.action0);
                if (card.action_keys[index]) |key| activate(self, id, key);
            },
            .none => {},
        }
    }
    fn find(self: *Service, id: u32) ?*Notice {
        for (self.notices.items) |notice| if (notice.id == id) return notice;
        return null;
    }
    fn changed(self: *Service) void {
        self.revision +%= 1;
        var i: usize = 0;
        while (i < self.listeners.items.len) {
            const listener = self.listeners.items[i];
            widgets.history_changed(listener);
            if (i < self.listeners.items.len and self.listeners.items[i] == listener) i += 1;
        }
    }
    pub fn clear(self: *Service) void {
        while (self.notices.items.len > 0) self.close(self.notices.items[0].id, 2);
    }
    pub fn setCalendarOpen(self: *Service, open: bool) void {
        self.calendar_open = open;
        if (open) {
            self.hide();
            for (self.notices.items) |notice| notice.pending = false;
        }
    }
    fn hide(self: *Service) void {
        self.loop.cancel(&self.timer);
        self.active = null;
        if (self.surface) |surface| surface.destroy();
        self.surface = null;
        if (self.card) |*card| card.deinit();
        self.card = null;
        self.hovered = false;
    }
    fn showNext(self: *Service) void {
        if (self.active != null or self.calendar_open) return;
        var next: ?*Notice = null;
        for (self.notices.items) |notice| {
            if (!notice.pending) continue;
            if (next == null or notice.critical) next = notice;
            if (notice.critical) break;
        }
        const notice = next orelse return;
        notice.pending = false;
        self.active = notice;
        self.present() catch |err| std.log.err("notification banner: {s}", .{@errorName(err)});
        if (!notice.critical) self.loop.after(&self.timer, 4000, self, expired);
    }
    fn close(self: *Service, id: u32, reason: u32) void {
        for (self.notices.items, 0..) |notice, i| if (notice.id == id) {
            if (self.active == notice) self.hide();
            if (notice.sender.len > 0) if (self.connection) |connection| connection.emitTo(notice.sender, path, name, "NotificationClosed", .{ id, reason }) catch {};
            _ = self.notices.orderedRemove(i);
            notice.destroy();
            self.changed();
            self.showNext();
            return;
        };
    }
    pub fn activate(self: *Service, id: u32, key: []const u8) void {
        const notice = self.find(id) orelse return;
        var exists = false;
        for (notice.actions) |action| if (std.mem.eql(u8, action.key, key)) {
            exists = true;
            break;
        };
        if (exists and notice.sender.len > 0) if (self.connection) |connection| connection.emitTo(notice.sender, path, name, "ActionInvoked", .{ id, @as([]const u8, key) }) catch {};
        if (!notice.resident) self.close(id, 2);
    }
    fn expired(self: *Service) void {
        if (self.hovered) return;
        const notice = self.active orelse return;
        if (notice.transient) self.close(notice.id, 1) else {
            self.hide();
            self.showNext();
        }
    }
    fn left(self: *Service, surface: *native.Surface) void {
        for (surface.client.seats.items) |seat| if (seat.pointer_focus == surface) return;
        if (self.card) |*card| {
            card.hover = .none;
            card.pressed = .none;
            surface.redraw();
        }
        self.resetHover();
    }
    fn resetHover(self: *Service) void {
        self.hovered = false;
        if (self.active) |notice| if (!notice.critical) {
            self.loop.after(&self.timer, 200, self, expired);
        };
    }
    fn cleanup(self: *Service) void {
        self.hide();
        if (self.client) |client| {
            client.unsubscribe(&self.output_listener);
            client.release();
        }
        for (self.notices.items) |notice| notice.destroy();
        self.notices.deinit(self.allocator);
        std.debug.assert(self.listeners.items.len == 0);
        self.listeners.deinit(self.allocator);
        if (self.connection) |connection| {
            if (self.registration != 0) connection.unregister(self.registration);
        }
        if (self.source) |source| dbus.release(source);
    }
    fn notify(self: *Service, sender: []const u8, args: NotifyArgs) !u32 {
        const allocator = self.allocator;
        const notice = try allocator.create(Notice);
        errdefer allocator.destroy(notice);
        const old_id = args[1];
        const hints = args[6];
        const info = if (hintString(hints, "desktop-entry")) |entry| found: {
            const id = try std.fmt.allocPrint(allocator, "{s}.desktop", .{entry});
            defer allocator.free(id);
            break :found @import("desktop-appinfo.zig").lookup(self.resources, id);
        } else null;
        const app = if (info) |found| try allocator.dupe(u8, found.name) else try clip(allocator, args[0], 150);
        errdefer allocator.free(app);
        const icon = if (info != null and info.?.icon != null) try allocator.dupe(u8, info.?.icon.?) else try clip(allocator, if (args[2].len == 0) "application-x-executable-symbolic" else args[2], 4096);
        errdefer allocator.free(icon);
        const title = try clip(allocator, args[3], 150);
        errdefer allocator.free(title);
        const body = try clip(allocator, args[4], 850);
        errdefer allocator.free(body);
        const owned_sender = try allocator.dupe(u8, sender);
        errdefer allocator.free(owned_sender);
        const requested = args[5][0..@min(args[5].len, 64)];
        const actions = try allocator.alloc(view.Action, requested.len / 2);
        var copied: usize = 0;
        errdefer {
            for (actions[0..copied]) |action| {
                allocator.free(action.key);
                allocator.free(action.label);
            }
            allocator.free(actions);
        }
        for (actions, 0..) |*action, i| {
            const key = try clip(allocator, requested[i * 2], 128);
            errdefer allocator.free(key);
            action.* = .{ .key = key, .label = try clip(allocator, requested[i * 2 + 1], 150) };
            copied += 1;
        }
        const image = imageHint(allocator, self.io, hints);
        errdefer if (image) |value| allocator.free(value.pixels);
        notice.* = .{
            .allocator = allocator,
            .id = 0,
            .app = app,
            .title = title,
            .body = body,
            .icon = icon,
            .sender = owned_sender,
            .actions = actions,
            .created = @divTrunc(std.Io.Clock.real.now(self.io).toMicroseconds(), 1000000),
            .image = image,
            .critical = if (hint(hints, "urgency")) |urgency| switch (urgency) {
                .byte => |value| value == 2,
                else => false,
            } else false,
            .transient = hintBool(hints, "transient"),
            .resident = hintBool(hints, "resident"),
        };
        if (self.find(old_id)) |old| if (std.mem.eql(u8, old.sender, sender)) {
            notice.id = old.id;
            const was_active = self.active == old;
            if (was_active) self.hide();
            for (self.notices.items) |*item| if (item.* == old) {
                item.* = notice;
                break;
            };
            old.destroy();
            if (self.calendar_open or (!notice.critical and !self.banners_enabled)) notice.pending = false;
            self.changed();
            self.showNext();
            return notice.id;
        };
        while (self.next_id == 0 or self.find(self.next_id) != null) self.next_id +%= 1;
        notice.id = self.next_id;
        self.next_id +%= 1;
        if (self.notices.items.len >= 100) self.close(self.notices.items[0].id, 1);
        try self.notices.append(self.allocator, notice);
        if (self.calendar_open or (!notice.critical and !self.banners_enabled)) notice.pending = false;
        if (notice.critical and self.active != null and !self.active.?.critical) self.hide();
        self.changed();
        self.showNext();
        return notice.id;
    }
};
const Hints = dbus.Dict([]const u8, dbus.Value);
const NotifyArgs = struct { []const u8, u32, []const u8, []const u8, []const u8, []const []const u8, Hints, i32 };
fn clip(allocator: std.mem.Allocator, text: []const u8, limit: usize) ![]const u8 {
    var end: usize = 0;
    var count: usize = 0;
    while (end < text.len and count < limit) : (count += 1) end += std.unicode.utf8ByteSequenceLength(text[end]) catch 1;
    const result = try allocator.dupe(u8, text[0..@min(end, text.len)]);
    for (result) |*ch| if (ch.* == '\n' or ch.* == '\r') {
        ch.* = ' ';
    };
    return result;
}
fn hint(hints: Hints, key: []const u8) ?dbus.Value {
    for (hints.entries) |entry| if (std.mem.eql(u8, entry.key, key)) return entry.value;
    return null;
}
fn hintBool(hints: Hints, key: []const u8) bool {
    return switch (hint(hints, key) orelse return false) {
        .boolean => |value| value,
        else => false,
    };
}
fn hintString(hints: Hints, key: []const u8) ?[]const u8 {
    return switch (hint(hints, key) orelse return null) {
        .string => |value| value,
        else => null,
    };
}
fn imageHint(allocator: std.mem.Allocator, io: std.Io, hints: Hints) ?Image {
    for ([_][]const u8{ "image-data", "image_data", "icon_data" }) |key| {
        const fields = switch (hint(hints, key) orelse continue) {
            .structure => |value| value,
            else => continue,
        };
        if (fields.len != 7) continue;
        const width = switch (fields[0]) {
            .int32 => |v| v,
            else => continue,
        };
        const height = switch (fields[1]) {
            .int32 => |v| v,
            else => continue,
        };
        const stride = switch (fields[2]) {
            .int32 => |v| v,
            else => continue,
        };
        const alpha = switch (fields[3]) {
            .boolean => |v| v,
            else => continue,
        };
        const bits = switch (fields[4]) {
            .int32 => |v| v,
            else => continue,
        };
        const channels = switch (fields[5]) {
            .int32 => |v| v,
            else => continue,
        };
        const bytes = switch (fields[6]) {
            .bytes => |v| v,
            else => continue,
        };
        if (width <= 0 or height <= 0 or width > 4096 or height > 4096 or bits != 8 or channels != @as(i32, if (alpha) 4 else 3) or stride < width * channels) return null;
        const row: usize = @intCast(width * channels);
        if (bytes.len < @as(usize, @intCast(stride)) * @as(usize, @intCast(height - 1)) + row) return null;
        const aligned = allocator.alignedAlloc(u8, .of(u32), bytes.len) catch return null;
        defer allocator.free(aligned);
        @memcpy(aligned, bytes);
        return @import("desktop-image.zig").normalize(allocator, .{ .pixels = aligned, .width = @intCast(width), .height = @intCast(height), .stride = @intCast(stride), .format = if (alpha) .rgba else .rgb }) catch null;
    }
    const value = hintString(hints, "image-path") orelse return null;
    const files = @import("desktop-paths.zig");
    const file = (if (std.mem.startsWith(u8, value, "file://")) files.pathFromUri(allocator, value) else allocator.dupe(u8, value) catch |err| oom(err)) orelse return null;
    defer allocator.free(file);
    if (std.fs.path.isAbsolute(file)) return @import("desktop-decode.zig").file(allocator, io, file, 48);
    return null;
}
fn method(self: *Service, message: *const dbus.Message) void {
    const connection = self.connection.?;
    const member = message.member orelse "";
    const sender = message.sender orelse "";
    const eq = std.mem.eql;
    if (eq(u8, member, "Notify")) {
        const args = message.read(NotifyArgs) catch return connection.replyError(message, "org.freedesktop.DBus.Error.InvalidArgs", "Invalid notification") catch {};
        defer dbus.free(message.allocator, args);
        const id = self.notify(sender, args) catch return connection.replyError(message, "org.freedesktop.DBus.Error.NoMemory", "Cannot create notification") catch {};
        connection.reply(message, .{id}) catch {};
    } else if (eq(u8, member, "GetCapabilities")) {
        const capabilities: []const []const u8 = &.{ "body", "body-markup", "actions", "icon-static", "persistence" };
        connection.reply(message, .{capabilities}) catch {};
    } else if (eq(u8, member, "GetServerInformation")) {
        connection.reply(message, .{ "Desktop Notifications", "dotfiles", "0.1", "1.2" }) catch {};
    } else if (eq(u8, member, "CloseNotification")) {
        const id = (message.read(struct { u32 }) catch return)[0];
        if (self.find(id)) |notice| if (eq(u8, notice.sender, sender)) self.close(id, 3);
        connection.reply(message, .{}) catch {};
    }
}

const Note = struct {
    app: []const u8,
    icon: []const u8,
    summary: []const u8,
    body: []const u8,
    urgency: u8 = 1,
};

pub fn send(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, note: Note) void {
    const Posted = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        loop: *mainloop.MainLoop,
        note: Note,
        fn run(self: *@This()) bool {
            defer {
                self.allocator.free(self.note.body);
                self.allocator.free(self.note.summary);
                self.allocator.free(self.note.icon);
                self.allocator.free(self.note.app);
                self.allocator.destroy(self);
            }
            if (self.loop.getShared(Service, Service.shared_key)) |service| {
                service.post(self.note);
                return false;
            }
            const source = dbus.acquire(self.allocator, self.io, self.environ, self.loop, .session) catch |err| {
                std.log.warn("notification: no session bus: {s}", .{@errorName(err)});
                return false;
            };
            defer dbus.release(source);
            const hints: Hints = .{ .entries = &.{.{ .key = "urgency", .value = .{ .byte = self.note.urgency } }} };
            const target: dbus.Connection.Call = .{ .destination = "org.freedesktop.Notifications", .path = "/org/freedesktop/Notifications", .interface = "org.freedesktop.Notifications", .member = "Notify" };
            source.connection.send(target, .{ self.note.app, @as(u32, 0), self.note.icon, self.note.summary, self.note.body, @as([]const []const u8, &.{}), hints, @as(i32, -1) }) catch |err| std.log.warn("notification: {s}", .{@errorName(err)});
            return false;
        }
    };
    const app = allocator.dupe(u8, note.app) catch |err| oom(err);
    const icon = allocator.dupe(u8, note.icon) catch {
        allocator.free(app);
        return;
    };
    const summary = allocator.dupe(u8, note.summary) catch {
        allocator.free(icon);
        allocator.free(app);
        return;
    };
    const body = allocator.dupe(u8, note.body) catch {
        allocator.free(summary);
        allocator.free(icon);
        allocator.free(app);
        return;
    };
    const posted = allocator.create(Posted) catch {
        allocator.free(body);
        allocator.free(summary);
        allocator.free(icon);
        allocator.free(app);
        return;
    };
    posted.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .note = .{ .app = app, .icon = icon, .summary = summary, .body = body, .urgency = note.urgency } };
    _ = loop.idle(posted, Posted.run);
}
