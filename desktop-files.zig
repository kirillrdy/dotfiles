//! Minimal file manager: one folder as a grid of icons. Enter or a double click
//! opens a folder in place or a file with its default application; a right click
//! offers every application for the file and Move to Trash; Delete trashes the
//! file under the cursor; Backspace goes up.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const form = @import("desktop-form.zig");
const files = @import("desktop-file-list.zig");
const prefs = @import("desktop-preferences-view.zig");
const raster = @import("desktop-raster.zig");
const keyboard = @import("desktop-keyboard.zig");
const mainloop = @import("desktop-loop.zig");
const paths = @import("desktop-paths.zig");
const appinfo = @import("desktop-appinfo.zig");
const Resources = @import("desktop-resources.zig").Resources;
const trash = @import("desktop-trash.zig");
const Watcher = @import("desktop-watch.zig").Watcher;
const fileIcon = @import("desktop-portal-file-chooser.zig").Dialog.fileIcon;
const Rect = form.Rect;

const header = 46;
const row_height = 36;
const menu_width = 240;
const cell_width = 112;
const cell_height = 124;
const icon_size = 64;
// Cells past the viewport own no form controls; scrolling re-creates them.
const window_cells = 1024;
/// Bursts of changes, such as a download being written, relist once.
const refresh_delay_ms = 200;

