//! Shared, event-driven network state via systemd-networkd and iwd on the system bus.
const std = @import("std");
const mainloop = @import("desktop-loop");
const dbus = @import("dbus");
const dbus_loop = @import("desktop-dbus-loop.zig");

const iwd_name = "net.connman.iwd";
const iwd_root = "/";
const iwd_agent_manager_path = "/net/connman/iwd";
const iwd_agent_manager_iface = "net.connman.iwd.AgentManager";
const iwd_adapter_iface = "net.connman.iwd.Adapter";
const iwd_device_iface = "net.connman.iwd.Device";
const iwd_station_iface = "net.connman.iwd.Station";
const iwd_network_iface = "net.connman.iwd.Network";
const iwd_known_iface = "net.connman.iwd.KnownNetwork";
const iwd_agent_path = "/org/dotfiles/iwd/Agent";

const networkd_name = "org.freedesktop.network1";
const networkd_path = "/org/freedesktop/network1";
const networkd_manager_iface = "org.freedesktop.network1.Manager";
const networkd_link_iface = "org.freedesktop.network1.Link";

const agent_xml =
    \\<node><interface name="net.connman.iwd.Agent">
    \\<method name="Release"/>
    \\<method name="RequestPassphrase"><arg type="o" direction="in"/><arg type="s" direction="out"/></method>
    \\<method name="Cancel"><arg type="s" direction="in"/></method>
    \\</interface></node>
;

fn z(allocator: std.mem.Allocator, value: []const u8) []u8 {
    return allocator.dupe(u8, value) catch @panic("out of memory");
}

const Proxy = objects.Interface;
fn text(allocator: std.mem.Allocator, proxy: *const Proxy, key: []const u8) []u8 {
    return z(allocator, switch (proxy.property(key) orelse return z(allocator, "")) {
        .string, .object_path => |value| value,
        else => "",
    });
}
fn textSlice(proxy: *const Proxy, key: []const u8) []const u8 {
    return switch (proxy.property(key) orelse return "") {
        .string, .object_path => |value| value,
        else => "",
    };
}
fn boolean(proxy: *const Proxy, key: []const u8) bool {
    return switch (proxy.property(key) orelse return false) {
        .boolean => |value| value,
        else => false,
    };
}

pub fn rssiToStrength(rssi_dbm100: i16) u8 {
    const clamped: i32 = std.math.clamp(@as(i32, rssi_dbm100), -9000, -3000);
    return @intCast(@divTrunc(clamped + 9000, 60));
}

pub fn wifiIcon(strength: u8) []const u8 {
    return if (strength >= 80) "network-wireless-signal-excellent-symbolic" else if (strength >= 55) "network-wireless-signal-good-symbolic" else if (strength >= 30) "network-wireless-signal-ok-symbolic" else "network-wireless-signal-weak-symbolic";
}

pub const Security = enum {
    open,
    psk,
    enterprise,

    pub fn parse(kind: []const u8) Security {
        if (std.mem.eql(u8, kind, "open")) return .open;
        if (std.mem.eql(u8, kind, "8021x")) return .enterprise;
        return .psk;
    }
};

pub const AccessPoint = struct {
    path: []u8,
    ssid: []u8,
    title: []u8,
    strength: u8,
    security: Security,
    connected: bool,
    known: ?[]u8 = null,

    pub fn passwordRequired(self: AccessPoint) bool {
        return self.security != .open and self.known == null;
    }
};

pub const Device = struct {
    path: []u8,
    interface: []u8,
    is_wifi: bool,
    operational_state: []u8,
    connected: bool,
};

pub const Profile = struct {
    path: []u8,
    title: []u8,
    kind: []u8,
    active: bool,
};

pub const Indicator = struct {
    icon: []const u8,
    title: []const u8,
    strength: ?u8 = null,
};

pub const State = struct {
    available: bool = false,
    iwd_available: bool = false,
    networkd_available: bool = false,
    has_wifi: bool = false,
    wifi_enabled: bool = false,
    hardware_enabled: bool = true,
    devices: std.ArrayList(Device) = .empty,
    access_points: std.ArrayList(AccessPoint) = .empty,
    profiles: std.ArrayList(Profile) = .empty,

    fn clear(self: *State, allocator: std.mem.Allocator) void {
        for (self.devices.items) |d| {
            allocator.free(d.path);
            allocator.free(d.interface);
            allocator.free(d.operational_state);
        }
        for (self.access_points.items) |p| {
            allocator.free(p.path);
            allocator.free(p.ssid);
            allocator.free(p.title);
            if (p.known) |k| allocator.free(k);
        }
        for (self.profiles.items) |p| {
            allocator.free(p.path);
            allocator.free(p.title);
            allocator.free(p.kind);
        }
        self.devices.clearRetainingCapacity();
        self.access_points.clearRetainingCapacity();
        self.profiles.clearRetainingCapacity();
        self.available = false;
        self.iwd_available = false;
        self.networkd_available = false;
        self.has_wifi = false;
        self.wifi_enabled = false;
        self.hardware_enabled = true;
    }

    fn deinit(self: *State, allocator: std.mem.Allocator) void {
        self.clear(allocator);
        self.devices.deinit(allocator);
        self.access_points.deinit(allocator);
        self.profiles.deinit(allocator);
    }

    pub fn ap(self: *const State, path: []const u8) ?AccessPoint {
        for (self.access_points.items) |p| if (std.mem.eql(u8, p.path, path)) return p;
        return null;
    }

    pub fn profile(self: *const State, path: []const u8) ?Profile {
        for (self.profiles.items) |p| if (std.mem.eql(u8, p.path, path)) return p;
        return null;
    }

    pub fn indicator(self: *const State) Indicator {
        if (!self.available) return .{ .icon = "network-offline-symbolic", .title = "Network unavailable" };
        for (self.devices.items) |d| if (!d.is_wifi and d.connected) return .{ .icon = "network-wired-symbolic", .title = "Wired" };
        for (self.access_points.items) |p| if (p.connected) return .{ .icon = wifiIcon(p.strength), .title = p.title, .strength = p.strength };
        return .{
            .icon = "network-wireless-offline-symbolic",
            .title = if (self.has_wifi and !self.wifi_enabled) "Wi-Fi disabled" else "Network disconnected",
        };
    }
};

