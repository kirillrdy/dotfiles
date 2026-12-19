//! Native Wayland quick-settings popup with asynchronous desktop service controls.
const std = @import("std");
const keyboard = @import("desktop-keyboard.zig");
const mainloop = @import("desktop-loop");
const wire = @import("desktop-surface.zig");
const popup = @import("desktop-popup.zig");
const Tooltip = @import("desktop-panel-view.zig").Tooltip;
const devices = @import("desktop-devices.zig");
const audio = @import("desktop-audio.zig");
const battery_backend = @import("desktop-battery.zig");
const backlight = @import("desktop-backlight.zig");
const network_backend = @import("desktop-network.zig");
const session = struct {
    //! Asynchronous logind actions. Result messages are valid for the callback only.
    const dbus = @import("dbus");
    const dbus_loop = @import("desktop-dbus-loop.zig");
    const name = "org.freedesktop.login1";
    const path = "/org/freedesktop/login1";
    const manager = name ++ ".Manager";

    const Action = enum { @"suspend", reboot, poweroff, logout };
    const Result = union(enum) { success, cancelled, failure: []const u8 };

    fn perform(environ: *const std.process.Environ.Map, allocator: std.mem.Allocator, loop: *mainloop.MainLoop, action: Action, controls: *Controls) ?*Job {
        const job = allocator.create(Job) catch {
            controls.sessionDone(.{ .failure = "Could not allocate session action" });
            return null;
        };
        job.* = .{ .allocator = allocator, .environ = environ, .loop = loop, .action = action, .controls = controls };
        if (action == .logout) {
            if (environ.get("XDG_SESSION_ID")) |id| {
                if (id.len != 0) job.session_id = allocator.dupe(u8, id) catch {
                    allocator.destroy(job);
                    controls.sessionDone(.{ .failure = "Could not allocate session ID" });
                    return null;
                };
            }
        }
        loop.later(&job.idle, job, Job.start);
        return job;
    }

    const Job = struct {
        allocator: std.mem.Allocator,
        environ: *const std.process.Environ.Map,
        loop: *mainloop.MainLoop,
        action: Action,
        idle: u32 = 0,
        cancelled: bool = false,
        controls: *Controls,
        source: ?*dbus_loop.Source = null,
        serial: u32 = 0,
        session_id: ?[]u8 = null,
        stage: enum { capability, session, action } = .capability,
        message: [512]u8 = @splat(0),

        fn cancel(self: *Job) void {
            if (self.cancelled) return;
            self.cancelled = true;
            self.loop.cancel(&self.idle);
            self.loop.later(&self.idle, self, finishCancelled);
        }
        fn finish(self: *Job, result: Result) void {
            self.loop.cancel(&self.idle);
            if (self.source) |source| {
                source.connection.cancel(self.serial);
                dbus_loop.release(source);
            }
            self.controls.sessionDone(result);
            if (self.session_id) |id| self.allocator.free(id);
            self.allocator.destroy(self);
        }
        fn fail(self: *Job, comptime format: []const u8, args: anytype) void {
            const text = std.fmt.bufPrint(&self.message, format, args) catch "Session action failed";
            self.finish(.{ .failure = text });
        }
        fn finishCancelled(self: *Job) void {
            self.finish(.cancelled);
        }
        fn start(self: *Job) void {
            self.source = dbus_loop.acquire(self.allocator, self.loop.io, self.environ, self.loop, .system) catch |err| return self.fail("Could not connect to the system bus: {s}", .{@errorName(err)});
            if (self.action == .logout) {
                if (self.session_id) |id| {
                    self.stage = .action;
                    self.call(path, manager, "TerminateSession", .{@as([]const u8, id)}, 5000);
                } else {
                    self.stage = .session;
                    self.call(path, manager, "GetSessionByPID", .{@as(u32, @intCast(std.os.linux.getpid()))}, 5000);
                }
            } else {
                self.call(path, manager, switch (self.action) {
                    .@"suspend" => "CanSuspend",
                    .reboot => "CanReboot",
                    .poweroff => "CanPowerOff",
                    .logout => unreachable,
                }, .{}, 5000);
            }
        }
        fn call(self: *Job, object: []const u8, interface: []const u8, method: []const u8, args: anytype, timeout: u32) void {
            const connection = self.source.?.connection;
            self.serial = connection.call(.{ .destination = name, .path = object, .interface = interface, .member = method }, args, timeout, mainloop.erase(replied), self) catch |err| return self.fail("Could not call {s}: {s}", .{ method, @errorName(err) });
        }
        fn replied(self: *Job, reply: dbus.Reply) void {
            const message = switch (reply) {
                .ok => |value| value,
                .failed => |failure| return self.fail("{s}: {s}", .{ failure.name, failure.text }),
            };
            if (self.cancelled) return self.finish(.cancelled);
            switch (self.stage) {
                .action => self.finish(.success),
                .session => {
                    const found = message.read(struct { dbus.ObjectPath }) catch return self.fail("Unexpected reply to GetSessionByPID", .{});
                    self.stage = .action;
                    self.call(found[0].value, name ++ ".Session", "Terminate", .{}, 5000);
                },
                .capability => {
                    const value = message.read(struct { []const u8 }) catch return self.fail("Unexpected reply to the capability query", .{});
                    const capability = value[0];
                    if (!std.mem.eql(u8, capability, "yes") and !std.mem.eql(u8, capability, "challenge")) {
                        self.finish(.{ .failure = if (std.mem.eql(u8, capability, "na")) "This power action is not supported" else if (std.mem.eql(u8, capability, "no")) "This power action is not permitted" else "This power action is inhibited or unavailable" });
                        return;
                    }
                    self.stage = .action;
                    self.call(path, manager, switch (self.action) {
                        .@"suspend" => "Suspend",
                        .reboot => "Reboot",
                        .poweroff => "PowerOff",
                        .logout => unreachable,
                    }, .{true}, 120000);
                },
            }
        }
    };
};
const auth = @import("desktop-auth-dialog.zig");
const native = @import("desktop-quick-settings-view.zig");
const Resources = @import("desktop-resources.zig").Resources;
const widgets = @import("desktop-widgets.zig");
const Module = widgets.Module;
pub const Target = native.Target;
const power_backend = @import("desktop-power.zig");
const notifications = @import("desktop-notifications.zig");
fn dndSubtitle(buffer: []u8, zone: *const @import("desktop-datetime.zig").Zone, deadline: i64, now: i64) []const u8 {
    const DateTime = @import("desktop-datetime.zig").DateTime;
    const end = DateTime.fromUnix(zone, deadline) catch return "";
    const today = DateTime.fromUnix(zone, now) catch return "";
    return end.format(buffer, if (end.sameDay(today)) "Until %H:%M" else "Until %a %H:%M") catch "";
}
fn unixNow(io: std.Io) i64 {
    return @divFloor(std.Io.Clock.real.now(io).toMicroseconds(), std.time.us_per_s);
}
pub const Controls = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    popup: popup.Host = undefined,
    tooltip: Tooltip = .{},
    view: native.View,
    network_paths: [8]?[]u8 = @splat(null),
    module: ?*Module = null,
    devices: *devices.Service,
    owns_devices: bool = false,
    subscription: devices.Subscriber = undefined,
    dnd_until: i64 = 0,
    timer: u32 = 0,
    volume_timer: u32 = 0,
    brightness_timer: u32 = 0,
    dead: bool = false,
    refs: usize = 1,
    session_busy: bool = false,
    session_job: ?*session.Job = null,
    dialog: ?*auth.Dialog = null,
    dialog_power: bool = false,
    dialog_value: ?[]u8 = null,
    end_session: ?session.Action = null,
    end_session_seconds: u32 = 0,
    end_session_timer: u32 = 0,
    power_choices: [3]auth.native.Choice = .{
        .{ .label = "Performance" }, .{ .label = "Balanced" }, .{ .label = "Power Saver" },
    },

    pub fn redraw(self: *Controls) void {
        if (self.dead) return;
        self.view.layout();
        self.popup.redraw();
    }
    pub fn setMessage(self: *Controls, message: []const u8) void {
        self.view.model.message.set(message);
        self.redraw();
    }
    pub fn setPowerState(self: *Controls, state: power_backend.State) void {
        self.view.model.power_state = state;
        self.syncPowerDialog();
        self.redraw();
    }
    fn selectProfile(self: *Controls, index: usize) void {
        if (self.dead or !self.view.model.power_state.available[index]) return;
        if (self.module) |module| widgets.native_profile_selected(module, index);
    }
    pub fn activate(self: *Controls, target: native.Target) void {
        if (self.dead or !self.view.enabled(target)) return;
        switch (target) {
            .battery, .profiles => self.view.submenu = if (self.view.submenu == .profiles) .none else .profiles,
            .network => {
                self.view.submenu = if (self.view.submenu == .network) .none else .network;
                if (self.view.submenu == .network) self.networkAction(.scan);
            },
            .power => self.view.submenu = if (self.view.submenu == .power) .none else .power,
            .wifi => self.networkAction(.{ .wifi = !self.view.model.wifi_enabled }),
            .profile_toggle => self.selectProfile(if (self.view.model.power_state.active == .balanced) 2 else 1),
            .profile0, .profile1, .profile2 => self.selectProfile(@backingInt(target) - @backingInt(native.Target.profile0)),
            .dnd => self.setDnd(!self.view.model.dnd, null),
            .dnd_menu => self.view.submenu = if (self.view.submenu == .dnd) .none else .dnd,
            .dnd0, .dnd1, .dnd2, .dnd3, .dnd_forever => {
                self.setDnd(true, if (target == .dnd_forever) null else native.dnd_durations[@backingInt(target) - @backingInt(native.Target.dnd0)]);
                self.view.submenu = .none;
                if (self.view.keyboard_focus) self.view.focus = .dnd_menu;
            },
            .mute => self.audioAction(.toggle),
            .sound => self.open(.{ .settings = .sound }),
            .settings, .network_settings => self.open(.{ .settings = .network }),
            .lock => self.open(.lock),
            .screenshot => {
                self.hide();
                self.refs += 1;
                _ = self.loop.timeout(200, self, screenshot);
            },
            .power_settings => self.powerSettings(),
            .network0, .network1, .network2, .network3, .network4, .network5, .network6, .network7 => self.connectNetwork(@backingInt(target) - @backingInt(native.Target.network0)),
            .suspend_action => {
                self.hide();
                self.sessionAction(.@"suspend");
            },
            .reboot => self.confirmAction(.reboot),
            .poweroff => self.confirmAction(.poweroff),
            .logout => self.confirmAction(.logout),
            else => {},
        }
        self.redraw();
        if (self.view.keyboard_focus and (target == .network or target == .profiles or target == .power or target == .battery or target == .dnd_menu) and self.view.submenu != .none) {
            for (self.view.items[0..self.view.item_count]) |entry| if (entry.row and entry.enabled) {
                self.view.focus = entry.target;
                break;
            };
        }
    }
    pub fn setSlider(self: *Controls, target: native.Target, value: f64) void {
        if (self.dead or !self.view.enabled(target) or !std.math.isFinite(value)) return;
        const percent = std.math.clamp(value, if (target == .brightness) @as(f64, 1) else @as(f64, 0), 100);
        if ((target == .volume and self.view.model.volume == percent) or (target == .brightness and self.view.model.brightness == percent)) return;
        switch (target) {
            .volume => {
                self.view.model.volume = percent;
                self.loop.after(&self.volume_timer, 75, self, writeVolume);
            },
            .brightness => {
                self.view.model.brightness = percent;
                self.loop.after(&self.brightness_timer, 75, self, writeBrightness);
            },
            else => return,
        }
        self.redraw();
    }
    fn showTooltip(self: *Controls) bool {
        self.tooltip.show();
        self.redraw();
        return false;
    }
    fn draw(self: *Controls, target: wire.Pixels) void {
        if (self.dead) return;
        self.paint(target) catch |err| std.log.err("quick-settings render: {s}", .{@errorName(err)});
    }
    fn paint(self: *Controls, target: wire.Pixels) !void {
        const factor = self.popup.surface.?.buffer_scale;
        self.view.layout();
        try self.view.paint(self.allocator, try self.popup.canvas(self.view.width, self.view.height), factor);
        try self.popup.blit(target);
        try self.tooltip.paint(self.allocator, target, &self.view.renderer, factor);
    }
    pub fn pointerButton(self: *Controls, pressed: bool, x: f64, y: f64) void {
        if (self.dead) return;
        self.tooltip.hide(self.loop);
        if (pressed) {
            self.view.keyboard_focus = false;
            self.view.hover = self.view.hit(x, y);
            self.view.pressed = self.view.hover;
            self.view.focus = self.view.hover;
            if (native.View.slider(self.view.pressed)) self.setSlider(self.view.pressed, self.view.sliderValue(self.view.pressed, x));
        } else {
            const target = self.view.pressed;
            self.view.pressed = .none;
            if (native.View.slider(target) and self.view.enabled(target)) self.setSlider(target, self.view.sliderValue(target, x)) else if (target != .none and target == self.view.hit(x, y)) self.activate(target);
        }
        self.redraw();
    }
    fn button(self: *Controls, _: *wire.Surface, code: u32, pressed: bool, x: f64, y: f64) void {
        if (!self.popup.acceptButton(code, pressed, x, y)) return;
        const local = self.popup.point(x, y);
        self.pointerButton(pressed, local.x, local.y);
    }
    pub fn pointerMotion(self: *Controls, x: f64, y: f64) void {
        if (self.dead) return;
        const previous = self.view.hover;
        self.view.hover = self.view.hit(x, y);
        if (native.View.slider(self.view.pressed)) {
            self.setSlider(self.view.pressed, self.view.sliderValue(self.view.pressed, x));
        } else if (previous != self.view.hover) {
            self.redraw();
        }
    }
    fn motion(self: *Controls, _: *wire.Surface, x: f64, y: f64) void {
        if (!self.popup.active()) return;
        const previous_hover = self.view.hover;
        const tooltip_was_visible = self.tooltip.visible;
        self.tooltip.hide(self.loop);
        const local = self.popup.point(x, y);
        if (self.popup.contains(x, y) or native.View.slider(self.view.pressed)) {
            self.pointerMotion(local.x, local.y);
        } else if (self.view.hover != .none) {
            self.view.hover = .none;
            self.redraw();
        }
        const tooltip: ?[]const u8 = switch (self.view.hover) {
            .battery, .profiles, .profile_toggle => "Power Mode",
            .screenshot => "Take Screenshot",
            .settings => "Settings",
            .lock => "Lock Screen",
            .power => "Power Off Menu",
            .mute => if (self.view.model.muted) "Unmute" else "Mute",
            .volume => "Volume",
            .sound => "Sound Settings",
            .brightness => "Brightness",
            .network => "Wi-Fi Networks",
            .wifi => "Wi-Fi",
            .dnd => "Do Not Disturb",
            .dnd_menu => "Pause Notifications",
            else => null,
        };
        self.tooltip.update(self.allocator, self.loop, x, y, tooltip, !native.View.slider(self.view.pressed), self, showTooltip);
        if (tooltip_was_visible and previous_hover == self.view.hover) self.redraw();
    }
    fn leave(self: *Controls, _: *wire.Surface) void {
        self.view.hover = .none;
        self.tooltip.hide(self.loop);
        self.redraw();
    }
    fn key(self: *Controls, _: *wire.Surface, symbol: u32, modifiers: u32, pressed: bool) bool {
        return !pressed or self.handleKey(symbol, modifiers);
    }
    pub fn handleKey(self: *Controls, symbol: u32, modifiers: u32) bool {
        if (self.dead or self.popup.close_idle != 0) return false;
        self.tooltip.hide(self.loop);
        self.view.pressed = .none;
        if (symbol == 0xff1b) {
            if (self.view.submenu != .none) {
                self.view.focus = switch (self.view.submenu) {
                    .network => .network,
                    .profiles => .profiles,
                    .power => .power,
                    .dnd => .dnd_menu,
                    .none => unreachable,
                };
                self.view.submenu = .none;
            } else {
                self.popup.requestHide();
                return true;
            }
        } else if (symbol == 0xff09 or symbol == 0xfe20 or symbol == 0xff52 or symbol == 0xff54) {
            self.view.stepFocus(symbol == 0xfe20 or symbol == 0xff52 or (symbol == 0xff09 and modifiers & keyboard.shift != 0));
        } else if (native.View.slider(self.view.focus) and (symbol == 0xff51 or symbol == 0xff53 or symbol == 0xff50 or symbol == 0xff57)) {
            const value = if (self.view.focus == .volume) self.view.model.volume.? else self.view.model.brightness.?;
            self.setSlider(self.view.focus, if (symbol == 0xff50) 0 else if (symbol == 0xff57) 100 else value + (if (symbol == 0xff51) @as(f64, -5) else @as(f64, 5)));
        } else if (symbol == 0x20 or symbol == 0xff0d or symbol == 0xff8d) self.activate(self.view.focus) else return false;
        self.view.keyboard_focus = true;
        self.redraw();
        return true;
    }
    fn scroll(self: *Controls, _: *wire.Surface, axis: u32, amount: f64) void {
        if (!self.popup.active() or axis != 0 or !self.popup.contains(self.tooltip.x, self.tooltip.y)) return;
        const local = self.popup.point(self.tooltip.x, self.tooltip.y);
        const target = self.view.hit(local.x, local.y);
        if (!native.View.slider(target)) return;
        const value = if (target == .volume) self.view.model.volume.? else self.view.model.brightness.?;
        self.setSlider(target, value - (amount / 12) * 5);
    }

    pub fn createWithDevices(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, shared: ?*devices.Service) *Controls {
        const self = allocator.create(Controls) catch @panic("out of memory");
        self.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .view = .{ .resources = resources, .renderer = .{ .resources = resources } }, .devices = shared orelse (devices.Service.create(allocator, io, environ, loop) catch @panic("out of memory")), .owns_devices = shared == null };
        self.popup = .{
            .allocator = allocator,
            .io = io,
            .environ = environ,
            .loop = loop,
            .context = self,
            .namespace = "desktop-quick-settings",
            .paint = mainloop.erase(draw),
            .input = .{ .motion = mainloop.erase(motion), .button = mainloop.erase(button), .leave = mainloop.erase(leave), .symbol = mainloop.erase(key), .scroll = mainloop.erase(scroll) },
            .dismiss = mainloop.erase(hide),
        };
        self.syncPreferences();
        if (self.dnd_until != 0 and unixNow(self.io) >= self.dnd_until) self.setDnd(false, null);
        self.subscription = .{ .context = self, .changed = mainloop.erase(deviceChanged) };
        self.devices.subscribe(&self.subscription);
        self.timer = loop.timeout(5 * 1000, self, refreshTimer);
        self.redraw();
        return self;
    }
    fn syncPreferences(self: *Controls) void {
        if (self.loop.getShared(notifications.Service, notifications.Service.shared_key)) |service| self.view.model.dnd = !service.bannersEnabled();
        var buffer: [64]u8 = undefined;
        self.view.model.dnd_subtitle.set(if (self.dnd_until != 0) dndSubtitle(&buffer, self.view.resources.localZone(), self.dnd_until, unixNow(self.io)) else "");
        self.redraw();
    }
    fn setDnd(self: *Controls, enabled: bool, duration: ?i64) void {
        self.dnd_until = if (enabled) if (duration) |seconds| unixNow(self.io) + seconds else 0 else 0;
        self.view.model.dnd = enabled;
        if (self.loop.getShared(notifications.Service, notifications.Service.shared_key)) |service| service.setBannersEnabled(!enabled);
        self.syncPreferences();
    }
    fn dialogError(self: *Controls, err: anyerror) void {
        std.log.err("quick-settings dialog: {s}", .{@errorName(err)});
        self.setMessage("Could not open dialog. Please try again.");
    }
    fn syncPowerDialog(self: *Controls) void {
        for (&self.power_choices, 0..) |*choice, i| {
            choice.enabled = self.view.model.power_state.available[i];
            choice.selected = if (self.view.model.power_state.active) |active| @backingInt(active) == i else false;
        }
        if (self.dialog_power) if (self.dialog) |dialog| {
            if (dialog.view.focus != .accept and !dialog.view.choiceEnabled(dialog.view.focus)) dialog.focus(.accept);
            dialog.window.redraw();
        };
    }
    fn powerSettings(self: *Controls) void {
        if (self.dialog) |dialog| {
            dialog.window.show() catch {};
            return;
        }
        self.syncPowerDialog();
        self.hide();
        const dialog = auth.Dialog.create(self.allocator, self.io, self.environ, self.loop, self.view.resources, .information, "Choose a power mode.", .{
            .title = "Power Mode",
            .role = "desktop-power-settings",
            .choices = &self.power_choices,
        }) catch |err| return self.dialogError(err);
        self.dialog = dialog;
        self.dialog_power = true;
        dialog.choice_context = self;
        dialog.choice_selected = mainloop.erase(selectProfile);
        self.refs += 1;
        dialog.onResponse(self, closeDialog);
    }
    fn closeDialog(self: *Controls) void {
        const dialog = self.dialog orelse return;
        self.dialog = null;
        self.dialog_power = false;
        self.end_session = null;
        self.loop.cancel(&self.end_session_timer);
        dialog.destroy();
        if (self.dialog_value) |value| self.allocator.free(value);
        self.dialog_value = null;
        self.release();
    }

    fn open(self: *Controls, action: @import("desktop-command.zig").Action) void {
        self.hide();
        @import("desktop-command.zig").run(self.allocator, self.io, self.environ, self.loop, action);
    }
    pub fn show(self: *Controls, global_x: i32, global_y: i32) !void {
        if (self.dead) return;
        try self.popup.prepare(global_x, global_y);
        self.refresh();
        self.view.layout();
        self.view.focus = .none;
        self.view.stepFocus(false);
        self.popup.place(self.view.width, self.view.height);
        try self.popup.show();
    }
    pub fn hide(self: *Controls) void {
        self.tooltip.hide(self.loop);
        self.view.submenu = .none;
        self.view.pressed = .none;
        self.view.hover = .none;
        self.view.focus = .none;
        self.popup.hide();
        self.redraw();
    }
    fn refreshTimer(self: *Controls) bool {
        if (!self.dead) if (self.dnd_until != 0 and unixNow(self.io) >= self.dnd_until) self.setDnd(false, null);
        if (self.popup.visible) self.refresh();
        return true;
    }
    pub fn refresh(self: *Controls) void {
        if (self.dead) return;
        self.syncPreferences();
        self.refreshBrightness();
        if (self.devices.network_client) |client| self.renderNetwork(client.state());
    }

    fn writeVolume(self: *Controls) void {
        if (self.view.model.volume) |value| self.audioAction(.{ .volume = value });
    }
    fn writeBrightness(self: *Controls) void {
        const wanted = @max(1, self.view.model.brightness orelse return);
        if (backlight.set(self.io, wanted)) |device| {
            self.setMessage("");
            if (self.view.pressed != .brightness) self.view.model.brightness = device.percent();
        } else |err| {
            if (err == error.NoBacklight or err == error.BacklightUnavailable) {
                self.view.model.brightness = null;
            } else {
                self.setMessage("Brightness change failed");
                if (backlight.read(self.io)) |device| self.view.model.brightness = device.percent() else |_| {}
            }
        }
        self.redraw();
    }
    fn refreshBrightness(self: *Controls) void {
        if (self.dead) return;
        if (backlight.read(self.io)) |device| {
            if (self.brightness_timer == 0 and self.view.pressed != .brightness) self.view.model.brightness = device.percent();
            if (self.view.model.brightness == null) self.view.model.brightness = device.percent();
        } else |err| {
            if (err == error.NoBacklight or err == error.BacklightUnavailable) self.view.model.brightness = null else self.setMessage("Brightness unavailable");
        }
        self.redraw();
    }
    pub fn sessionAction(self: *Controls, action: session.Action) void {
        if (self.dead or self.session_busy) return;
        self.session_busy = true;
        self.view.model.session_busy = true;
        self.redraw();
        self.refs += 1;
        self.session_job = session.perform(self.environ, self.allocator, self.loop, action, self);
    }
    pub fn sessionDone(self: *Controls, result: session.Result) void {
        defer self.release();
        self.session_job = null;
        self.session_busy = false;
        if (self.dead) return;
        self.view.model.session_busy = false;
        self.redraw();
        switch (result) {
            .success => self.setMessage(""),
            .failure => |message| self.setMessage(message),
            .cancelled => {},
        }
    }
    fn deviceChanged(self: *Controls, service: *devices.Service, event: devices.Event) void {
        if (self.dead) return;
        switch (event) {
            .audio => if (service.audio_service) |backend| audioChanged(self, backend),
            .network => if (service.network_client) |client| self.renderNetwork(client.state()),
            .battery => batteryChanged(self, service.battery_state),
        }
    }
    fn networkAction(self: *Controls, action: network_backend.Action) void {
        if (self.dead) return;
        const client = self.devices.network_client orelse return;
        self.refs += 1;
        client.perform(action, mainloop.erase(networkDone), self);
    }
    fn networkDone(self: *Controls, result: network_backend.Result) void {
        defer self.release();
        if (self.dead) return;
        switch (result) {
            .success => self.setMessage(""),
            .failure => |message| self.setMessage(message),
        }
    }
    pub fn renderNetwork(self: *Controls, state: *const network_backend.State) void {
        const focused_path = if (@backingInt(self.view.focus) >= @backingInt(Target.network0) and @backingInt(self.view.focus) <= @backingInt(Target.network7)) self.network_paths[@backingInt(self.view.focus) - @backingInt(Target.network0)] else null;
        const restore_focus = if (focused_path) |path| self.allocator.dupe(u8, path) catch @panic("out of memory") else null;
        defer if (restore_focus) |path| self.allocator.free(path);
        if (restore_focus != null) self.view.focus = .none;
        const model = &self.view.model;
        model.wifi_enabled = state.wifi_enabled;
        model.wifi_sensitive = state.available and state.hardware_enabled;
        model.network_title.set(if (!state.available) "Unavailable" else if (!state.hardware_enabled) "Hardware Blocked" else if (!state.wifi_enabled) "Off" else "Not Connected");
        if (@backingInt(self.view.pressed) >= @backingInt(native.Target.network0) and @backingInt(self.view.pressed) <= @backingInt(native.Target.network7)) self.view.pressed = .none;
        self.clearNetworks();
        for (state.access_points.items, 0..) |ap, index| {
            if (ap.connected) model.network_title.set(ap.title);
            if (model.network_count == 8 or ap.ssid.len == 0) continue;
            var duplicate = false;
            for (state.access_points.items[0..index]) |previous| if (std.mem.eql(u8, previous.ssid, ap.ssid)) {
                duplicate = true;
            };
            if (duplicate) continue;
            const i = model.network_count;
            self.network_paths[i] = self.allocator.dupe(u8, ap.path) catch @panic("out of memory");
            if (restore_focus) |path| if (std.mem.eql(u8, path, ap.path)) {
                self.view.focus = @fromBackingInt(@intCast(@backingInt(Target.network0) + i));
            };
            model.networks[i] = .{ .connected = ap.connected, .secure = ap.passwordRequired(), .icon = network_backend.wifiIcon(ap.strength) };
            model.networks[i].title.set(ap.title);
            model.network_count += 1;
        }
        self.redraw();
    }
    fn clearNetworks(self: *Controls) void {
        for (&self.network_paths) |*path| {
            if (path.*) |value| self.allocator.free(value);
            path.* = null;
        }
        self.view.model.network_count = 0;
    }
    fn audioChanged(self: *Controls, service: *audio.Service) void {
        if (self.dead) return;
        if (service.state(.output)) |state| {
            if (self.volume_timer == 0 and self.view.pressed != .volume) self.view.model.volume = state.percent;
            self.view.model.muted = state.muted;
        } else self.view.model.volume = null;
        self.redraw();
    }
    fn audioAction(self: *Controls, change: audio.Change) void {
        if (self.dead) return;
        const service = self.devices.audio_service orelse return;
        self.refs += 1;
        service.apply(.output, change, mainloop.erase(audioDone), self);
    }
    fn audioDone(self: *Controls, result: audio.Result) void {
        defer self.release();
        if (self.dead) return;
        switch (result) {
            .value => if (self.devices.audio_service) |service| audioChanged(self, service),
            .failure => |err| self.setMessage(@errorName(err)),
        }
    }
    fn batteryChanged(self: *Controls, state: battery_backend.State) void {
        if (self.dead) return;
        if (state.visible()) {
            var buffer: [100]u8 = undefined;
            self.view.model.battery.set(std.fmt.bufPrint(&buffer, "{d:.0}%", .{state.percent}) catch "");
            self.view.model.battery_icon.set(state.icon(&buffer) catch "battery-symbolic");
        } else self.view.model.battery.set("");
        self.redraw();
    }
    fn connectNetwork(self: *Controls, index: usize) void {
        const path = self.network_paths[index] orelse return;
        const client = self.devices.network_client orelse return;
        const ap = client.state().ap(path) orelse return;
        if (!ap.passwordRequired()) return self.networkAction(.{ .connect = .{ .network_path = ap.path, .ssid = ap.ssid } });
        if (self.dialog) |dialog| {
            dialog.window.show() catch {};
            return;
        }
        self.hide();
        const dialog = auth.Dialog.create(self.allocator, self.io, self.environ, self.loop, self.view.resources, .password, ap.title, .{
            .title = "Authentication Required",
            .role = "desktop-network-auth",
            .accept = "Connect",
        }) catch |err| return self.dialogError(err);
        self.dialog = dialog;
        self.dialog_value = self.allocator.dupe(u8, path) catch @panic("out of memory");
        self.refs += 1;
        dialog.onResponse(self, networkConfirmed);
    }
    fn networkConfirmed(self: *Controls, accepted: bool) void {
        const dialog = self.dialog.?;
        const ssid = self.dialog_value.?;
        if (!self.dead and accepted) {
            if (!(dialog.validatePassword() catch {
                self.closeDialog();
                return;
            })) return;
            if (self.devices.network_client) |client| if (client.state().ap(ssid)) |ap| {
                self.networkAction(.{ .connect = .{ .network_path = ap.path, .ssid = ap.ssid, .password = dialog.entry.?.buffer.value() } });
            };
        }
        self.closeDialog();
    }

    fn screenshot(self: *Controls) bool {
        if (!self.dead) @import("desktop-command.zig").run(self.allocator, self.io, self.environ, self.loop, .screenshot);
        self.release();
        return false;
    }
    const end_session_timeout = 60;
    fn endSessionTitle(action: session.Action) []const u8 {
        return switch (action) {
            .reboot => "Restart",
            .poweroff => "Power Off",
            .logout => "Log Out",
            .@"suspend" => "Suspend",
        };
    }
    fn endSessionDescription(buffer: []u8, action: session.Action, seconds: u32) []const u8 {
        const unit = if (seconds == 1) "second" else "seconds";
        return (switch (action) {
            .reboot => std.fmt.bufPrint(buffer, "The system will restart automatically in {d} {s}.", .{ seconds, unit }),
            .poweroff => std.fmt.bufPrint(buffer, "The system will power off automatically in {d} {s}.", .{ seconds, unit }),
            .logout => std.fmt.bufPrint(buffer, "You will be logged out automatically in {d} {s}.", .{ seconds, unit }),
            .@"suspend" => std.fmt.bufPrint(buffer, "The system will suspend automatically in {d} {s}.", .{ seconds, unit }),
        }) catch unreachable;
    }
    fn confirmAction(self: *Controls, action: session.Action) void {
        if (self.session_busy) return;
        if (self.dialog) |dialog| {
            dialog.window.show() catch {};
            return;
        }
        self.hide();
        var buffer: [96]u8 = undefined;
        const title = endSessionTitle(action);
        const dialog = auth.Dialog.create(self.allocator, self.io, self.environ, self.loop, self.view.resources, .confirm, endSessionDescription(&buffer, action, end_session_timeout), .{
            .title = title,
            .role = "desktop-session-confirm",
            .accept = title,
            .cancel = "Cancel",
        }) catch |err| return self.dialogError(err);
        self.dialog = dialog;
        self.end_session = action;
        self.end_session_seconds = end_session_timeout;
        self.end_session_timer = self.loop.timeout(1000, self, endSessionTick);
        self.refs += 1;
        dialog.focus(.accept);
        dialog.onResponse(self, confirmed);
    }
    fn endSessionTick(self: *Controls) bool {
        const dialog = self.dialog orelse {
            self.end_session_timer = 0;
            return false;
        };
        self.end_session_seconds -|= 1;
        if (self.end_session_seconds == 0) {
            self.end_session_timer = 0;
            dialog.respond(true);
            return false;
        }
        var buffer: [96]u8 = undefined;
        dialog.setPrompt(endSessionDescription(&buffer, self.end_session.?, self.end_session_seconds)) catch {};
        return true;
    }
    fn confirmed(self: *Controls, accepted: bool) void {
        if (accepted and !self.dead) if (self.end_session) |action| self.sessionAction(action);
        self.closeDialog();
    }
    pub fn deinit(self: *Controls) void {
        self.dead = true;
        self.popup.deinit();
        self.tooltip.hide(self.loop);
        if (self.devices.network_client) |client| client.cancel(self);
        if (self.devices.audio_service) |service| service.cancel(self);
        if (self.session_job) |job| {
            self.session_job = null;
            job.cancel();
        }
        self.devices.unsubscribe(&self.subscription);
        if (self.owns_devices) self.devices.destroy();
        if (self.dialog) |dialog| dialog.respond(false);
        _ = self.loop.remove(self.timer);
        self.loop.cancel(&self.volume_timer);
        self.loop.cancel(&self.brightness_timer);
        self.release();
    }
    fn release(self: *Controls) void {
        self.refs -= 1;
        if (self.refs == 0) {
            self.clearNetworks();
            self.tooltip.deinit(self.allocator, self.loop);
            self.view.deinit(self.allocator);
            self.allocator.destroy(self);
        }
    }
};

test "timed Do Not Disturb subtitles name the weekday only past today" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const DateTime = @import("desktop-datetime.zig").DateTime;
    var buffer: [64]u8 = undefined;
    var zone: @import("desktop-datetime.zig").Zone = .load(std.testing.allocator, std.testing.io, &environ);
    defer zone.deinit();
    const noon = try DateTime.now(std.testing.io, &zone);
    const start = unixNow(std.testing.io) - @as(i64, noon.second) + 12 * 3600;
    try std.testing.expectEqualStrings("Until 13:30", dndSubtitle(&buffer, &zone, start + 90 * 60, start));
    const later = dndSubtitle(&buffer, &zone, start + 24 * 3600, start);
    try std.testing.expect(std.mem.startsWith(u8, later, "Until ") and later.len > "Until 12:00".len);
}