const Browser = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    ui: *form.Form,
    up: usize,
    close: usize,
    rows_start: usize,
    /// The first "open with" menu item, after the rows, while the menu is open.
    menu_start: ?usize = null,
    menu_apps: []*appinfo.App = &.{},
    menu_path: ?[:0]u8 = null,
    /// The row the menu was opened on, and its Move to Trash item.
    menu_ordinal: usize = 0,
    menu_trash: usize = 0,
    menu_x: f64 = 0,
    menu_y: f64 = 0,
    menu_rect: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    folder: [:0]u8,
    listing: ?*files.Scan = null,
    pending: ?*files.Scan = null,
    /// Indices into the listing's entries that are shown, in order.
    shown: std.ArrayList(usize) = .empty,
    /// The first rendered entry, the start of a grid row.
    top: usize = 0,
    cursor: usize = 0,
    columns: usize = 1,
    scroll: f64 = 0,
    hidden: bool = false,
    /// The child to put the cursor on once the next listing arrives.
    reselect: ?[]u8 = null,
    status: [:0]const u8 = "Loading…",
    icons: prefs.Icons = .{},
    icon_scale: u32 = 0,
    done: bool = false,
    /// Watches the shown folder; replaced on each navigation.
    watcher: ?*Watcher = null,
    refresh_timer: u32 = 0,
    /// The pending scan relists the same folder, keeping the view in place.
    refreshing: bool = false,

    fn navigate(self: *Browser, path: []const u8) !void {
        const folder = try self.allocator.dupeSentinel(u8, path, 0);
        errdefer self.allocator.free(folder);
        const scan = try files.Scan.start(self.allocator, self.io, self.loop, self.ui.window.resources, folder, self, &scanned);
        if (self.pending) |previous| previous.cancel();
        self.pending = scan;
        self.refreshing = false;
        // A refresh armed by the previous folder must not relist this one in place.
        if (self.refresh_timer != 0) _ = self.loop.remove(self.refresh_timer);
        self.refresh_timer = 0;
        if (self.watcher) |old| old.destroy();
        self.watcher = Watcher.create(self.allocator, self.io, self.loop, &folderChanged, self) catch null;
        if (self.watcher) |watcher| watcher.watch(folder) catch {};
        self.allocator.free(self.folder);
        self.folder = folder;
        self.status = "Loading…";
        self.ui.redraw();
    }

    fn folderChanged(ptr: ?*anyopaque) void {
        const self: *Browser = @ptrCast(@alignCast(ptr));
        if (self.refresh_timer == 0) self.refresh_timer = self.loop.timeout(refresh_delay_ms, self, refreshNow);
    }

    fn refreshNow(self: *Browser) bool {
        self.refresh_timer = 0;
        self.refresh();
        return false;
    }

    /// Relists the folder in place, keeping the cursor on its entry.
    fn refresh(self: *Browser) void {
        // The navigation scan still pending lists the folder fresh, and must
        // reset the view; restarting it as a refresh would keep the old one.
        if (self.pending != null and !self.refreshing) return;
        const scan = files.Scan.start(self.allocator, self.io, self.loop, self.ui.window.resources, self.folder, self, &scanned) catch return self.fail();
        if (self.pending) |previous| previous.cancel();
        self.pending = scan;
        self.refreshing = true;
        if (self.reselect == null) if (self.listing) |listing| if (self.cursor < self.shown.items.len) {
            self.reselect = self.allocator.dupe(u8, listing.entries.items[self.shown.items[self.cursor]].name) catch null;
        };
    }

    fn scanned(ptr: ?*anyopaque, scan: *files.Scan, failure: ?anyerror) void {
        const self: *Browser = @ptrCast(@alignCast(ptr));
        if (self.pending != scan) return scan.destroy();
        self.pending = null;
        if (self.listing) |old| old.destroy();
        self.listing = null;
        if (failure != null) {
            scan.destroy();
            self.shown.clearRetainingCapacity();
            self.renderRows() catch {};
            self.status = "Unable to read this folder";
            return;
        }
        self.listing = scan;
        if (!self.refreshing) {
            self.top = 0;
            self.cursor = 0;
        }
        self.refreshing = false;
        self.rebuild() catch self.fail();
        if (self.reselect) |name| {
            for (self.shown.items, 0..) |index, ordinal| if (std.mem.eql(u8, scan.entries.items[index].name, name)) {
                self.moveTo(ordinal);
                break;
            };
            self.allocator.free(name);
            self.reselect = null;
        }
    }

    fn rebuild(self: *Browser) !void {
        self.shown.clearRetainingCapacity();
        const listing = self.listing orelse return;
        for (listing.entries.items, 0..) |entry, i| if (self.hidden or !entry.hidden) try self.shown.append(self.allocator, i);
        self.status = if (self.shown.items.len == 0) "Folder is Empty" else "";
        self.cursor = @min(self.cursor, self.shown.items.len -| 1);
        self.top = @min(self.top, self.shown.items.len -| 1);
        try self.renderRows();
    }

    fn columnsFor(width: u32) usize {
        return @max(1, (width -| 12) / cell_width);
    }

    fn renderRows(self: *Browser) !void {
        self.closeMenu();
        self.ui.updating = true;
        defer {
            self.ui.updating = false;
            self.ui.relayout();
        }
        self.ui.truncate(self.rows_start);
        self.columns = columnsFor(self.ui.width);
        self.top -= self.top % self.columns;
        const listing = self.listing orelse return;
        for (self.shown.items[self.top..@min(self.shown.items.len, self.top + window_cells)]) |index| {
            _ = try self.ui.add(.toggle, listing.entries.items[index].label, "", false);
        }
    }

    fn rowCount(self: *const Browser) usize {
        return (self.menu_start orelse self.ui.items.items.len) - self.rows_start;
    }

    fn childPath(self: *Browser, ordinal: usize) ![:0]u8 {
        const entry = self.listing.?.entries.items[self.shown.items[ordinal]];
        return std.fmt.allocPrintSentinel(self.allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, self.folder, "/"), entry.name }, 0);
    }

    fn openMenu(self: *Browser, ordinal: usize, x: f64, y: f64) !void {
        const listing = self.listing orelse return;
        const entry = listing.entries.items[self.shown.items[ordinal]];
        self.menu_path = try self.childPath(ordinal);
        self.menu_apps = appinfo.allFor(self.allocator, self.ui.window.resources, entry.content_type orelse "application/octet-stream") catch &.{};
        self.menu_start = self.ui.items.items.len;
        self.menu_ordinal = ordinal;
        self.menu_x = x;
        self.menu_y = y;
        self.ui.updating = true;
        defer {
            self.ui.updating = false;
            self.ui.relayout();
        }
        if (self.menu_apps.len == 0) _ = try self.ui.add(.label, "No applications", "", false);
        for (self.menu_apps) |app| _ = try self.ui.add(.button, app.name, "", false);
        self.menu_trash = try self.ui.add(.button, "Move to Trash", "", false);
    }

    /// Moves the row to the trash and relists the folder, keeping the cursor
    /// on the entry that takes its place.
    fn moveToTrash(self: *Browser, ordinal: usize) void {
        const listing = self.listing orelse return;
        if (ordinal >= self.shown.items.len) return;
        const full = self.childPath(ordinal) catch return self.fail();
        defer self.allocator.free(full);
        trash.trash(self.allocator, self.ui.window.resources, full) catch |err| {
            self.status = switch (err) {
                error.CrossDevice => "Files on this drive cannot be moved to the Trash",
                else => "Unable to move the file to the Trash",
            };
            self.ui.redraw();
            return;
        };
        const neighbour = if (ordinal + 1 < self.shown.items.len) ordinal + 1 else if (ordinal > 0) ordinal - 1 else null;
        if (self.reselect) |old| self.allocator.free(old);
        self.reselect = null;
        if (neighbour) |n| self.reselect = self.allocator.dupe(u8, listing.entries.items[self.shown.items[n]].name) catch null;
        self.refresh();
    }

    fn closeMenu(self: *Browser) void {
        const start = self.menu_start orelse return;
        self.menu_start = null;
        for (self.menu_apps) |app| app.unref();
        if (self.menu_apps.len > 0) self.allocator.free(self.menu_apps);
        self.menu_apps = &.{};
        if (self.menu_path) |value| self.allocator.free(value);
        self.menu_path = null;
        self.ui.truncate(start);
    }

    fn launch(self: *Browser, app: *const appinfo.App) void {
        const uri = paths.fileUri(self.allocator, self.menu_path orelse return) catch return self.fail();
        defer self.allocator.free(uri);
        const list = [_][]const u8{uri};
        app.launch(self.allocator, self.io, self.environ, self.loop, .{ .uris = &list }, null, null) catch {
            self.status = "Unable to start the application";
        };
    }

    fn fail(self: *Browser) void {
        self.status = "Unable to display files";
        self.ui.redraw();
    }

    /// Grid rows that fit in the window.
    fn lines(self: *const Browser) usize {
        return @max(1, (self.ui.viewport_height -| header) / cell_height);
    }

    fn moveTo(self: *Browser, ordinal: usize) void {
        if (self.shown.items.len == 0) return;
        self.cursor = @min(ordinal, self.shown.items.len - 1);
        const row = self.cursor / self.columns;
        const first = self.top / self.columns;
        const top_row = if (row < first) row else if (row >= first + self.lines()) row + 1 - self.lines() else first;
        const top = top_row * self.columns;
        if (top != self.top) {
            self.top = top;
            self.renderRows() catch self.fail();
        } else self.ui.redraw();
    }

    fn open(self: *Browser, ordinal: usize) void {
        const listing = self.listing orelse return;
        if (ordinal >= self.shown.items.len) return;
        const entry = listing.entries.items[self.shown.items[ordinal]];
        const full = self.childPath(ordinal) catch return self.fail();
        defer self.allocator.free(full);
        if (entry.directory) return self.navigate(full) catch self.fail();
        const uri = paths.fileUri(self.allocator, full) catch return self.fail();
        defer self.allocator.free(uri);
        appinfo.launchDefaultForUri(self.environ, self.allocator, self.ui.window.resources, self.ui.window.loop, uri, .{}, null, null) catch {
            self.status = "No application can open this file";
            self.ui.redraw();
        };
    }

    fn parent(self: *Browser) void {
        const up = std.fs.path.dirname(self.folder) orelse return;
        const name = self.allocator.dupe(u8, std.fs.path.basename(self.folder)) catch return self.fail();
        if (self.reselect) |old| self.allocator.free(old);
        self.reselect = name;
        self.navigate(up) catch self.fail();
    }

    fn key(ptr: ?*anyopaque, symbol: u32, modifiers: u32) bool {
        const self: *Browser = @ptrCast(@alignCast(ptr));
        const control = modifiers & keyboard.control != 0;
        const columns = self.columns;
        const page = @max(1, self.lines() -| 1) * columns;
        const rows = (self.shown.items.len + columns - 1) / columns;
        if (self.menu_start != null) {
            // The menu is mouse driven; any key dismisses it.
            self.closeMenu();
            self.ui.relayout();
            return true;
        }
        switch (symbol) {
            0xff52 => if (modifiers & keyboard.alt != 0) self.parent() else if (self.cursor >= columns) self.moveTo(self.cursor - columns),
            // Down into a short last row lands on its last entry.
            0xff54 => if (self.cursor / columns + 1 < rows) self.moveTo(self.cursor + columns),
            0xff51 => self.moveTo(self.cursor -| 1),
            0xff53 => self.moveTo(self.cursor + 1),
            0xff55 => self.moveTo(self.cursor -| page),
            0xff56 => self.moveTo(self.cursor + page),
            0xff50 => self.moveTo(0),
            0xff57 => self.moveTo(self.shown.items.len -| 1),
            0xff0d, 0xff8d => self.open(self.cursor),
            0xff08 => self.parent(),
            0xffff, 0xff9f => self.moveToTrash(self.cursor),
            'h', 'H' => if (control) {
                self.hidden = !self.hidden;
                self.rebuild() catch self.fail();
            } else return false,
            'q', 'Q', 'w', 'W' => if (control) self.ui.close() else return false,
            // Escape and Tab would otherwise close the window or move focus.
            0xff1b, 0xff09, 0xfe20 => {},
            else => return false,
        }
        return true;
    }

    fn action(ptr: ?*anyopaque, id: usize) void {
        const self: *Browser = @ptrCast(@alignCast(ptr));
        if (id == self.close) return self.ui.close();
        if (id == self.up) return self.parent();
        if (self.menu_start) |start| if (id >= start) {
            const ordinal = self.menu_ordinal;
            const trashing = id == self.menu_trash;
            if (!trashing and id - start < self.menu_apps.len) self.launch(self.menu_apps[id - start]);
            self.closeMenu();
            self.ui.relayout();
            if (trashing) self.moveToTrash(ordinal);
        };
    }

    /// A right click on a row opens the menu; any click outside it closes it.
    fn pressed(ptr: ?*anyopaque, code: u32, id: ?usize, x: f64, y: f64) bool {
        const self: *Browser = @ptrCast(@alignCast(ptr));
        if (self.menu_start) |start| {
            if (id) |item| if (item >= start) return false;
            self.closeMenu();
            self.ui.relayout();
            return true;
        }
        if (code != 0x111) return false;
        const item = id orelse return true;
        if (item < self.rows_start) return true;
        const ordinal = self.top + item - self.rows_start;
        self.moveTo(ordinal);
        self.openMenu(ordinal, x, y) catch {
            self.closeMenu();
            self.fail();
        };
        return true;
    }

    /// A click on a row moves the cursor; the toggle's own state is unused.
    fn changed(ptr: ?*anyopaque, id: usize) void {
        const self: *Browser = @ptrCast(@alignCast(ptr));
        if (id >= self.rows_start) self.moveTo(self.top + id - self.rows_start);
    }

    fn activated(ptr: ?*anyopaque, id: usize) void {
        const self: *Browser = @ptrCast(@alignCast(ptr));
        if (id >= self.rows_start) self.open(self.top + id - self.rows_start);
    }

    fn scrolled(ptr: ?*anyopaque, delta: f64) void {
        const self: *Browser = @ptrCast(@alignCast(ptr));
        self.scroll += delta;
        const steps = @trunc(self.scroll / cell_height);
        if (steps == 0) return;
        self.scroll -= steps * cell_height;
        const columns = self.columns;
        const last = ((self.shown.items.len + columns - 1) / columns) -| self.lines();
        const row: usize = @intCast(std.math.clamp(@as(i64, @intCast(self.top / columns)) + @as(i64, @intFromFloat(steps)), 0, @as(i64, @intCast(last))));
        const top = row * columns;
        if (top == self.top) return;
        self.top = top;
        self.cursor = std.math.clamp(self.cursor, top, @min(top + self.lines() * columns, self.shown.items.len) -| 1);
        self.renderRows() catch self.fail();
    }

    fn finished(ptr: ?*anyopaque) void {
        @as(*Browser, @ptrCast(@alignCast(ptr))).done = true;
    }

    fn layout(ui: *form.Form) void {
        const self: *Browser = @ptrCast(@alignCast(ui.context));
        const width: f64 = @floatFromInt(ui.width);
        const height: f64 = @floatFromInt(ui.viewport_height);
        ui.height = ui.viewport_height;
        prefs.reset(ui);
        prefs.place(ui, self.up, .{ .x = 6, .y = 6, .width = 34, .height = 34 });
        prefs.place(ui, self.close, .{ .x = width - 35, .y = 11, .width = 24, .height = 24 });
        const body: Rect = .{ .x = 0, .y = header, .width = width, .height = @max(0, height - header) };
        // A resize can leave the top mid-row until the next render realigns it.
        self.columns = columnsFor(ui.width);
        const columns = self.columns;
        const slot = (width - 12) / @as(f64, @floatFromInt(columns));
        for (ui.items.items[self.rows_start..][0..self.rowCount()], 0..) |item, i| {
            const index = self.top + i;
            const row: f64 = @floatFromInt(index / columns - self.top / columns);
            const column: f64 = @floatFromInt(index % columns);
            // Cells under an open menu take no clicks.
            item.visible = self.menu_start == null;
            item.bounds = .{ .x = 6 + column * slot + (slot - cell_width) / 2, .y = header + 6 + row * cell_height, .width = cell_width, .height = cell_height };
            item.clip = body;
        }
        const start = self.menu_start orelse return;
        const items = ui.items.items[start..];
        const menu_height: f64 = @floatFromInt(items.len * row_height + 12);
        self.menu_rect = .{
            .x = @max(0, @min(self.menu_x, width - menu_width - 4)),
            .y = @max(0, @min(self.menu_y, height - menu_height - 4)),
            .width = menu_width,
            .height = menu_height,
        };
        for (items, 0..) |item, i| prefs.place(ui, item.id, .{ .x = self.menu_rect.x + 6, .y = self.menu_rect.y + 6 + @as(f64, @floatFromInt(i * row_height)), .width = menu_width - 12, .height = row_height });
    }

    fn paint(ui: *form.Form, target: raster.Buffer, scale: u32) !void {
        const self: *Browser = @ptrCast(@alignCast(ui.context));
        if (self.icon_scale != scale) {
            self.icons.clear(ui.allocator);
            self.icon_scale = scale;
            for (ui.items.items[self.rows_start..][0..self.rowCount()]) |item| if (item.title_mask) |mask| {
                mask.deinit(ui.allocator);
                item.title_mask = null;
            };
        }
        const canvas: raster.Canvas = .{ .target = target, .scale = @floatFromInt(scale) };
        const width: f64 = @floatFromInt(ui.width);
        const height: f64 = @floatFromInt(ui.viewport_height);
        @memset(target.pixels, 0xff1d1d20);
        if (self.listing) |listing| for (ui.items.items[self.rows_start..][0..self.rowCount()], 0..) |item, i| {
            const r = item.bounds;
            if (r.y >= height) break;
            const ordinal = self.top + i;
            if (ordinal == self.cursor) prefs.fill(canvas, r, 0x3d3d3f, 8) else if (ui.hover == item.id) prefs.fill(canvas, r, 0x2a2a2e, 8);
            try self.icons.paint(ui.window.resources, ui.allocator, canvas, fileIcon(listing.entries.items[self.shown.items[ordinal]]), r.x + (r.width - icon_size) / 2, r.y + 8, icon_size);
            // Names wrap onto two centred lines under the icon, as in Nautilus.
            if (item.title_mask == null) item.title_mask = try ui.renderer.renderLayout(ui.allocator, item.title, .{ .size = 13.333 * canvas.scale, .dpi = 96 * canvas.scale, .width = @intFromFloat((r.width - 12) * canvas.scale), .alignment = .center, .ellipsize = true, .lines = 2, .origin = .top });
            item.title_mask.?.paint(canvas, r.x + 6, r.y + 8 + icon_size + 6, raster.Color.rgb(0xffffff, 1));
        };
        prefs.fill(canvas, .{ .x = 0, .y = 0, .width = width, .height = header }, 0x2e2e32, 0);
        try prefs.iconButton(&self.icons, ui, canvas, self.up, "go-up-symbolic");
        const home = ui.window.resources.dirs().home;
        const shown = if (std.mem.startsWith(u8, self.folder, home) and (self.folder.len == home.len or self.folder[home.len] == '/'))
            try std.fmt.allocPrintSentinel(ui.allocator, "~{s}", .{self.folder[home.len..]}, 0)
        else
            try ui.allocator.dupeSentinel(u8, self.folder, 0);
        defer ui.allocator.free(shown);
        try prefs.text(ui, canvas, shown, .{ .x = 50, .y = 6, .width = width - 98, .height = 34 }, 14.666, true, false, 0xffffff);
        prefs.fill(canvas, ui.get(self.close).bounds, if (ui.hover == self.close) @as(u32, 0x47474b) else 0x3d3d41, 12);
        try self.icons.paint(ui.window.resources, ui.allocator, canvas, "window-close-symbolic", width - 31, 15, 16);
        if (self.status.len > 0) {
            try prefs.text(ui, canvas, self.status, .{ .x = 24, .y = height - 52, .width = width - 48, .height = 40 }, 14.666, false, true, prefs.secondary);
        }
        const start = self.menu_start orelse return;
        prefs.fill(canvas, self.menu_rect, 0x38383c, 10);
        for (ui.items.items[start..]) |item| {
            const r = item.bounds;
            if (ui.hover == item.id) prefs.fill(canvas, r, 0x4b4b50, 6);
            try prefs.title(ui, canvas, item.id, .{ .x = r.x + 12, .y = r.y, .width = r.width - 24, .height = r.height }, false, if (item.kind == .label) prefs.secondary else 0xffffff);
        }
    }
};