pub const Connect = struct {
    network_path: []const u8 = "",
    ssid: []const u8 = "",
    password: []const u8 = "",
    hidden: bool = false,
};

pub const Action = union(enum) {
    scan,
    wifi: bool,
    connect: Connect,
    disconnect,
    forget: []const u8,
};

pub const Result = union(enum) {
    success,
    failure: []const u8,
};

pub const Changed = *const fn (?*anyopaque, *Client) void;
pub const Done = *const fn (?*anyopaque, Result) void;

const OrderedEntry = struct { path: []u8, strength: u8 };
const LinkInfo = struct {
    path: []u8,
    interface: []u8,
    operational_state: []u8,
    connected: bool,
};
const LinkFetch = struct {
    service: *Service,
    path: []u8,
    interface: []u8,
    epoch: u64,
    serial: u32 = 0,
};

/// Clients on one loop share a Service, which the loop keeps under this key.
const shared_key = "desktop-network.service";
/// Services not yet freed, so lifetime tests can wait for teardown.
pub var live_services: usize = 0;

pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    bus: ?*dbus_loop.Source = null,
    iwd: ?*objects.Manager = null,
    networkd_watcher: ?*dbus.NameWatcher = null,
    networkd_sub: u32 = 0,
    networkd_owner: bool = false,
    list_links_serial: u32 = 0,
    ordered_serial: u32 = 0,
    ordered_networks: std.ArrayList(OrderedEntry) = .empty,
    links: std.ArrayList(LinkInfo) = .empty,
    link_fetches: std.ArrayList(*LinkFetch) = .empty,
    link_epoch: u64 = 0,
    state: State = .{},
    clients: std.ArrayList(*Client) = .empty,
    rebuild_idle: u32 = 0,
    operations: std.ArrayList(*Operation) = .empty,
    closing: bool = false,

    fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop) !*Service {
        const self = try allocator.create(Service);
        self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop };
        live_services += 1;
        errdefer self.destroy();
        if (dbus_loop.acquire(allocator, io, environ, loop, .system)) |bus| {
            self.bus = bus;
            self.iwd = objects.Manager.create(allocator, bus.connection, iwd_name, iwd_root, &iwdEvent, self) catch null;
            self.networkd_sub = bus.connection.subscribe(networkd_name, "org.freedesktop.DBus.Properties", "PropertiesChanged", null, &networkdPropsChanged, self) catch 0;
            self.networkd_watcher = dbus.NameWatcher.create(bus.connection, networkd_name, &networkdAppeared, &networkdVanished, self) catch null;
        } else |_| {}
        return self;
    }

    fn destroy(self: *Service) void {
        self.closing = true;
        if (self.rebuild_idle != 0) _ = self.loop.remove(self.rebuild_idle);
        self.cancelLinkFetches();
        if (self.bus) |bus| {
            if (self.list_links_serial != 0) bus.connection.cancel(self.list_links_serial);
            if (self.ordered_serial != 0) bus.connection.cancel(self.ordered_serial);
            if (self.networkd_watcher) |w| w.destroy();
            if (self.networkd_sub != 0) bus.connection.unsubscribe(self.networkd_sub);
            if (self.iwd) |mgr| mgr.destroy();
            dbus_loop.release(bus);
        }
        self.clearOrdered();
        self.ordered_networks.deinit(self.allocator);
        self.clearLinks();
        self.links.deinit(self.allocator);
        self.link_fetches.deinit(self.allocator);
        self.state.deinit(self.allocator);
        self.operations.deinit(self.allocator);
        self.clients.deinit(self.allocator);
        live_services -= 1;
        self.allocator.destroy(self);
    }

    fn release(self: *Service) void {
        if (self.clients.items.len == 0 and self.operations.items.len == 0) {
            self.loop.removeShared(shared_key);
            self.destroy();
        }
    }

    fn clearOrdered(self: *Service) void {
        for (self.ordered_networks.items) |entry| self.allocator.free(entry.path);
        self.ordered_networks.clearRetainingCapacity();
    }

    fn clearLinks(self: *Service) void {
        for (self.links.items) |link| {
            self.allocator.free(link.path);
            self.allocator.free(link.interface);
            self.allocator.free(link.operational_state);
        }
        self.links.clearRetainingCapacity();
    }

    fn cancelLinkFetches(self: *Service) void {
        if (self.bus) |bus| {
            for (self.link_fetches.items) |f| {
                if (f.serial != 0) bus.connection.cancel(f.serial);
                self.allocator.free(f.path);
                self.allocator.free(f.interface);
                self.allocator.destroy(f);
            }
        } else {
            for (self.link_fetches.items) |f| {
                self.allocator.free(f.path);
                self.allocator.free(f.interface);
                self.allocator.destroy(f);
            }
        }
        self.link_fetches.clearRetainingCapacity();
    }

    fn stationPath(self: *const Service) ?[]const u8 {
        const mgr = self.iwd orelse return null;
        if (mgr.owner == null) return null;
        for (mgr.objects.items) |obj| if (obj.interface(iwd_station_iface) != null) return obj.path;
        return null;
    }

    fn adapterPath(self: *const Service) ?[]const u8 {
        const mgr = self.iwd orelse return null;
        if (mgr.owner == null) return null;
        for (mgr.objects.items) |obj| if (obj.interface(iwd_adapter_iface) != null) return obj.path;
        return null;
    }

    fn iwdEvent(ptr: ?*anyopaque, event: objects.Event) void {
        const self: *Service = @ptrCast(@alignCast(ptr));
        if (self.closing) return;
        if (event == .owner) self.clearOrdered();
        self.fetchOrderedNetworks();
        self.scheduleRebuild();
    }

    fn fetchOrderedNetworks(self: *Service) void {
        const bus = self.bus orelse return;
        const station = self.stationPath() orelse return;
        if (self.ordered_serial != 0) {
            bus.connection.cancel(self.ordered_serial);
            self.ordered_serial = 0;
        }
        self.ordered_serial = bus.connection.call(.{
            .destination = iwd_name,
            .path = station,
            .interface = iwd_station_iface,
            .member = "GetOrderedNetworks",
        }, .{}, 10_000, &orderedReply, self) catch 0;
    }

    fn orderedReply(ptr: ?*anyopaque, reply: dbus.Reply) void {
        const self: *Service = @ptrCast(@alignCast(ptr));
        self.ordered_serial = 0;
        if (self.closing) return;
        const message = switch (reply) {
            .ok => |m| m,
            .failed => return,
        };
        const Entry = struct { dbus.ObjectPath, i16 };
        const parsed = message.read(struct { []const Entry }) catch return;
        self.clearOrdered();
        for (parsed[0]) |entry| {
            self.ordered_networks.append(self.allocator, .{
                .path = z(self.allocator, entry[0].value),
                .strength = rssiToStrength(entry[1]),
            }) catch @panic("out of memory");
        }
        self.scheduleRebuild();
    }

    fn networkdAppeared(ptr: ?*anyopaque, _: []const u8) void {
        const self: *Service = @ptrCast(@alignCast(ptr));
        if (self.closing) return;
        self.networkd_owner = true;
        self.fetchLinks();
        self.scheduleRebuild();
    }

    fn networkdVanished(ptr: ?*anyopaque) void {
        const self: *Service = @ptrCast(@alignCast(ptr));
        if (self.closing) return;
        self.networkd_owner = false;
        self.link_epoch += 1;
        self.cancelLinkFetches();
        self.clearLinks();
        self.scheduleRebuild();
    }

    fn networkdPropsChanged(ptr: ?*anyopaque, _: *const dbus.Message) void {
        const self: *Service = @ptrCast(@alignCast(ptr));
        if (self.closing or !self.networkd_owner) return;
        self.fetchLinks();
    }

    fn fetchLinks(self: *Service) void {
        const bus = self.bus orelse return;
        if (!self.networkd_owner) return;
        if (self.list_links_serial != 0) {
            bus.connection.cancel(self.list_links_serial);
            self.list_links_serial = 0;
        }
        self.list_links_serial = bus.connection.call(.{
            .destination = networkd_name,
            .path = networkd_path,
            .interface = networkd_manager_iface,
            .member = "ListLinks",
        }, .{}, 10_000, &linksReply, self) catch 0;
    }

    fn linksReply(ptr: ?*anyopaque, reply: dbus.Reply) void {
        const self: *Service = @ptrCast(@alignCast(ptr));
        self.list_links_serial = 0;
        if (self.closing) return;
        const message = switch (reply) {
            .ok => |m| m,
            .failed => return,
        };
        const Entry = struct { i32, []const u8, dbus.ObjectPath };
        const parsed = message.read(struct { []const Entry }) catch return;
        self.link_epoch += 1;
        self.cancelLinkFetches();
        self.clearLinks();
        const bus = self.bus orelse return;
        for (parsed[0]) |entry| {
            const iface_name = entry[1];
            if (std.mem.eql(u8, iface_name, "lo")) continue;
            const fetch = self.allocator.create(LinkFetch) catch @panic("out of memory");
            fetch.* = .{
                .service = self,
                .path = z(self.allocator, entry[2].value),
                .interface = z(self.allocator, iface_name),
                .epoch = self.link_epoch,
            };
            self.link_fetches.append(self.allocator, fetch) catch @panic("out of memory");
            fetch.serial = bus.connection.call(.{
                .destination = networkd_name,
                .path = fetch.path,
                .interface = "org.freedesktop.DBus.Properties",
                .member = "GetAll",
            }, .{networkd_link_iface}, 10_000, &linkPropsReply, fetch) catch 0;
        }
        self.scheduleRebuild();
    }

    fn linkPropsReply(ptr: ?*anyopaque, reply: dbus.Reply) void {
        const fetch: *LinkFetch = @ptrCast(@alignCast(ptr));
        const self = fetch.service;
        fetch.serial = 0;
        for (self.link_fetches.items, 0..) |item, i| if (item == fetch) {
            _ = self.link_fetches.orderedRemove(i);
            break;
        };
        defer {
            self.allocator.free(fetch.path);
            self.allocator.free(fetch.interface);
            self.allocator.destroy(fetch);
        }
        if (self.closing or fetch.epoch != self.link_epoch) return;
        const message = switch (reply) {
            .ok => |m| m,
            .failed => return,
        };
        const Props = dbus.Dict([]const u8, dbus.Value);
        const parsed = message.read(struct { Props }) catch return;
        var op_state: []const u8 = "off";
        var admin_state: []const u8 = "";
        for (parsed[0].entries) |entry| {
            if (std.mem.eql(u8, entry.key, "OperationalState")) {
                if (entry.value == .string) op_state = entry.value.string;
            } else if (std.mem.eql(u8, entry.key, "AdministrativeState")) {
                if (entry.value == .string) admin_state = entry.value.string;
            }
        }
        // Skip unmanaged virtual/tunnel links (e.g. tailscale0, lo) so they are
        // not mistaken for connected wired interfaces.
        if (std.mem.eql(u8, admin_state, "unmanaged")) return;
        const connected = std.mem.eql(u8, op_state, "routable") or std.mem.eql(u8, op_state, "degraded");
        self.links.append(self.allocator, .{
            .path = z(self.allocator, fetch.path),
            .interface = z(self.allocator, fetch.interface),
            .operational_state = z(self.allocator, op_state),
            .connected = connected,
        }) catch @panic("out of memory");
        self.scheduleRebuild();
    }

    fn scheduleRebuild(self: *Service) void {
        if (self.closing or self.rebuild_idle != 0) return;
        self.rebuild_idle = self.loop.idle(self, runRebuild);
    }

    fn runRebuild(self: *Service) bool {
        self.rebuild_idle = 0;
        if (!self.closing) self.rebuild();
        return false;
    }

    fn strengthFor(self: *const Service, path: []const u8) u8 {
        for (self.ordered_networks.items) |entry| if (std.mem.eql(u8, entry.path, path)) return entry.strength;
        return 0;
    }

    fn isIwdInterface(self: *const Service, iface_name: []const u8) bool {
        const mgr = self.iwd orelse return false;
        if (mgr.owner == null) return false;
        for (mgr.objects.items) |obj| {
            if (obj.interface(iwd_device_iface)) |dev| {
                if (std.mem.eql(u8, textSlice(dev, "Name"), iface_name)) return true;
            }
        }
        return false;
    }

    fn rebuild(self: *Service) void {
        const allocator = self.allocator;
        self.state.clear(allocator);
        const iwd_up = if (self.iwd) |mgr| mgr.owner != null else false;
        self.state.iwd_available = iwd_up;
        self.state.networkd_available = self.networkd_owner;
        self.state.available = iwd_up or self.networkd_owner;

        var connected_known: []const u8 = "";
        if (iwd_up) {
            const mgr = self.iwd.?;
            var adapter_powered = false;
            var device_powered = false;
            for (mgr.objects.items) |obj| {
                if (obj.interface(iwd_adapter_iface)) |ad| {
                    if (boolean(ad, "Powered")) adapter_powered = true;
                }
                if (obj.interface(iwd_device_iface)) |dev| {
                    self.state.has_wifi = true;
                    if (boolean(dev, "Powered")) device_powered = true;
                }
            }
            self.state.wifi_enabled = self.state.has_wifi and adapter_powered and device_powered;
            self.state.hardware_enabled = self.state.has_wifi;

            for (mgr.objects.items) |obj| {
                const net = obj.interface(iwd_network_iface) orelse continue;
                const ssid_str = textSlice(net, "Name");
                const connected = boolean(net, "Connected");
                const known_str = textSlice(net, "KnownNetwork");
                if (connected and known_str.len > 0) connected_known = known_str;
                self.state.access_points.append(allocator, .{
                    .path = z(allocator, obj.path),
                    .ssid = allocator.dupe(u8, ssid_str) catch @panic("out of memory"),
                    .title = z(allocator, ssid_str),
                    .strength = self.strengthFor(obj.path),
                    .security = Security.parse(textSlice(net, "Type")),
                    .connected = connected,
                    .known = if (known_str.len > 0) z(allocator, known_str) else null,
                }) catch @panic("out of memory");
            }

            // Sort APs: connected first, then strongest signal, then alphabetical.
            std.mem.sort(AccessPoint, self.state.access_points.items, {}, struct {
                fn less(_: void, lhs: AccessPoint, rhs: AccessPoint) bool {
                    if (lhs.connected != rhs.connected) return lhs.connected;
                    if (lhs.strength != rhs.strength) return lhs.strength > rhs.strength;
                    return std.ascii.lessThanIgnoreCase(lhs.title, rhs.title);
                }
            }.less);

            for (mgr.objects.items) |obj| {
                const known = obj.interface(iwd_known_iface) orelse continue;
                self.state.profiles.append(allocator, .{
                    .path = z(allocator, obj.path),
                    .title = text(allocator, known, "Name"),
                    .kind = text(allocator, known, "Type"),
                    .active = connected_known.len > 0 and std.mem.eql(u8, connected_known, obj.path),
                }) catch @panic("out of memory");
            }
        }

        for (self.links.items) |link| {
            self.state.devices.append(allocator, .{
                .path = z(allocator, link.path),
                .interface = z(allocator, link.interface),
                .is_wifi = self.isIwdInterface(link.interface),
                .operational_state = z(allocator, link.operational_state),
                .connected = link.connected,
            }) catch @panic("out of memory");
        }

        var i: usize = 0;
        while (i < self.clients.items.len) {
            const client = self.clients.items[i];
            if (client.changed) |cb| cb(client.data, client);
            if (i < self.clients.items.len and self.clients.items[i] == client) i += 1;
        }
    }

    pub fn refresh(self: *Service) void {
        self.fetchOrderedNetworks();
        self.fetchLinks();
    }
};

