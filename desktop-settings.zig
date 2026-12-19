//! One settings window with Wi-Fi, Network, Sound, and Power pages.
const std = @import("std");
const keyboard = @import("desktop-keyboard.zig");
const mainloop = @import("desktop-loop");
pub const SoundControl = @import("desktop-sound-view.zig").Control;
pub const Sound = struct {
    //! Native Wayland sound settings with asynchronous PipeWire controls.
    const audio = @import("desktop-audio.zig");
    const sound_view = @import("desktop-sound-view.zig");
    const host = @import("desktop-window.zig");
    const Tooltip = @import("desktop-panel-view.zig").Tooltip;

    allocator: std.mem.Allocator,
    window: *host.Window,
    settings: *Settings,
    tooltip: Tooltip = .{},
    view: sound_view.View,
    service: ?*audio.Service = null,
    owns_service: bool = true,
    closed: bool = false,
    operations: usize = 0,
    timer: u32 = 0,
    layout: ?u64 = null,
    message: ?[]u8 = null,
    failed: bool = false,
    refreshing: bool = false,
    flushing: bool = false,
    feedback: audio.Feedback,
    pub fn create(allocator: std.mem.Allocator, window: *host.Window, settings: *Settings, shared: ?*audio.Service) !*Sound {
        const self = try allocator.create(Sound);
        self.* = .{ .allocator = allocator, .feedback = .{ .allocator = allocator, .io = window.io, .environ = window.environ, .loop = window.loop }, .view = .{ .resources = window.resources, .renderer = .{ .resources = window.resources } }, .window = window, .settings = settings, .owns_service = shared == null };
        self.view.test_enabled = @import("options").SOUND_FILE.len > 0;
        self.service = shared orelse audio.Service.create(allocator, window.io, window.environ, window.loop, mainloop.erase(changed), self) catch null;
        self.refresh() catch self.renderFailure();
        return self;
    }
    pub fn deactivate(self: *Sound) void {
        self.tooltip.hide(self.window.loop);
        self.flushVolumes();
        self.view.focus = null;
        self.view.hover = null;
        self.view.pressed = null;
        self.view.expanded = null;
    }
    pub fn destroy(self: *Sound) void {
        std.debug.assert(self.closed and self.operations == 0);
        self.tooltip.deinit(self.allocator, self.window.loop);
        self.view.deinit(self.allocator);
        if (self.message) |message| self.allocator.free(message);
        self.allocator.destroy(self);
    }
    pub fn close(self: *Sound) void {
        self.window.close();
    }
    pub fn shutdown(self: *Sound) void {
        if (self.closed) return;
        self.closed = true;
        self.tooltip.hide(self.window.loop);
        if (self.service) |service| service.cancel(self);
        self.window.loop.cancel(&self.timer);
        self.feedback.deinit();
        if (self.owns_service) if (self.service) |service| service.destroy();
        self.service = null;
    }
    fn setMessage(self: *Sound, message: []const u8) !void {
        if (std.mem.eql(u8, self.view.message, message)) return;
        const copy = try self.allocator.dupe(u8, message);
        if (self.message) |old| self.allocator.free(old);
        self.message = copy;
        self.view.message = copy;
        if (self.view.message_mask) |mask| mask.deinit(self.allocator);
        self.view.message_mask = null;
    }
    fn changed(self: *Sound, _: *audio.Service) void {
        self.audioChanged();
    }
    pub fn audioChanged(self: *Sound) void {
        if (!self.closed) self.refresh() catch self.renderFailure();
    }
    fn renderFailure(self: *Sound) void {
        self.failed = true;
        self.setMessage("Unable to render sound settings") catch {};
        self.window.redraw();
    }
    fn append(self: *Sound, target: audio.Target, title: []const u8, class: ?audio.Class, device: bool) !void {
        const copy = try self.allocator.dupe(u8, if (std.unicode.utf8ValidateSlice(title)) title else "Unnamed audio device");
        errdefer self.allocator.free(copy);
        try self.view.rows.append(self.allocator, .{ .target = target, .title = copy, .class = class, .device = device });
    }
    pub fn refresh(self: *Sound) !void {
        if (self.closed or self.refreshing or self.flushing) return;
        self.refreshing = true;
        defer self.refreshing = false;
        const service = self.service orelse {
            try self.setMessage("Audio service unavailable");
            self.window.redraw();
            return;
        };
        var hash = std.hash.Wyhash.init(0);
        for (service.nodes.items) |entry| {
            hash.update(std.mem.asBytes(&entry.id));
            hash.update(std.mem.asBytes(&entry.class));
            hash.update(std.mem.sliceTo(&entry.title, 0));
            hash.update(std.mem.sliceTo(&entry.name, 0));
        }
        const layout = hash.final();
        if (self.layout == null or self.layout.? != layout) {
            self.flushVolumes();
            self.view.invalidate(self.allocator);
            for (self.view.rows.items) |row| self.allocator.free(row.title);
            self.view.rows.clearRetainingCapacity();
            self.layout = null;
            self.view.focus = null;
            self.view.hover = null;
            self.view.pressed = null;
            self.view.expanded = null;
            try self.append(.output, "Output Volume", null, false);
            try self.append(.input, "Input Volume", null, false);
            for ([_]audio.Class{ .output, .input, .playback, .recording }) |class| {
                for (service.nodes.items) |*entry| {
                    if (entry.class != class) continue;
                    try self.append(.{ .id = entry.id }, std.mem.sliceTo(&entry.title, 0), class, class == .output or class == .input);
                }
            }
            self.layout = layout;
        }
        for (self.view.rows.items) |*row| {
            row.state = service.state(row.target);
            row.is_default = if (service.node(row.target)) |node| node.is_default else false;
        }
        if (!service.ready) try self.setMessage("Audio service unavailable") else if (!self.failed) try self.setMessage("");
        self.view.offset = std.math.clamp(self.view.offset, 0, self.view.maxOffset());
        self.window.redraw();
    }
    pub fn setVolume(self: *Sound, index: usize, value: f64) void {
        const target: sound_view.Target = .{ .row = index };
        if (self.closed or !self.view.active(target) or !std.math.isFinite(value)) return;
        const service = self.service orelse return;
        const node = service.node(self.view.rows.items[index].target) orelse return;
        self.view.rows.items[index].pending_target = .{ .id = node.id };
        self.view.rows.items[index].pending = @round(std.math.clamp(value, 0, 100));
        self.window.loop.after(&self.timer, 150, self, volumeTimeout);
        self.window.redraw();
    }
    fn volumeTimeout(self: *Sound) void {
        self.flushVolumes();
    }
    fn flushVolumes(self: *Sound) void {
        self.window.loop.cancel(&self.timer);
        self.flushing = true;
        defer self.flushing = false;
        for (self.view.rows.items) |*row| if (row.pending) |value| {
            const target = row.pending_target orelse row.target;
            row.pending = null;
            row.pending_target = null;
            self.apply(target, .{ .volume = value });
        };
    }
    pub fn activate(self: *Sound, target: sound_view.Target) void {
        if (self.closed or !self.view.active(target)) return;
        switch (target.control) {
            .wifi_nav, .network_nav, .sound_nav, .power_nav => return self.settings.navigateSound(target.control),
            .close => return self.close(),
            .levels => return self.showPage(.levels),
            .back => return self.showPage(.sound),
            .device => {
                self.view.expanded = if (self.view.expanded == target.row) null else target.row;
                self.view.option_cursor = 0;
                while (self.view.optionAt(self.view.option_cursor)) |i| : (self.view.option_cursor += 1) {
                    if (self.view.rows.items[i].is_default) break;
                }
                if (self.view.optionAt(self.view.option_cursor) == null) self.view.option_cursor = 0;
                self.window.redraw();
                return;
            },
            .test_sound => return self.feedback.play(@import("options").SOUND_FILE),
            else => {},
        }
        const row = self.view.rows.items[target.row];
        switch (target.control) {
            .volume => {},
            .mute => self.apply(row.target, .{ .mute = !row.state.?.muted }),
            .default => {
                self.view.focus = .{ .row = self.view.expanded.?, .control = .device };
                self.view.expanded = null;
                self.apply(row.target, .default);
            },
            else => unreachable,
        }
    }
    pub fn showPage(self: *Sound, page: sound_view.Page) void {
        self.view.page = page;
        self.view.offset = 0;
        self.view.expanded = null;
        self.view.focus = null;
        self.view.pressed = null;
        self.view.hover = null;
        self.window.redraw();
    }
    fn apply(self: *Sound, target: audio.Target, change: audio.Change) void {
        if (self.closed) return;
        const service = self.service orelse return;
        self.failed = false;
        self.operations += 1;
        service.apply(target, change, mainloop.erase(done), self);
    }
    fn done(self: *Sound, result: audio.Result) void {
        self.operations -= 1;
        if (self.closed) return;
        switch (result) {
            .failure => |err| {
                self.failed = true;
                self.setMessage(@errorName(err)) catch {};
            },
            .value => {},
        }
        self.refresh() catch self.renderFailure();
        self.window.redraw();
    }
    pub fn paint(self: *Sound, target: wire.Pixels) !void {
        const scale = self.window.surface.?.buffer_scale;
        const width = target.width / scale;
        const height = target.height / scale;
        if (self.view.width != width) {
            self.view.invalidate(self.allocator);
            self.view.width = width;
        }
        self.view.viewport_height = height;
        self.view.offset = std.math.clamp(self.view.offset, 0, self.view.maxOffset());
        try self.view.prepare(self.allocator, scale);
        self.view.paint(self.allocator, target);
        try self.tooltip.paint(self.allocator, target, &self.view.renderer, scale);
    }
    fn focus(self: *Sound) void {
        if (self.view.focus) |target| {
            const rect = self.view.rect(target);
            if (target.control != .close and target.control != .back and target.control != .wifi_nav and target.control != .network_nav and target.control != .sound_nav and target.control != .power_nav) {
                if (rect.y < 54) self.view.offset = @max(0, self.view.offset + rect.y - 54);
                if (rect.y + rect.height > @as(f64, @floatFromInt(self.view.viewport_height)) - 16) self.view.offset += rect.y + rect.height - @as(f64, @floatFromInt(self.view.viewport_height)) + 16;
                self.view.offset = std.math.clamp(self.view.offset, 0, self.view.maxOffset());
            }
        }
        self.window.redraw();
    }
    pub fn pointerButton(self: *Sound, pressed: bool, x: f64, y: f64) void {
        if (self.closed or self.window.closing) return;
        self.tooltip.hide(self.window.loop);
        if (!pressed) {
            const previous = self.view.pressed;
            self.view.pressed = null;
            if (previous) |target| {
                if (target.control == .volume) {
                    self.setVolume(target.row, self.view.percent(target, x));
                    self.flushVolumes();
                } else if (self.view.hit(x, y)) |hit| if (hit.eql(target)) self.activate(target);
            }
            self.window.redraw();
            return;
        }
        const target = self.view.hit(x, y);
        if (self.view.expanded != null and target == null) {
            self.view.expanded = null;
            self.view.pressed = null;
            self.window.redraw();
            return;
        }
        self.view.pressed = target;
        self.view.focus = target;
        self.view.hover = target;
        self.view.keyboard_focus = false;
        if (target) |t| if (t.control == .volume) self.setVolume(t.row, self.view.percent(t, x));
        self.window.redraw();
    }
    pub fn button(self: *Sound, _: *wire.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
        if (code == 272) self.pointerButton(pressed, x, y);
    }
    fn showTooltip(self: *Sound) bool {
        self.tooltip.show();
        self.window.redraw();
        return false;
    }
    pub fn motion(self: *Sound, _: *wire.Surface, x: f64, y: f64) void {
        if (self.closed or self.window.closing) return;
        self.view.hover = self.view.hit(x, y);
        var value_buffer: [32]u8 = undefined;
        const tooltip: ?[]const u8 = if (self.view.hover) |t| switch (t.control) {
            .volume => std.fmt.bufPrint(&value_buffer, "{d:.0}%", .{self.view.rows.items[t.row].pending orelse self.view.rows.items[t.row].state.?.percent}) catch null,
            .mute => if (self.view.rows.items[t.row].state.?.muted) "Unmute" else "Mute",
            .test_sound => "Play a sound through the selected output device",
            .device => "Select a device",
            .default => self.view.rows.items[t.row].title,
            .levels => "Adjust volume for individual applications",
            .back => "Back",
            .close => "Close",
            .wifi_nav => "Wi-Fi",
            .network_nav => "Network",
            .sound_nav => "Sound",
            .power_nav => "Power",
        } else null;
        self.tooltip.update(self.allocator, self.window.loop, x, y, tooltip, self.view.pressed == null, self, showTooltip);
        if (self.view.pressed) |target| if (target.control == .volume) self.setVolume(target.row, self.view.percent(target, x));
        self.window.redraw();
    }
    pub fn leave(self: *Sound, _: *wire.Surface) void {
        self.view.hover = null;
        self.tooltip.hide(self.window.loop);
        self.window.redraw();
    }
    pub fn focusChanged(self: *Sound, _: *wire.Surface, focused: bool) void {
        if (!focused) {
            self.view.pressed = null;
            self.view.keyboard_focus = false;
            self.tooltip.hide(self.window.loop);
            self.window.redraw();
        }
    }
    pub fn key(self: *Sound, _: *wire.Surface, symbol: u32, modifiers: u32, pressed: bool) bool {
        return !pressed or self.handleKey(symbol, modifiers);
    }
    pub fn handleKey(self: *Sound, symbol: u32, modifiers: keyboard.Modifiers) bool {
        if (self.closed or self.window.closing) return false;
        self.tooltip.hide(self.window.loop);
        if (self.view.expanded != null) {
            switch (symbol) {
                0xff1b, 0xff09, 0xfe20 => self.view.expanded = null,
                0xff52 => self.view.option_cursor -|= 1,
                0xff54 => if (self.view.optionAt(self.view.option_cursor + 1) != null) {
                    self.view.option_cursor += 1;
                },
                0xff50 => self.view.option_cursor = 0,
                0xff57 => {
                    while (self.view.optionAt(self.view.option_cursor + 1) != null) self.view.option_cursor += 1;
                },
                0x20, 0xff0d, 0xff8d => if (self.view.optionAt(self.view.option_cursor)) |i| self.activate(.{ .row = i, .control = .default }),
                else => return false,
            }
            self.window.redraw();
            return true;
        }
        switch (symbol) {
            0xff1b => if (self.view.page == .levels) self.showPage(.sound) else self.close(),
            0xff09, 0xfe20 => {
                self.view.moveFocus(modifiers & keyboard.shift != 0 or symbol == 0xfe20);
                self.focus();
            },
            0x20, 0xff0d, 0xff8d => if (self.view.focus) |target| self.activate(target),
            0xff51, 0xff53, 0xff52, 0xff54, 0xff50, 0xff57 => {
                const target = self.view.focus orelse return false;
                if (target.control != .volume or !self.view.active(target)) return false;
                const row = self.view.rows.items[target.row];
                const current = row.pending orelse row.state.?.percent;
                const value = switch (symbol) {
                    0xff50 => @as(f64, 0),
                    0xff57 => @as(f64, 100),
                    0xff51, 0xff54 => current - 5,
                    else => current + 5,
                };
                self.view.keyboard_focus = true;
                self.setVolume(target.row, value);
            },
            else => return false,
        }
        return true;
    }
    pub fn scrolled(self: *Sound, _: *wire.Surface, axis: u32, amount: f64) void {
        if (self.closed or self.window.closing or axis != 0) return;
        self.tooltip.hide(self.window.loop);
        const delta = amount * 4;
        if (self.view.expanded != null) {
            if (delta > 0 and self.view.optionAt(self.view.option_cursor + 1) != null) self.view.option_cursor += 1 else if (delta < 0) self.view.option_cursor -|= 1;
        } else self.view.offset = std.math.clamp(self.view.offset + delta, 0, self.view.maxOffset());
        self.window.redraw();
    }
};
const network = @import("desktop-network.zig");
const devices = @import("desktop-devices.zig");
const battery = @import("desktop-battery.zig");
const native = @import("desktop-form.zig");
const auth = @import("desktop-auth-dialog.zig");
const network_view = @import("desktop-network-view.zig");
const wire = native.host.wire;
const input = @import("desktop-input.zig");
const raster = @import("desktop-raster.zig");
const Resources = @import("desktop-resources.zig").Resources;
fn z(allocator: std.mem.Allocator, value: []const u8) []u8 {
    return allocator.dupe(u8, value) catch @panic("out of memory");
}
pub const Mode = enum { sound, network, power };
pub const Settings = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    mode: Mode = .network,
    sound: ?*Sound = null,
    form_input: input.Events = .{},
    window: *native.host.Window,
    ui: *native.Form,
    message: *native.Item,
    network_client: ?*network.Client = null,
    devices: ?*devices.Service = null,
    subscription: devices.Subscriber = undefined,
    network_operations: usize = 0,
    closed: bool = false,
    manual: *native.Item,
    password: *native.Item,
    view: network_view.View = .{},
    rows: std.ArrayList(network_view.Row) = .empty,
    row_arena: std.heap.ArenaAllocator,
    dynamic_start: usize = 0,
    initial_page: bool = true,
    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, mode: Mode, shared: ?*devices.Service) *Settings {
        const self = allocator.create(Settings) catch @panic("out of memory");
        const ui = native.Form.create(allocator, io, environ, loop, resources, "Settings", self, mainloop.erase(action), mainloop.erase(fieldChanged)) catch @panic("out of memory");
        self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .row_arena = .init(allocator), .window = ui.window, .ui = ui, .devices = shared, .message = undefined, .manual = undefined, .password = undefined };
        self.manual = self.add(.entry, "Wi-Fi network name", "Enter the hidden network’s name", false);
        self.password = self.add(.entry, "Password", "Leave empty for a saved or open network", true);
        self.message = ui.get(ui.addPinned(.label, "") catch @panic("out of memory"));
        self.view = .{
            .wifi_nav = ui.add(.button, "Wi-Fi", "", false) catch @panic("out of memory"),
            .network_nav = ui.add(.button, "Network", "", false) catch @panic("out of memory"),
            .sound_nav = ui.add(.button, "Sound", "", false) catch @panic("out of memory"),
            .power_nav = ui.add(.button, "Power", "", false) catch @panic("out of memory"),
            .wifi = ui.add(.toggle, "Wi-Fi", "", false) catch @panic("out of memory"),
            .saved = ui.add(.button, "Saved Networks", "", false) catch @panic("out of memory"),
            .hidden = ui.add(.button, "Connect to Hidden Network…", "", false) catch @panic("out of memory"),
            .back = ui.add(.button, "Back", "", false) catch @panic("out of memory"),
            .close = ui.add(.button, "Close", "", false) catch @panic("out of memory"),
            .search = ui.add(.button, "Search Networks", "", false) catch @panic("out of memory"),
            .query = ui.add(.entry, "Search Networks", "", false) catch @panic("out of memory"),
            .manual = self.manual.id,
            .password = self.password.id,
            .connect = ui.add(.button, "Connect", "", false) catch @panic("out of memory"),
            .refresh = ui.add(.button, "Refresh", "", false) catch @panic("out of memory"),
            .message = self.message.id,
        };
        for ([_]usize{ self.view.wifi_nav, self.view.network_nav, self.view.sound_nav, self.view.power_nav, self.view.back, self.view.close, self.view.search }) |id| ui.get(id).always_enabled = true;
        ui.get(self.view.refresh).always_enabled = true;
        self.dynamic_start = ui.items.items.len;
        self.window.surface.?.options.namespace = "org.dotfiles.Settings";
        self.window.setSize(980, 700);
        ui.window.surface.?.options.min_width = 680;
        ui.window.surface.?.options.min_height = 400;
        ui.scrolled = mainloop.erase(scroll);
        ui.shortcut = mainloop.erase(shortcut);
        ui.reveal = mainloop.erase(reveal);
        self.network_client = if (shared) |service| service.network_client else network.Client.create(allocator, io, environ, loop, mainloop.erase(networkChanged), self) catch null;
        ui.close_callback = mainloop.erase(destroyed);
        self.form_input = ui.window.surface.?.input;
        const events = &ui.window.surface.?.input;
        events.button = mainloop.erase(button);
        events.motion = mainloop.erase(motion);
        events.leave = mainloop.erase(leave);
        events.symbol = mainloop.erase(symbolEvent);
        events.focus = mainloop.erase(focusChanged);
        events.scroll = mainloop.erase(scrolled);
        self.selectMode(mode);
        ui.show();
        self.refresh();
        if (shared) |service| {
            self.subscription = .{ .context = self, .changed = mainloop.erase(deviceChanged) };
            service.subscribe(&self.subscription);
        }
        return self;
    }
    fn deviceChanged(self: *Settings, _: *devices.Service, event: devices.Event) void {
        if (self.closed) return;
        switch (event) {
            .network => if (self.network_client) |client| self.renderNetwork(client.state()),
            .audio => if (self.sound) |sound| sound.audioChanged(),
            .battery => if (self.mode == .network and self.view.page == .power) self.updateBattery(),
        }
    }
    fn add(self: *Settings, kind: native.Kind, title: []const u8, hint: []const u8, secret: bool) *native.Item {
        return self.ui.get(self.ui.add(kind, title, hint, secret) catch @panic("out of memory"));
    }
    pub fn setMessage(self: *Settings, message: []const u8) void {
        self.ui.setText(self.message.id, message) catch {};
    }
    fn layoutNetwork(ui: *native.Form) void {
        const self: *Settings = @ptrCast(@alignCast(ui.context));
        self.view.layout(ui);
    }
    fn paintNetwork(ui: *native.Form, target: raster.Buffer, scale: u32) !void {
        const self: *Settings = @ptrCast(@alignCast(ui.context));
        try self.view.paint(ui, target, scale);
    }
    fn paintSound(ui: *native.Form, target: raster.Buffer, _: u32) !void {
        try @as(*Settings, @ptrCast(@alignCast(ui.context))).sound.?.paint(target);
    }
    pub fn selectMode(self: *Settings, mode: Mode) void {
        if (self.closed) return;
        if (mode == .power) return self.showPage(.power);
        if (self.mode == .sound) self.sound.?.deactivate();
        self.ui.focus = null;
        self.ui.hover = null;
        self.ui.pressed = null;
        self.ui.expanded = null;
        self.mode = mode;
        if (mode == .sound) {
            if (self.sound == null) self.sound = Sound.create(self.allocator, self.window, self, if (self.devices) |service| service.audio_service else null) catch @panic("out of memory");
            self.ui.layout = &@import("desktop-preferences-view.zig").reset;
            self.ui.painter = &paintSound;
        } else {
            self.ui.layout = &layoutNetwork;
            self.ui.painter = &paintNetwork;
        }
        self.ui.relayout();
    }
    pub fn navigateSound(self: *Settings, control: SoundControl) void {
        switch (control) {
            .wifi_nav => self.showPage(.wifi),
            .network_nav => self.showPage(.network),
            .sound_nav => self.sound.?.showPage(.sound),
            .power_nav => self.showPage(.power),
            else => unreachable,
        }
    }
    fn button(form: *native.Form, surface: *wire.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
        const self = active(form) orelse return;
        if (self.mode == .sound) self.sound.?.button(surface, code, pressed, x, y) else self.form_input.button.?(self.ui, surface, code, pressed, x, y);
    }
    fn motion(form: *native.Form, surface: *wire.Surface, x: f64, y: f64) void {
        const self = active(form) orelse return;
        if (self.mode == .sound) self.sound.?.motion(surface, x, y) else self.form_input.motion.?(self.ui, surface, x, y);
    }
    fn leave(form: *native.Form, surface: *wire.Surface) void {
        const self = active(form) orelse return;
        if (self.mode == .sound) self.sound.?.leave(surface) else self.form_input.leave.?(self.ui, surface);
    }
    fn focusChanged(form: *native.Form, surface: *wire.Surface, focused: bool) void {
        const self = active(form) orelse return;
        if (self.mode == .sound) self.sound.?.focusChanged(surface, focused) else self.form_input.focus.?(self.ui, surface, focused);
    }
    fn scrolled(form: *native.Form, surface: *wire.Surface, axis: u32, delta: f64) void {
        const self = active(form) orelse return;
        if (self.mode == .sound) self.sound.?.scrolled(surface, axis, delta) else self.form_input.scroll.?(self.ui, surface, axis, delta);
    }
    fn symbolEvent(form: *native.Form, surface: *wire.Surface, symbol: u32, modifiers: u32, pressed: bool) bool {
        const self = active(form) orelse return true;
        return if (self.mode == .sound) self.sound.?.key(surface, symbol, modifiers, pressed) else self.form_input.symbol.?(self.ui, surface, symbol, modifiers, pressed);
    }
    /// The settings behind a form, unless closed or blocked by a dialog.
    fn active(form: *native.Form) ?*Settings {
        const self: *Settings = @ptrCast(@alignCast(form.context));
        return if (self.closed or self.window.blocked()) null else self;
    }
    fn scroll(self: *Settings, delta: f64) void {
        self.view.offset = std.math.clamp(self.view.offset + delta, 0, self.view.maxOffset());
        self.ui.relayout();
    }
    fn reveal(self: *Settings, id: usize) void {
        const r = self.ui.get(id).bounds;
        if (r.x < self.view.frame.sidebar or r.y == 6 or id == self.view.close) return;
        if (r.y < 54) self.view.offset = @max(0, self.view.offset + r.y - 54);
        if (r.y + r.height > self.view.frame.height - 16) self.view.offset += r.y + r.height - self.view.frame.height + 16;
        self.ui.relayout();
    }
    fn shortcut(self: *Settings, symbol: u32, modifiers: u32) bool {
        if (symbol == 0xffc2) {
            self.refresh();
            return true;
        }
        if ((symbol == 'f' or symbol == 'F') and modifiers & keyboard.control != 0) {
            self.showSearch();
            return true;
        }
        if (symbol == 0xff1b) {
            if (self.view.searching) {
                self.view.searching = false;
                self.ui.setText(self.view.query, "") catch {};
                self.ui.focus = null;
                if (self.network_client) |client| self.renderNetwork(client.state()) else self.ui.relayout();
                return true;
            }
            if (self.view.page == .hidden or self.view.page == .saved) {
                self.showPage(.wifi);
                return true;
            }
        }
        return false;
    }
    fn showSearch(self: *Settings) void {
        if (self.view.page == .power) return;
        self.view.searching = true;
        self.ui.relayout();
        self.ui.focusItem(self.view.query);
    }
    pub fn showPage(self: *Settings, page: network_view.Page) void {
        self.selectMode(.network);
        self.initial_page = false;
        self.view.searching = false;
        self.ui.setText(self.view.query, "") catch {};
        self.view.page = page;
        self.view.offset = 0;
        self.password.entry.?.clear();
        self.ui.focus = null;
        if (page == .power) self.view.battery = if (self.devices) |service| service.battery_state else battery.read(self.io);
        if (self.network_client) |client| self.renderNetwork(client.state()) else self.ui.relayout();
    }
    fn updateBattery(self: *Settings) void {
        self.view.battery = if (self.devices) |service| service.battery_state else battery.read(self.io);
        self.ui.relayout();
    }
    fn sensitivity(self: *Settings) void {
        const idle = self.network_operations == 0;
        self.ui.get(self.view.refresh).enabled = idle;
        self.ui.setEnabled(idle and self.network_client != null and self.network_client.?.state().available);
    }
    pub fn destroy(self: *Settings) void {
        std.debug.assert(self.closed and self.network_operations == 0 and (self.sound == null or self.sound.?.operations == 0));
        if (self.sound) |sound| sound.destroy();
        self.ui.deinit();
        self.view.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        self.row_arena.deinit();
        self.allocator.destroy(self);
    }
    fn destroyed(self: *Settings) void {
        self.closed = true;
        if (self.sound) |sound| sound.shutdown();
        if (self.network_client) |client| client.cancel(self);
        if (self.devices) |service| service.unsubscribe(&self.subscription) else if (self.network_client) |client| client.destroy();
        self.network_client = null;
    }
    pub fn refresh(self: *Settings) void {
        if (self.closed or self.network_operations != 0) return;
        if (self.view.page == .power) self.updateBattery();
        if (self.network_client) |client| {
            client.refresh();
            if (client.state().iwd_available and client.state().has_wifi) self.networkAction(.scan) else self.renderNetwork(client.state());
        } else {
            self.setMessage("Network unavailable");
            self.sensitivity();
        }
    }
    fn networkChanged(self: *Settings, client: *network.Client) void {
        if (!self.closed) self.renderNetwork(client.state());
    }
    fn networkAction(self: *Settings, command: network.Action) void {
        if (self.closed or self.network_operations != 0) return;
        const client = self.network_client orelse return self.setMessage("Network unavailable");
        self.network_operations += 1;
        self.setMessage("Working…");
        self.sensitivity();
        client.perform(command, mainloop.erase(networkDone), self);
    }
    fn networkDone(self: *Settings, result: network.Result) void {
        self.network_operations -= 1;
        if (self.closed) return;
        self.setMessage(if (result == .success) "" else result.failure);
        if (self.network_client) |client| self.renderNetwork(client.state());
        self.sensitivity();
    }
    pub fn renderNetwork(self: *Settings, state: *const network.State) void {
        var focused_path: ?[]u8 = null;
        var focused_part: enum { row, remove } = .row;
        if (self.ui.focus) |id| for (self.rows.items) |row| {
            if (id != row.item and row.remove != id) continue;
            focused_path = z(self.allocator, row.key);
            focused_part = if (row.remove == id) .remove else .row;
            break;
        };
        defer if (focused_path) |path| self.allocator.free(path);
        self.view.rows = &.{};
        self.rows.clearRetainingCapacity();
        _ = self.row_arena.reset(.retain_capacity);
        self.ui.updating = true;
        defer {
            self.ui.updating = false;
            self.view.rows = self.rows.items;
            self.ui.relayout();
            if (focused_path) |path| for (self.rows.items) |row| if (std.mem.eql(u8, row.key, path)) {
                self.ui.focusItem(switch (focused_part) {
                    .row => row.item,
                    .remove => row.remove orelse row.item,
                });
                break;
            };
        }
        self.ui.truncate(self.dynamic_start);
        self.view.available = state.available;
        self.view.radio = state.wifi_enabled;
        self.view.hardware = state.hardware_enabled;
        self.view.has_wifi = state.has_wifi;
        if (self.initial_page and state.available and (state.has_wifi or state.devices.items.len > 0)) {
            self.view.page = if (self.view.has_wifi) .wifi else .network;
            self.initial_page = false;
        }
        self.ui.get(self.view.wifi).checked = state.wifi_enabled;
        self.ui.get(self.view.wifi).enabled = state.has_wifi and state.hardware_enabled;
        self.rebuildRows(state);
        self.sensitivity();
    }
    fn addNetworkRow(self: *Settings, title: []const u8, row: network_view.Row) void {
        var next = row;
        const allocator = self.row_arena.allocator();
        next.key = allocator.dupe(u8, row.key) catch @panic("out of memory");
        next.item = self.ui.add(.button, title, "", false) catch @panic("out of memory");
        if (self.view.page == .saved) next.remove = self.ui.add(.button, "Forget", "", false) catch @panic("out of memory");
        self.rows.append(self.allocator, next) catch @panic("out of memory");
    }
    fn rebuildRows(self: *Settings, state: *const network.State) void {
        const query = self.ui.get(self.view.query).value();
        if (self.view.page == .wifi and state.iwd_available and state.wifi_enabled and state.hardware_enabled) {
            var seen: std.StringHashMap(void) = .init(self.row_arena.allocator());
            for (state.access_points.items) |ap| {
                if (ap.ssid.len == 0 or seen.contains(ap.ssid)) continue;
                seen.put(ap.ssid, {}) catch @panic("out of memory");
                if (std.ascii.findIgnoreCase(ap.title, query) == null) continue;
                self.addNetworkRow(ap.title, .{ .item = 0, .key = ap.path, .kind = .access_point, .icon = network.wifiIcon(ap.strength), .subtitle = if (ap.connected) "Connected" else "", .connected = ap.connected, .secure = ap.passwordRequired(), .strength = ap.strength });
            }
        } else if (self.view.page == .saved) {
            for (state.profiles.items) |profile| {
                if (std.ascii.findIgnoreCase(profile.title, query) == null) continue;
                self.addNetworkRow(profile.title, .{ .item = 0, .key = profile.path, .kind = .profile, .icon = "network-wireless-symbolic", .subtitle = if (profile.active) "Connected" else "", .connected = profile.active });
            }
        } else if (self.view.page == .network) {
            for (state.devices.items) |device| {
                if (device.is_wifi or std.mem.eql(u8, device.interface, "lo")) continue;
                self.addNetworkRow(device.interface, .{ .item = 0, .key = device.path, .kind = .device, .icon = "network-wired-symbolic", .subtitle = device.operational_state, .connected = device.connected });
            }
        }
        if (self.view.page == .wifi or self.view.page == .saved) std.mem.sort(network_view.Row, self.rows.items, self, lessRow);
    }
    fn lessRow(self: *Settings, left: network_view.Row, right: network_view.Row) bool {
        if (left.connected != right.connected) return left.connected;
        if (left.strength != right.strength) return left.strength > right.strength;
        return std.ascii.lessThanIgnoreCase(self.ui.get(left.item).title, self.ui.get(right.item).title);
    }
    fn fieldChanged(self: *Settings, id: usize) void {
        if (self.closed) return;
        if (id == self.view.wifi) return self.networkAction(.{ .wifi = self.ui.get(id).checked });
        if (id == self.view.query) {
            self.view.offset = 0;
            if (self.network_client) |client| self.renderNetwork(client.state()) else self.ui.relayout();
            return;
        }
    }
    fn connectHidden(self: *Settings) void {
        self.networkAction(.{ .connect = .{ .ssid = self.manual.value(), .password = self.password.value(), .hidden = true } });
        self.password.entry.?.clear();
    }
    fn forget(self: *Settings, key: []const u8) void {
        const owned_key = z(self.allocator, key);
        defer self.allocator.free(owned_key);
        const dialog = auth.Dialog.create(self.allocator, self.io, self.environ, self.loop, self.window.resources, .confirm, "Forget the selected connection and its saved credentials?", .{ .title = "Forget Connection", .role = "desktop-network-forget", .accept = "Forget", .cancel = "Cancel" }) catch return;
        defer dialog.destroy();
        dialog.window.parent = self.window;
        self.network_operations += 1;
        self.sensitivity();
        dialog.run();
        const accepted = dialog.accepted;
        self.network_operations -= 1;
        if (self.closed) return;
        self.sensitivity();
        if (accepted) self.networkAction(.{ .forget = owned_key });
    }
    fn action(self: *Settings, id: usize) void {
        if (id == self.view.sound_nav) return self.selectMode(.sound);
        if (id == self.view.close) return self.ui.close();
        if (id == self.view.wifi_nav or id == self.view.back) return self.showPage(.wifi);
        if (id == self.view.network_nav) return self.showPage(.network);
        if (id == self.view.power_nav) return self.showPage(.power);
        if (id == self.view.saved) return self.showPage(.saved);
        if (id == self.view.hidden) return self.showPage(.hidden);
        if (id == self.view.search) return self.showSearch();
        if (id == self.view.connect) return self.connectHidden();
        for (self.rows.items) |row| {
            if (row.remove == id) return self.forget(row.key);
            if (id != row.item) continue;
            switch (row.kind) {
                .access_point => if (row.connected) self.networkAction(.disconnect) else self.connectAccessPoint(row.key),
                .profile => if (row.connected) self.networkAction(.disconnect),
                .device => {},
            }
            return;
        }
        if (id == self.view.refresh) self.refresh();
    }
    fn connectAccessPoint(self: *Settings, path: []const u8) void {
        const client = self.network_client orelse return;
        const ap = client.state().ap(path) orelse return;
        if (!ap.passwordRequired()) return self.networkAction(.{ .connect = .{ .network_path = ap.path, .ssid = ap.ssid } });
        const owned_path = z(self.allocator, path);
        defer self.allocator.free(owned_path);
        const dialog = auth.Dialog.create(self.allocator, self.io, self.environ, self.loop, self.window.resources, .password, ap.title, .{ .title = "Authentication Required", .role = "desktop-network-auth", .accept = "Connect", .cancel = "Cancel" }) catch return;
        defer dialog.destroy();
        dialog.window.parent = self.window;
        self.network_operations += 1;
        self.sensitivity();
        while (true) {
            dialog.run();
            if (!dialog.accepted or (dialog.validatePassword() catch false)) break;
        }
        self.network_operations -= 1;
        if (self.closed) return;
        self.sensitivity();
        if (dialog.accepted) if (self.network_client) |current| if (current.state().ap(owned_path)) |point| {
            self.networkAction(.{ .connect = .{ .network_path = point.path, .ssid = point.ssid, .password = dialog.entry.?.buffer.value() } });
        };
    }
};

