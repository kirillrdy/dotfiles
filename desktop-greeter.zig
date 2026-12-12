//! The GDM-like greeter: layer surfaces on every output over the shared Wayland client.
//! Runs unprivileged inside an embedded compositor; sends auth/power requests to desktop-dm.
const std = @import("std");
const fdio = @import("desktop-fd");
const user_db = @import("desktop-users.zig");
const linux = std.os.linux;
const mainloop = @import("desktop-loop");
const view = @import("desktop-greeter-view.zig");
const Resources = @import("desktop-resources.zig").Resources;
const login = @import("desktop-login-ui.zig");
const native = @import("desktop-surface.zig");

const SecretBuffer = login.SecretBuffer;

pub const Op = enum(u8) { auth = 1, power = 2 };
pub const Reply = enum(u8) { ok = 0, failed = 1 };

const DiscoveredUser = struct {
    username: []u8,
    display_name: []u8,
    avatar_path: ?[]u8 = null,
};

fn isLoginShell(shell: []const u8) bool {
    if (shell.len == 0) return false;
    if (std.mem.endsWith(u8, shell, "/nologin") or std.mem.endsWith(u8, shell, "/false")) return false;
    return true;
}

fn discoverUsers(allocator: std.mem.Allocator, io: std.Io) ![]DiscoveredUser {
    var list: std.ArrayList(DiscoveredUser) = .empty;
    errdefer {
        for (list.items) |entry| {
            allocator.free(entry.username);
            allocator.free(entry.display_name);
            if (entry.avatar_path) |p| allocator.free(p);
        }
        list.deinit(allocator);
    }
    var accounts = user_db.iterate(io) catch return list.toOwnedSlice(allocator);
    defer accounts.close();
    while (accounts.next()) |pw| {
        const uid = pw.uid;
        if (uid < 1000 or uid >= 65534) continue;
        const name = pw.name();
        const shell = pw.shell();
        if (!isLoginShell(shell)) continue;
        const gecos = pw.fullName();
        const display = if (gecos.len > 0 and std.unicode.utf8ValidateSlice(gecos)) gecos else name;
        const accounts_icon = try std.fmt.allocPrint(allocator, "/var/lib/AccountsService/icons/{s}", .{name});
        const home = pw.home();
        var avatar: ?[]u8 = null;
        if (readable(io, accounts_icon)) {
            avatar = accounts_icon;
        } else {
            allocator.free(accounts_icon);
            if (home.len > 0) {
                const face = try std.fmt.allocPrint(allocator, "{s}/.face", .{home});
                if (readable(io, face)) avatar = face else allocator.free(face);
            }
        }
        try list.append(allocator, .{
            .username = try allocator.dupe(u8, name),
            .display_name = try allocator.dupe(u8, display),
            .avatar_path = avatar,
        });
    }
    std.mem.sort(DiscoveredUser, list.items, {}, struct {
        fn lessThan(_: void, lhs: DiscoveredUser, rhs: DiscoveredUser) bool {
            return std.mem.order(u8, lhs.username, rhs.username) == .lt;
        }
    }.lessThan);
    return list.toOwnedSlice(allocator);
}

/// The greeter on one output; only the primary one shows the prompt.
const Screen = struct {
    state: *State,
    surface: *native.Surface,

    fn destroy(self: *Screen) void {
        self.surface.destroy();
        self.state.allocator.destroy(self);
    }
    fn paint(data: ?*anyopaque, target: native.Pixels) void {
        const self: *Screen = @ptrCast(@alignCast(data));
        if (self.state.isPrimary(self)) {
            self.state.view.paint(target, self.surface.buffer_scale, self.state.frame());
        } else view.View.paintSecondary(target);
    }
    fn motion(data: ?*anyopaque, _: *native.Surface, x: f64, y: f64) void {
        const self: *Screen = @ptrCast(@alignCast(data));
        const state = self.state;
        // The prompt follows the pointer to its output.
        if (state.primary != self) {
            state.primary = self;
            state.render();
        }
        state.updateHover(self, x, y);
    }
    fn leave(data: ?*anyopaque, _: *native.Surface) void {
        const self: *Screen = @ptrCast(@alignCast(data));
        const state = self.state;
        if (std.meta.eql(state.hover, view.Target.none)) return;
        state.hover = .none;
        state.render();
    }
    fn button(data: ?*anyopaque, _: *native.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
        const self: *Screen = @ptrCast(@alignCast(data));
        if (pressed and code == 0x110) self.state.click(self, x, y);
    }
    fn symbol(data: ?*anyopaque, surface: *native.Surface, sym: u32, _: u32, pressed: bool) bool {
        const self: *Screen = @ptrCast(@alignCast(data));
        return self.state.key(surface, sym, pressed);
    }
    fn text(data: ?*anyopaque, _: *native.Surface, value: []const u8) void {
        const self: *Screen = @ptrCast(@alignCast(data));
        self.state.typed(value);
    }
    fn focus(_: ?*anyopaque, _: *native.Surface, focused: bool) void {
        if (focused) std.log.info("greeter: keyboard focus ready", .{});
    }
};