const Operation = struct {
    service: *Service,
    allocator: std.mem.Allocator,
    connection: ?*dbus_loop.Source = null,
    introspection: ?dbus.Introspection = null,
    agent_reg: u32 = 0,
    agent_registered: bool = false,
    passphrase: ?[]u8 = null,
    passphrase_sent: bool = false,
    target_path: ?[]u8 = null,
    hidden_ssid: ?[]u8 = null,
    serial: u32 = 0,
    callback: ?Done = null,
    data: ?*anyopaque = null,
    done: bool = false,

    fn start(service: *Service, action: Action, callback: ?Done, data: ?*anyopaque) void {
        const allocator = service.allocator;
        if (!service.state.iwd_available) {
            if (callback) |cb| cb(data, .{ .failure = "iwd unavailable" });
            return;
        }
        const op = allocator.create(Operation) catch {
            if (callback) |cb| cb(data, .{ .failure = "Out of memory" });
            return;
        };
        op.* = .{ .service = service, .allocator = allocator, .callback = callback, .data = data };
        service.operations.append(allocator, op) catch {
            allocator.destroy(op);
            if (callback) |cb| cb(data, .{ .failure = "Out of memory" });
            return;
        };
        op.connection = dbus_loop.acquire(allocator, service.io, service.environ, service.loop, .system) catch {
            op.finish(.{ .failure = "System bus unavailable" });
            return;
        };
        const conn = op.connection.?.connection;
        switch (action) {
            .scan => {
                const station = service.stationPath() orelse return op.finish(.{ .failure = "No Wi-Fi adapter" });
                op.serial = conn.call(.{ .destination = iwd_name, .path = station, .interface = iwd_station_iface, .member = "Scan" }, .{}, 30_000, &simpleReply, op) catch return op.finish(.{ .failure = "Scan failed" });
            },
            .wifi => |enabled| {
                const adapter = service.adapterPath() orelse return op.finish(.{ .failure = "No Wi-Fi adapter" });
                op.serial = conn.call(.{ .destination = iwd_name, .path = adapter, .interface = "org.freedesktop.DBus.Properties", .member = "Set" }, .{ iwd_adapter_iface, "Powered", dbus.Value{ .boolean = enabled } }, 15_000, &simpleReply, op) catch return op.finish(.{ .failure = "Toggle Wi-Fi failed" });
            },
            .disconnect => {
                const station = service.stationPath() orelse return op.finish(.{ .failure = "No Wi-Fi adapter" });
                op.serial = conn.call(.{ .destination = iwd_name, .path = station, .interface = iwd_station_iface, .member = "Disconnect" }, .{}, 15_000, &simpleReply, op) catch return op.finish(.{ .failure = "Disconnect failed" });
            },
            .forget => |path| {
                op.serial = conn.call(.{ .destination = iwd_name, .path = path, .interface = iwd_known_iface, .member = "Forget" }, .{}, 15_000, &simpleReply, op) catch return op.finish(.{ .failure = "Forget failed" });
            },
            .connect => |req| {
                if (req.hidden) {
                    if (req.ssid.len == 0) return op.finish(.{ .failure = "Network name required" });
                    op.hidden_ssid = z(allocator, req.ssid);
                } else {
                    if (req.network_path.len == 0) return op.finish(.{ .failure = "Network not found" });
                    op.target_path = z(allocator, req.network_path);
                }
                if (req.password.len > 0) {
                    op.passphrase = allocator.dupe(u8, req.password) catch return op.finish(.{ .failure = "Out of memory" });
                    op.introspection = dbus.Introspection.parse(allocator, agent_xml) catch return op.finish(.{ .failure = "Agent setup failed" });
                    op.agent_reg = conn.exportObject(iwd_agent_path, &op.introspection.?.interfaces[0], &agentMethod, null, op) catch return op.finish(.{ .failure = "Agent export failed" });
                    op.serial = conn.call(.{ .destination = iwd_name, .path = iwd_agent_manager_path, .interface = iwd_agent_manager_iface, .member = "RegisterAgent" }, .{dbus.ObjectPath{ .value = iwd_agent_path }}, 15_000, &agentRegistered, op) catch return op.finish(.{ .failure = "RegisterAgent failed" });
                } else {
                    op.sendConnect();
                }
            },
        }
    }

    fn agentRegistered(ptr: ?*anyopaque, reply: dbus.Reply) void {
        const self: *Operation = @ptrCast(@alignCast(ptr));
        self.serial = 0;
        if (self.done) return;
        switch (reply) {
            .ok => {
                self.agent_registered = true;
                self.sendConnect();
            },
            .failed => |e| self.fail(e.text),
        }
    }

    fn sendConnect(self: *Operation) void {
        const conn = self.connection.?.connection;
        if (self.hidden_ssid) |ssid| {
            const station = self.service.stationPath() orelse return self.finish(.{ .failure = "No Wi-Fi adapter" });
            self.serial = conn.call(.{ .destination = iwd_name, .path = station, .interface = iwd_station_iface, .member = "ConnectHiddenNetwork" }, .{@as([]const u8, ssid)}, 60_000, &simpleReply, self) catch return self.finish(.{ .failure = "Connect failed" });
        } else if (self.target_path) |path| {
            self.serial = conn.call(.{ .destination = iwd_name, .path = path, .interface = iwd_network_iface, .member = "Connect" }, .{}, 60_000, &simpleReply, self) catch return self.finish(.{ .failure = "Connect failed" });
        } else {
            self.finish(.{ .failure = "Network not found" });
        }
    }

    fn agentMethod(ptr: ?*anyopaque, message: *const dbus.Message) void {
        const self: *Operation = @ptrCast(@alignCast(ptr));
        const conn = (self.connection orelse return).connection;
        const member = message.member orelse "";
        if (std.mem.eql(u8, member, "RequestPassphrase")) {
            if (self.passphrase_sent or self.passphrase == null) {
                conn.replyError(message, "net.connman.iwd.Agent.Error.Canceled", "No passphrase") catch {};
                return;
            }
            self.passphrase_sent = true;
            const pw = self.passphrase.?;
            conn.reply(message, .{@as([]const u8, pw)}) catch {};
            std.crypto.secureZero(u8, pw);
            self.allocator.free(pw);
            self.passphrase = null;
        } else {
            conn.reply(message, .{}) catch {};
        }
    }

    fn simpleReply(ptr: ?*anyopaque, reply: dbus.Reply) void {
        const self: *Operation = @ptrCast(@alignCast(ptr));
        self.serial = 0;
        if (self.done) return;
        switch (reply) {
            .ok => self.finish(.success),
            .failed => |e| self.fail(e.text),
        }
    }

    fn fail(self: *Operation, text_msg: []const u8) void {
        const allocator = self.allocator;
        const copy = allocator.dupe(u8, text_msg) catch {
            self.finish(.{ .failure = "Operation failed" });
            return;
        };
        defer allocator.free(copy);
        self.finish(.{ .failure = copy });
    }

    fn finish(self: *Operation, result: Result) void {
        if (self.done) return;
        self.done = true;
        if (self.connection) |bus| {
            if (self.serial != 0) bus.connection.cancel(self.serial);
            if (self.agent_registered) {
                bus.connection.send(.{ .destination = iwd_name, .path = iwd_agent_manager_path, .interface = iwd_agent_manager_iface, .member = "UnregisterAgent" }, .{dbus.ObjectPath{ .value = iwd_agent_path }}) catch {};
            }
            if (self.agent_reg != 0) bus.connection.unregister(self.agent_reg);
            dbus_loop.release(bus);
        }
        if (self.introspection) |*i| i.deinit();
        if (self.passphrase) |pw| {
            std.crypto.secureZero(u8, pw);
            self.allocator.free(pw);
        }
        if (self.target_path) |p| self.allocator.free(p);
        if (self.hidden_ssid) |s| self.allocator.free(s);
        const cb = self.callback;
        const data = self.data;
        const service = self.service;
        for (service.operations.items, 0..) |op, i| if (op == self) {
            _ = service.operations.swapRemove(i);
            break;
        };
        self.allocator.destroy(self);
        if (cb) |f| f(data, result);
        service.release();
    }
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    service: *Service,
    changed: ?Changed,
    data: ?*anyopaque,

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, changed: ?Changed, data: ?*anyopaque) !*Client {
        const service: *Service = loop.getShared(Service, shared_key) orelse blk: {
            const created = try Service.create(allocator, io, environ, loop);
            errdefer created.destroy();
            try loop.setShared(shared_key, created);
            break :blk created;
        };
        const self = try allocator.create(Client);
        self.* = .{ .allocator = allocator, .service = service, .changed = changed, .data = data };
        try service.clients.append(service.allocator, self);
        return self;
    }

    pub fn destroy(self: *Client) void {
        const service = self.service;
        for (service.clients.items, 0..) |entry, i| if (entry == self) {
            _ = service.clients.orderedRemove(i);
            break;
        };
        self.allocator.destroy(self);
        service.release();
    }

    pub fn state(self: *const Client) *const State {
        return &self.service.state;
    }

    pub fn refresh(self: *Client) void {
        self.service.refresh();
    }

    pub fn perform(self: *Client, action: Action, callback: ?Done, data: ?*anyopaque) void {
        Operation.start(self.service, action, callback, data);
    }

    pub fn cancel(self: *Client, data: ?*anyopaque) void {
        var i = self.service.operations.items.len;
        while (i > 0) {
            i -= 1;
            const op = self.service.operations.items[i];
            if (op.data == data) op.finish(.{ .failure = "Cancelled" });
        }
    }
};