pub fn runArgs(init: std.process.Init, environ: *Environment, loop: *mainloop.MainLoop, resources: *Resources, args: []const []const u8) !u8 {
    const allocator = init.gpa;
    const start = if (args.len > 1) blk: {
        const argument = if (paths.pathFromUri(allocator, args[1])) |path| path else try allocator.dupeSentinel(u8, args[1], 0);
        defer allocator.free(argument);
        break :blk try paths.canonicalize(allocator, argument);
    } else try allocator.dupeSentinel(u8, resources.dirs().home, 0);
    const self = try allocator.create(Browser);
    defer allocator.destroy(self);
    const ui = try form.Form.create(allocator, init.io, environ, loop, resources, "Files", self, &Browser.action, &Browser.changed);
    self.* = .{ .allocator = allocator, .io = init.io, .environ = environ, .loop = loop, .ui = ui, .up = 0, .close = 0, .rows_start = 0, .folder = try allocator.dupeSentinel(u8, "", 0) };
    defer {
        self.closeMenu();
        if (self.watcher) |watcher| watcher.destroy();
        if (self.refresh_timer != 0) _ = loop.remove(self.refresh_timer);
        if (self.listing) |listing| listing.destroy();
        if (self.pending) |pending| pending.cancel();
        if (self.reselect) |name| allocator.free(name);
        self.shown.deinit(allocator);
        self.icons.deinit(allocator);
        allocator.free(self.folder);
        ui.deinit();
    }
    ui.window.surface.?.options.namespace = "org.dotfiles.Files";
    ui.window.surface.?.options.min_width = 320;
    ui.window.setSize(720, 560);
    self.up = try ui.add(.button, "Parent folder", "", false);
    self.close = try ui.add(.button, "Close", "", false);
    self.rows_start = ui.items.items.len;
    ui.layout = &Browser.layout;
    ui.painter = &Browser.paint;
    ui.shortcut = &Browser.key;
    ui.scrolled = &Browser.scrolled;
    ui.double_clicked = &Browser.activated;
    ui.pressed_hook = &Browser.pressed;
    ui.close_callback = &Browser.finished;
    if (paths.isDirectory(init.io, start)) {
        try self.navigate(start);
    } else {
        // A file argument shows its folder with the file under the cursor.
        self.reselect = try allocator.dupe(u8, std.fs.path.basename(start));
        try self.navigate(std.fs.path.dirname(start) orelse "/");
    }
    allocator.free(start);
    ui.show();
    while (!self.done) _ = loop.iteration(true);
    return 0;
}