const State = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    loop: *mainloop.MainLoop,
    client: *native.Client,
    listener: native.Listener = undefined,
    screens: std.ArrayList(*Screen) = .empty,
    primary: ?*Screen = null,
    view: *view.View,
    users: []const DiscoveredUser,
    custom_username: SecretBuffer = .{},
    prompt: login.Prompt(State),
    dm_fd: c_int,
    stage: view.Stage = .user_list,
    selected: usize = 0,
    active_user: ?usize = null,
    accepted: bool = false,
    stopped: bool = false,
    power_menu_open: bool = false,
    hover: view.Target = .none,

    pub const retry_ms = 1000;

    fn outputAdded(data: ?*anyopaque, output: *native.Output) void {
        const self: *State = @ptrCast(@alignCast(data));
        const screen = self.allocator.create(Screen) catch return;
        screen.* = .{ .state = self, .surface = undefined };
        screen.surface = native.Surface.createPixels(output, .{
            .namespace = "desktop-greeter",
            .layer = 3,
            .anchors = native.top | native.bottom | native.left | native.right,
            .interactive = true,
            .keyboard = .exclusive,
            .cursor = .arrow,
            .clear_buffer = false,
            .fully_opaque = true,
        }, &Screen.paint, screen) catch {
            self.allocator.destroy(screen);
            return;
        };
        screen.surface.input = .{ .motion = &Screen.motion, .leave = &Screen.leave, .button = &Screen.button, .symbol = &Screen.symbol, .text = &Screen.text, .focus = &Screen.focus };
        self.screens.append(self.allocator, screen) catch {
            screen.destroy();
            return;
        };
        if (self.primary == null) self.primary = screen;
        screen.surface.show() catch |err| std.log.err("greeter surface: {s}", .{@errorName(err)});
    }

    fn outputRemoved(data: ?*anyopaque, output: *native.Output) void {
        const self: *State = @ptrCast(@alignCast(data));
        for (self.screens.items, 0..) |screen, index| if (screen.surface.output == output) {
            _ = self.screens.orderedRemove(index);
            if (self.primary == screen) self.primary = null;
            screen.destroy();
            self.render();
            return;
        };
    }

    fn isPrimary(self: *const State, screen: *const Screen) bool {
        if (self.primary) |primary| return primary == screen;
        return self.screens.items.len > 0 and self.screens.items[0] == screen;
    }

    pub fn render(self: *State) void {
        for (self.screens.items) |screen| screen.surface.redraw();
    }

    fn key(self: *State, surface: *native.Surface, symbol: u32, pressed: bool) bool {
        for (self.client.seats.items) |seat| if (seat.keyboard_focus == surface) {
            if (seat.xkb.capsLock() != self.prompt.caps_lock) {
                self.prompt.caps_lock = seat.xkb.capsLock();
                if (self.stage == .password) self.render();
            }
        };
        if (!pressed or !self.prompt.accepting()) return true;
        // Modifiers alone, including Caps Lock, neither reveal nor edit the prompt.
        if (symbol >= 0xffe1 and symbol <= 0xffee) return true;
        if (self.power_menu_open) {
            if (symbol == 0xff1b) {
                self.power_menu_open = false;
                self.render();
            }
            return true;
        }
        switch (self.stage) {
            .user_list => {
                const count = self.users.len + 1;
                switch (symbol) {
                    0xff52 => { // Up
                        self.selected = if (self.selected == 0) count - 1 else self.selected - 1;
                        self.render();
                    },
                    0xff54, 0xff09 => { // Down / Tab
                        self.selected = (self.selected + 1) % count;
                        self.render();
                    },
                    0xff0d, 0xff8d, 0x0020 => self.activateSelected(),
                    else => {},
                }
                return true;
            },
            .username => switch (symbol) {
                0xff1b => self.showUserList(),
                0xff0d, 0xff8d => self.confirmUsername(),
                0xff08 => {
                    self.custom_username.backspace();
                    self.prompt.failed = false;
                    self.render();
                },
                else => return false,
            },
            .password => switch (symbol) {
                0xff1b => self.goBackFromPassword(),
                0xff0d, 0xff8d => self.submitPassword(),
                0xff08 => self.prompt.backspace(),
                else => return false,
            },
        }
        return true;
    }

    /// Text typed into the username or password entry.
    fn typed(self: *State, value: []const u8) void {
        if (self.power_menu_open or !self.prompt.accepting()) return;
        switch (self.stage) {
            .username => {
                self.custom_username.append(value);
                self.prompt.failed = false;
                self.render();
            },
            .password => self.prompt.insert(value),
            .user_list => {},
        }
    }

    pub fn verify(self: *State) bool {
        return sendAuth(self.io, self.dm_fd, self.activeUsername(), self.prompt.password.slice());
    }

    pub fn acceptAuth(_: *State) bool {
        return true;
    }

    pub fn authenticated(self: *State) void {
        self.accepted = true;
    }

    fn tick(self: *State) bool {
        if (self.view.tick()) self.render();
        return true;
    }

    fn frame(self: *const State) view.Frame {
        return .{
            .stage = self.stage,
            .status = self.prompt.status(),
            .selected = self.selected,
            .active_user = self.active_user,
            .username_text = self.custom_username.slice(),
            .typed = self.prompt.typed,
            .caps_lock = self.prompt.caps_lock,
            .spin = login.spinPhase(self.io),
            .power_menu_open = self.power_menu_open,
            .hover = self.hover,
        };
    }

    fn layout(self: *const State, screen: *const Screen) view.Layout {
        return view.Layout.compute(@floatFromInt(screen.surface.width), @floatFromInt(screen.surface.height), self.users.len);
    }

    fn updateHover(self: *State, screen: *Screen, x: f64, y: f64) void {
        const target = self.layout(screen).hitTest(self.frame(), x, y);
        if (!std.meta.eql(target, self.hover)) {
            self.hover = target;
            self.render();
        }
    }

    fn activateSelected(self: *State) void {
        if (self.selected < self.users.len) {
            self.selectUser(self.selected);
        } else {
            self.openCustomUsername();
        }
    }

    fn selectUser(self: *State, index: usize) void {
        self.active_user = index;
        self.selected = index;
        self.prompt.reset();
        self.stage = .password;
        self.render();
    }

    fn openCustomUsername(self: *State) void {
        self.active_user = null;
        self.custom_username.clear();
        self.prompt.reset();
        self.stage = .username;
        self.render();
    }

    fn showUserList(self: *State) void {
        if (self.prompt.busy) return;
        self.prompt.reset();
        self.stage = if (self.users.len > 0) .user_list else .username;
        self.render();
    }

    fn confirmUsername(self: *State) void {
        if (self.custom_username.len == 0) return;
        self.active_user = null;
        for (self.users, 0..) |user, i| {
            if (std.mem.eql(u8, user.username, self.custom_username.slice())) {
                self.active_user = i;
                break;
            }
        }
        self.prompt.reset();
        self.stage = .password;
        self.render();
    }

    fn goBackFromPassword(self: *State) void {
        if (self.prompt.busy) return;
        self.prompt.reset();
        self.stage = if (self.active_user == null) .username else .user_list;
        self.render();
    }

    fn click(self: *State, screen: *Screen, x: f64, y: f64) void {
        if (self.prompt.busy or self.prompt.done) return;
        const target = self.layout(screen).hitTest(self.frame(), x, y);
        if (self.power_menu_open) {
            self.power_menu_open = false;
            switch (target) {
                .power_action => |action| self.sendPower(action),
                else => {},
            }
            self.render();
            return;
        }
        switch (target) {
            .power_button => {
                self.power_menu_open = true;
                self.render();
            },
            .user => |idx| self.selectUser(idx),
            .not_listed => self.openCustomUsername(),
            .back => if (self.stage == .username) self.showUserList() else self.goBackFromPassword(),
            .submit => if (self.stage == .username) self.confirmUsername() else self.submitPassword(),
            .entry, .none, .power_action => {},
        }
    }

    fn sendPower(self: *State, action: view.PowerAction) void {
        if (self.dm_fd < 0) return;
        const payload = [2]u8{ @backingInt(Op.power), @backingInt(action) };
        _ = writeAll(self.io, self.dm_fd, &payload);
        var reply: [1]u8 = .{1};
        _ = readAll(self.io, self.dm_fd, &reply);
    }

    fn submitPassword(self: *State) void {
        if (self.activeUsername().len == 0) return;
        self.prompt.authenticate();
    }

    fn activeUsername(self: *const State) []const u8 {
        if (self.active_user) |idx| {
            if (idx < self.users.len) return self.users[idx].username;
        }
        return self.custom_username.slice();
    }
};