test "rssiToStrength and wifiIcon map dBm*100 into signal icons" {
    try std.testing.expectEqual(@as(u8, 0), rssiToStrength(-9500));
    try std.testing.expectEqual(@as(u8, 0), rssiToStrength(-9000));
    try std.testing.expectEqual(@as(u8, 50), rssiToStrength(-6000));
    try std.testing.expectEqual(@as(u8, 100), rssiToStrength(-3000));
    try std.testing.expectEqual(@as(u8, 100), rssiToStrength(-2000));
    try std.testing.expectEqualStrings("network-wireless-signal-excellent-symbolic", wifiIcon(85));
    try std.testing.expectEqualStrings("network-wireless-signal-good-symbolic", wifiIcon(60));
    try std.testing.expectEqualStrings("network-wireless-signal-ok-symbolic", wifiIcon(35));
    try std.testing.expectEqualStrings("network-wireless-signal-weak-symbolic", wifiIcon(10));
}

test "State.indicator prefers wired, then connected Wi-Fi, then offline status" {
    var state: State = .{};
    defer state.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Network unavailable", state.indicator().title);
    state.available = true;
    state.has_wifi = true;
    state.wifi_enabled = false;
    try std.testing.expectEqualStrings("Wi-Fi disabled", state.indicator().title);
    state.wifi_enabled = true;
    try std.testing.expectEqualStrings("Network disconnected", state.indicator().title);
}