pub const Service = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    resources: *Resources,
    windows: std.ArrayList(*Settings) = .empty,
    devices: ?*devices.Service = null,
    pub fn show(self: *Service, mode: Mode) !void {
        self.reap();
        for (self.windows.items) |settings| {
            if (!settings.closed) {
                settings.selectMode(mode);
                settings.ui.show();
                return;
            }
        }
        try self.windows.ensureUnusedCapacity(self.allocator, 1);
        const settings = Settings.create(self.allocator, self.io, self.environ, self.loop, self.resources, mode, self.devices);
        self.windows.appendAssumeCapacity(settings);
    }

    pub fn reap(self: *Service) void {
        var i: usize = 0;
        while (i < self.windows.items.len) {
            const settings = self.windows.items[i];
            if (settings.closed and settings.network_operations == 0 and (settings.sound == null or settings.sound.?.operations == 0)) {
                _ = self.windows.orderedRemove(i);
                settings.destroy();
            } else i += 1;
        }
    }

    pub fn deinit(self: *Service) void {
        for (self.windows.items) |settings| if (!settings.closed) settings.ui.close();
        while (self.windows.items.len > 0) {
            self.reap();
            if (self.windows.items.len > 0) _ = self.loop.iteration(true);
        }
        self.windows.deinit(self.allocator);
    }
};