pub fn writeAll(io: std.Io, fd: c_int, bytes: []const u8) bool {
    fdio.blockingFile(fd).writeStreamingAll(io, bytes) catch return false;
    return true;
}

pub fn readAll(io: std.Io, fd: c_int, bytes: []u8) bool {
    var offset: usize = 0;
    while (offset < bytes.len) {
        var buffers = [_][]u8{bytes[offset..]};
        offset += fdio.blockingFile(fd).readStreaming(io, &buffers) catch return false;
    }
    return true;
}

fn readable(io: std.Io, file_path: []const u8) bool {
    std.Io.Dir.cwd().access(io, file_path, .{ .read = true }) catch return false;
    return true;
}

fn sendAuth(io: std.Io, fd: c_int, username: []const u8, password: []const u8) bool {
    if (fd < 0 or username.len == 0 or username.len > 256 or password.len == 0 or password.len > 1024) return false;
    var header: [5]u8 = undefined;
    header[0] = @backingInt(Op.auth);
    std.mem.writeInt(u16, header[1..3], @intCast(username.len), .little);
    std.mem.writeInt(u16, header[3..5], @intCast(password.len), .little);
    if (!writeAll(io, fd, &header)) return false;
    if (!writeAll(io, fd, username)) return false;
    if (!writeAll(io, fd, password)) return false;
    var reply: [1]u8 = .{@backingInt(Reply.failed)};
    if (!readAll(io, fd, &reply)) return false;
    return reply[0] == @backingInt(Reply.ok);
}