// A client for `org.freedesktop.DBus.ObjectManager`, like GDBusObjectManagerClient:
// it follows the service's owner, mirrors its objects and their properties, and
// reports changes.
const objects = struct {
    pub const Event = enum {
        /// The service gained or lost its owner; all objects were dropped.
        owner,
        /// Objects or interfaces were added or removed.
        objects,
        properties,
    };
    pub const Handler = *const fn (context: ?*anyopaque, event: Event) void;

    pub const Interface = struct {
        name: []u8,
        /// Deep copies owned by the manager; replaced whole when properties change.
        properties: []const Values.Entry = &.{},

        pub fn property(self: *const Interface, key: []const u8) ?dbus.Value {
            for (self.properties) |entry| if (std.mem.eql(u8, entry.key, key)) return entry.value;
            return null;
        }
    };
    pub const Object = struct {
        path: []u8,
        interfaces: std.ArrayList(Interface) = .empty,

        pub fn interface(self: *Object, name: []const u8) ?*Interface {
            for (self.interfaces.items) |*item| if (std.mem.eql(u8, item.name, name)) return item;
            return null;
        }
    };

    const Values = dbus.Properties;
    const Interfaces = dbus.Dict([]const u8, Values);
    const Managed = dbus.Dict(dbus.ObjectPath, Interfaces);

    pub const Manager = struct {
        allocator: std.mem.Allocator,
        connection: *dbus.Connection,
        name: []u8,
        root: []u8,
        handler: Handler,
        context: ?*anyopaque,
        watcher: ?*dbus.NameWatcher = null,
        owner: ?[]u8 = null,
        objects: std.ArrayList(*Object) = .empty,
        subscriptions: std.ArrayList(u32) = .empty,
        /// The pending GetManagedObjects call.
        serial: u32 = 0,

        pub fn create(allocator: std.mem.Allocator, connection: *dbus.Connection, name: []const u8, root: []const u8, handler: Handler, context: ?*anyopaque) !*Manager {
            const self = try allocator.create(Manager);
            self.* = .{ .allocator = allocator, .connection = connection, .name = &.{}, .root = &.{}, .handler = handler, .context = context };
            errdefer self.destroy();
            self.name = try allocator.dupe(u8, name);
            self.root = try allocator.dupe(u8, root);
            const manager = "org.freedesktop.DBus.ObjectManager";
            try self.subscriptions.append(allocator, try connection.subscribe(name, manager, "InterfacesAdded", root, &added, self));
            try self.subscriptions.append(allocator, try connection.subscribe(name, manager, "InterfacesRemoved", root, &removed, self));
            try self.subscriptions.append(allocator, try connection.subscribe(name, "org.freedesktop.DBus.Properties", "PropertiesChanged", null, &changed, self));
            self.watcher = try dbus.NameWatcher.create(connection, name, &appeared, &vanished, self);
            return self;
        }
        pub fn destroy(self: *Manager) void {
            if (self.watcher) |watcher| watcher.destroy();
            if (self.serial != 0) self.connection.cancel(self.serial);
            for (self.subscriptions.items) |id| self.connection.unsubscribe(id);
            self.subscriptions.deinit(self.allocator);
            self.clear();
            self.objects.deinit(self.allocator);
            if (self.owner) |owner| self.allocator.free(owner);
            self.allocator.free(self.root);
            self.allocator.free(self.name);
            self.allocator.destroy(self);
        }
        pub fn object(self: *Manager, path: []const u8) ?*Object {
            for (self.objects.items) |item| if (std.mem.eql(u8, item.path, path)) return item;
            return null;
        }
        pub fn interface(self: *Manager, path: []const u8, name: []const u8) ?*Interface {
            return (self.object(path) orelse return null).interface(name);
        }

        fn clear(self: *Manager) void {
            for (self.objects.items) |item| self.freeObject(item);
            self.objects.clearRetainingCapacity();
        }
        fn freeObject(self: *Manager, item: *Object) void {
            for (item.interfaces.items) |entry| self.freeInterface(entry);
            item.interfaces.deinit(self.allocator);
            self.allocator.free(item.path);
            self.allocator.destroy(item);
        }
        fn freeInterface(self: *Manager, entry: Interface) void {
            dbus.freeProperties(self.allocator, .{ .entries = entry.properties });
            self.allocator.free(entry.name);
        }

        fn appeared(context: ?*anyopaque, owner: []const u8) void {
            const self: *Manager = @ptrCast(@alignCast(context));
            self.reset();
            self.owner = self.allocator.dupe(u8, owner) catch null;
            self.serial = self.connection.call(.{ .destination = self.name, .path = self.root, .interface = "org.freedesktop.DBus.ObjectManager", .member = "GetManagedObjects" }, .{}, 25000, &listed, self) catch 0;
            self.handler(self.context, .owner);
        }
        fn vanished(context: ?*anyopaque) void {
            const self: *Manager = @ptrCast(@alignCast(context));
            self.reset();
            self.handler(self.context, .owner);
        }
        fn reset(self: *Manager) void {
            if (self.serial != 0) self.connection.cancel(self.serial);
            self.serial = 0;
            self.clear();
            if (self.owner) |owner| self.allocator.free(owner);
            self.owner = null;
        }
        fn listed(context: ?*anyopaque, reply: dbus.Reply) void {
            const self: *Manager = @ptrCast(@alignCast(context));
            self.serial = 0;
            const message = switch (reply) {
                .ok => |message| message,
                .failed => |failure| return std.log.warn("objects: {s} GetManagedObjects failed: {s}", .{ self.name, failure.text }),
            };
            const managed = (message.read(struct { Managed }) catch return)[0];
            for (managed.entries) |entry| self.add(entry.key.value, entry.value) catch {};
            self.handler(self.context, .objects);
        }
        fn added(context: ?*anyopaque, message: *const dbus.Message) void {
            const self: *Manager = @ptrCast(@alignCast(context));
            if (self.owner == null) return;
            const args = message.read(struct { dbus.ObjectPath, Interfaces }) catch return;
            self.add(args[0].value, args[1]) catch {};
            self.handler(self.context, .objects);
        }
        fn add(self: *Manager, path: []const u8, interfaces: Interfaces) !void {
            const item = self.object(path) orelse blk: {
                const created = try self.allocator.create(Object);
                errdefer self.allocator.destroy(created);
                created.* = .{ .path = try self.allocator.dupe(u8, path) };
                errdefer self.allocator.free(created.path);
                try self.objects.append(self.allocator, created);
                break :blk created;
            };
            for (interfaces.entries) |entry| {
                // Message storage is short-lived, so properties are deep-copied.
                const fresh = try dbus.cloneProperties(self.allocator, entry.value);
                errdefer dbus.freeProperties(self.allocator, fresh);
                if (item.interface(entry.key)) |existing| {
                    self.replace(existing, fresh);
                    continue;
                }
                const name = try self.allocator.dupe(u8, entry.key);
                errdefer self.allocator.free(name);
                try item.interfaces.append(self.allocator, .{ .name = name, .properties = fresh.entries });
            }
        }
        fn replace(self: *Manager, entry: *Interface, properties: Values) void {
            dbus.freeProperties(self.allocator, .{ .entries = entry.properties });
            entry.properties = properties.entries;
        }
        fn removed(context: ?*anyopaque, message: *const dbus.Message) void {
            const self: *Manager = @ptrCast(@alignCast(context));
            const args = message.read(struct { dbus.ObjectPath, []const []const u8 }) catch return;
            const item = self.object(args[0].value) orelse return;
            for (args[1]) |name| {
                for (item.interfaces.items, 0..) |entry, i| if (std.mem.eql(u8, entry.name, name)) {
                    self.freeInterface(entry);
                    _ = item.interfaces.orderedRemove(i);
                    break;
                };
            }
            if (item.interfaces.items.len == 0) {
                for (self.objects.items, 0..) |other, i| if (other == item) {
                    _ = self.objects.orderedRemove(i);
                    break;
                };
                self.freeObject(item);
            }
            self.handler(self.context, .objects);
        }
        fn changed(context: ?*anyopaque, message: *const dbus.Message) void {
            const self: *Manager = @ptrCast(@alignCast(context));
            const args = message.read(struct { []const u8, Values, []const []const u8 }) catch return;
            const entry = self.interface(message.path orelse return, args[0]) orelse return;
            const old = Values{ .entries = entry.properties };
            // Borrows from the old properties and the message until copied below.
            var merged: std.ArrayList(Values.Entry) = .empty;
            defer merged.deinit(self.allocator);
            for (old.entries) |value| {
                const replaced = for (args[1].entries) |update| {
                    if (std.mem.eql(u8, update.key, value.key)) break true;
                } else for (args[2]) |key| {
                    if (std.mem.eql(u8, key, value.key)) break true;
                } else false;
                if (!replaced) merged.append(self.allocator, value) catch return;
            }
            merged.appendSlice(self.allocator, args[1].entries) catch return;
            const fresh = dbus.cloneProperties(self.allocator, .{ .entries = merged.items }) catch return;
            self.replace(entry, fresh);
            self.handler(self.context, .properties);
        }
    };
};