fn onSignal(self: *State) bool {
    self.stopped = true;
    return false;
}

/// `dm_fd` is the display manager control socket, or -1 when run standalone.
pub fn run(allocator: std.mem.Allocator, io: std.Io, environ: *std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, dm_fd: c_int) !void {
    if (linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0) != 0) return error.PrctlFailed;
    const own_compositor = environ.get("WAYLAND_DISPLAY") == null;
    var compositor: ?*@import("desktop-compositor.zig").Handle = null;
    if (own_compositor) {
        compositor = try @import("desktop-compositor.zig").Handle.start(allocator, io, environ, loop, resources, .greeter);
    }
    defer if (compositor) |handle| handle.stop();

    const password = try SecretBuffer.create(resources.secret_pages);
    defer password.destroy();

    const users = try discoverUsers(allocator, io);
    defer {
        for (users) |entry| {
            allocator.free(entry.username);
            allocator.free(entry.display_name);
            if (entry.avatar_path) |p| allocator.free(p);
        }
        allocator.free(users);
    }
    const view_entries = try allocator.alloc(view.UserEntry, users.len);
    defer allocator.free(view_entries);
    for (users, view_entries) |u_entry, *out| {
        out.* = .{
            .username = u_entry.username,
            .display_name = u_entry.display_name,
            .avatar_path = u_entry.avatar_path,
        };
    }

    var greeter_view = try view.View.init(allocator, resources, view_entries);
    defer greeter_view.deinit();

    const client = native.Client.acquire(allocator, io, environ, loop) catch return error.NoWaylandDisplay;
    defer client.release();
    if (client.shell == null) return error.MissingWaylandGlobals;

    var state: State = .{
        .allocator = allocator,
        .io = io,
        .loop = loop,
        .client = client,
        .view = &greeter_view,
        .users = users,
        .prompt = .{ .loop = loop, .io = io, .password = password },
        .dm_fd = dm_fd,
        .stage = if (users.len > 0) .user_list else .username,
    };
    defer {
        state.prompt.deinit();
        client.unsubscribe(&state.listener);
        for (state.screens.items) |screen| screen.destroy();
        state.screens.deinit(allocator);
        state.custom_username.clear();
    }
    state.listener = .{ .callbacks = .{ .added = &State.outputAdded, .removed = &State.outputRemoved }, .data = &state };
    try client.subscribe(&state.listener);
    client.roundtrip();

    const term = loop.signal(mainloop.SIGTERM, &state, onSignal);
    const interrupt = loop.signal(mainloop.SIGINT, &state, onSignal);
    defer _ = loop.remove(term);
    defer _ = loop.remove(interrupt);
    const clock = loop.timeoutSeconds(1, &state, State.tick);
    defer _ = loop.remove(clock);

    while (!state.prompt.done and !state.stopped and !client.failed) _ = loop.iteration(true);
    if (!state.accepted) return error.NotAuthenticated;
}
