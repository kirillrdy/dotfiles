//! Portal file chooser with native Zig form controls and asynchronous file enumeration.
const std = @import("std");
const oom = @import("desktop-loop").oom;
const keyboard = @import("desktop-xkb.zig");
const mainloop = @import("desktop-loop");
const dbus = @import("dbus");
const portal_options = @import("desktop-portal-options.zig");
const Options = portal_options.Options(error.InvalidFileChooserOption);
const option = Options.get;
const boolean = Options.boolean;
const form = @import("desktop-form.zig");
const files = @import("desktop-file-list.zig");
const browser = struct {
    //! GNOME Files picker geometry and rendering, independent of portal requests.
    const prefs = @import("desktop-preferences-view.zig");
    const raster = @import("desktop-raster.zig");
    const DateTime = @import("desktop-datetime.zig").DateTime;
    const Rect = form.Rect;
    const Row = struct { item: usize, entry: usize, ordinal: usize, icon: []const u8, size: u64, modified: u64, directory: bool };
    const Place = struct { item: usize, path: []const u8, icon: []const u8 };

    const View = struct {
        path: usize = 0,
        location: usize = 0,
        back: usize = 0,
        forward: usize = 0,
        search: usize = 0,
        query: usize = 0,
        folder_search: usize = 0,
        toggle_view: usize = 0,
        menu: usize = 0,
        options: usize = 0,
        hidden: usize = 0,
        cancel: usize = 0,
        accept: usize = 0,
        message: usize = 0,
        filter: ?usize = null,
        name: ?usize = null,
        extras: []const usize = &.{},
        rows: []const Row = &.{},
        places: []const Place = &.{},
        folder: []const u8 = "",
        count: usize = 0,
        selected_count: usize = 0,
        selected_size: u64 = 0,
        selected_name: []const u8 = "",
        selected_directory: bool = false,
        loading: bool = true,
        grid: bool = true,
        editing_location: bool = false,
        searching: bool = false,
        menu_open: bool = false,
        options_open: bool = false,
        offset: f64 = 0,
        width: f64 = 900,
        height: f64 = 600,
        sidebar: f64 = 180,
        columns: usize = 4,
        icons: prefs.Icons = .{},
        icon_scale: u32 = 0,

        const header_height = 46;
        const footer_height = 64;
        const cell_width = 168;
        const cell_height = 138;

        fn deinit(self: *View, allocator: std.mem.Allocator) void {
            self.icons.deinit(allocator);
        }
        fn rowHeight(self: *const View) f64 {
            return if (self.grid) cell_height else 52;
        }
        fn contentTop(self: *const View) f64 {
            return header_height + @as(f64, if (self.grid) 16 else 42);
        }
        fn first(self: *const View) usize {
            return @as(usize, @intFromFloat(@floor(self.offset / self.rowHeight()))) * self.columns;
        }
        fn maxOffset(self: *const View) f64 {
            const lines = std.math.divCeil(usize, self.count, self.columns) catch unreachable;
            return @max(0, @as(f64, @floatFromInt(lines)) * self.rowHeight() + self.contentTop() - header_height + 16 - (self.height - header_height - footer_height));
        }
        fn reveal(self: *View, ordinal: usize) void {
            const top = @as(f64, @floatFromInt(ordinal / self.columns)) * self.rowHeight();
            const viewport = self.height - self.contentTop() - footer_height - 16;
            if (top < self.offset) self.offset = top;
            if (top + self.rowHeight() > self.offset + viewport) self.offset = top + self.rowHeight() - viewport;
            self.offset = std.math.clamp(self.offset, 0, self.maxOffset());
        }
        fn place(ui: *form.Form, id: usize, rect: Rect) void {
            const item = ui.get(id);
            item.visible = true;
            item.bounds = rect;
            if (item.entry) |entry| entry.rect = rect;
        }
        fn layout(self: *View, ui: *form.Form) void {
            self.width = @floatFromInt(ui.width);
            self.height = @floatFromInt(@max(348, ui.viewport_height));
            self.sidebar = std.math.clamp(@floor(self.width * 0.2), 180, 240);
            self.columns = if (self.grid) @max(1, @as(usize, @intFromFloat(@floor((self.width - self.sidebar - 32) / cell_width)))) else 1;
            self.offset = std.math.clamp(self.offset, 0, self.maxOffset());
            ui.height = @intFromFloat(self.height);
            prefs.reset(ui);
            place(ui, self.search, .{ .x = 6, .y = 6, .width = 34, .height = 34 });
            place(ui, self.back, .{ .x = self.sidebar + 6, .y = 6, .width = 34, .height = 34 });
            place(ui, self.forward, .{ .x = self.sidebar + 46, .y = 6, .width = 34, .height = 34 });
            const location = Rect{ .x = self.sidebar + 86, .y = 6, .width = self.width - self.sidebar - 236, .height = 34 };
            place(ui, if (self.searching) self.query else if (self.editing_location) self.path else self.location, location);
            place(ui, self.folder_search, .{ .x = self.width - 142, .y = 6, .width = 34, .height = 34 });
            place(ui, self.toggle_view, .{ .x = self.width - 102, .y = 6, .width = 34, .height = 34 });
            place(ui, self.menu, .{ .x = self.width - 68, .y = 6, .width = 28, .height = 34 });
            place(ui, self.cancel, .{ .x = self.width - 35, .y = 11, .width = 24, .height = 24 });
            for (self.places, 0..) |p, i| place(ui, p.item, .{ .x = 8, .y = 52 + @as(f64, @floatFromInt(i * 38)), .width = self.sidebar - 16, .height = 36 });
            const clip_top = if (self.grid) @as(f64, header_height) else self.contentTop();
            const content: Rect = .{ .x = self.sidebar, .y = clip_top, .width = self.width - self.sidebar, .height = self.height - clip_top - footer_height };
            for (self.rows) |row| {
                const y = self.contentTop() + @as(f64, @floatFromInt(row.ordinal / self.columns)) * self.rowHeight() - self.offset;
                place(ui, row.item, .{
                    .x = self.sidebar + (if (self.grid) @as(f64, 15) else 16) + (if (self.grid) @as(f64, @floatFromInt(row.ordinal % self.columns)) * cell_width else 0),
                    .y = y,
                    .width = if (self.grid) cell_width else content.width - 32,
                    .height = self.rowHeight(),
                });
                ui.get(row.item).clip = content;
            }
            const bottom = self.height - footer_height;
            place(ui, self.accept, .{ .x = self.width - 115, .y = bottom + 8, .width = 103, .height = 44 });
            place(ui, self.options, .{ .x = self.width - 164, .y = bottom + 14, .width = 36, .height = 36 });
            if (self.filter) |id| place(ui, id, .{ .x = self.sidebar + 16, .y = bottom + 14, .width = @min(200, content.width * 0.3), .height = 36 });
            if (self.name) |id| place(ui, id, .{ .x = self.sidebar + 24 + (if (self.filter != null) @as(f64, 200) else 0), .y = bottom + 14, .width = @max(100, content.width - (if (self.filter != null) @as(f64, 410) else 210)), .height = 36 });
            if (self.menu_open) place(ui, self.hidden, .{ .x = self.width - 246, .y = 54, .width = 224, .height = 40 });
            if (self.options_open) {
                const top = bottom - @as(f64, @floatFromInt(self.extras.len * 44)) - 16;
                for (self.extras, 0..) |id, i| place(ui, id, .{ .x = self.width - 344, .y = top + @as(f64, @floatFromInt(i * 44)), .width = 320, .height = 40 });
            }
        }

        fn label(ui: *form.Form, canvas: raster.Canvas, value: []const u8, rect: Rect, bold: bool, centered: bool, tint: u32) !void {
            try prefs.text(ui, canvas, value, rect, 14.666, bold, centered, tint);
        }
        fn icon(self: *View, ui: *form.Form, canvas: raster.Canvas, name: []const u8, x: f64, y: f64, size: u32) !void {
            try self.icons.paint(ui.window.resources, ui.allocator, canvas, name, x, y, size);
        }
        fn button(self: *View, ui: *form.Form, canvas: raster.Canvas, id: usize, name: []const u8) !void {
            const item = ui.get(id);
            if (!item.visible) return;
            if (ui.hover == id or ui.pressed == id) raster.rounded(canvas, item.bounds, 6, if (ui.pressed == id) 0x47474b else 0x333336);
            const x = item.bounds.x + (item.bounds.width - 16) / 2;
            const y = item.bounds.y + (item.bounds.height - 16) / 2;
            try self.icon(ui, canvas, name, x, y, 16);
            if (!item.enabled) canvas.draw(&.{item.bounds.shape(6)}, raster.Color.rgb(0x1d1d20, 0.7));
        }
        fn dropdown(self: *View, ui: *form.Form, canvas: raster.Canvas, id: usize) !void {
            const field = ui.get(id);
            if (!field.visible) return;
            if (ui.hover == id or ui.expanded == id) raster.rounded(canvas, field.bounds, 6, 0x333336);
            const value = if (field.selected) |index| field.options.items[index].label else "All Files";
            try label(ui, canvas, value, .{ .x = field.bounds.x + 10, .y = field.bounds.y, .width = field.bounds.width - 36, .height = field.bounds.height }, false, false, 0xffffff);
            try self.icon(ui, canvas, "pan-down-symbolic", field.bounds.x + field.bounds.width - 26, field.bounds.y + 10, 16);
        }
        fn paint(self: *View, ui: *form.Form, target: raster.Buffer, scale: u32) !void {
            if (self.icon_scale != scale) {
                self.icons.clear(ui.allocator);
                self.icon_scale = scale;
            }
            self.layout(ui);
            const canvas: raster.Canvas = .{ .target = target, .scale = @floatFromInt(scale) };
            @memset(target.pixels, 0xff1d1d20);
            for (self.rows) |row| {
                const field = ui.get(row.item);
                const r = field.bounds;
                if (r.y + r.height < header_height or r.y > self.height - footer_height) continue;
                const inset: f64 = if (self.grid) 12 else 8;
                if (field.checked or ui.hover == row.item) raster.rounded(canvas, .{ .x = r.x + inset, .y = r.y + (if (self.grid) @as(f64, 2) else 4), .width = r.width - inset * 2, .height = r.height - (if (self.grid) @as(f64, 6) else 8) }, if (self.grid) @as(f64, 12) else 8, if (field.checked) 0x3d3d3f else 0x303034);
                const icon_size: u32 = if (self.grid) 96 else 32;
                try self.icon(ui, canvas, row.icon, r.x + (if (self.grid) (r.width - 96) / 2 else 14), r.y + (if (self.grid) @as(f64, 8) else 10), icon_size);
                const text_rect = Rect{ .x = r.x + (if (self.grid) @as(f64, 12) else 52), .y = r.y + (if (self.grid) @as(f64, 104) else 0), .width = if (self.grid) r.width - 24 else @max(1, r.width - 270), .height = if (self.grid) 30 else 52 };
                if (field.title_mask == null) field.title_mask = try ui.renderer.renderLayout(ui.allocator, field.title, .{ .size = 14.666, .scale = canvas.scale, .width = @intFromFloat(text_rect.width * canvas.scale), .ellipsize = true, .lines = 1, .alignment = if (self.grid) .center else .left });
                const mask = field.title_mask.?;
                mask.paint(canvas, text_rect.x, text_rect.y + (text_rect.height - @as(f64, @floatFromInt(mask.logical_height)) / canvas.scale) / 2, raster.Color.rgb(0xffffff, 1));
                if (!self.grid) {
                    var size_buffer: [48]u8 = undefined;
                    const size = if (row.directory) @as([]const u8, "—") else if (row.size < 1000) try std.fmt.bufPrint(&size_buffer, "{d} bytes", .{row.size}) else if (row.size < 1000000) try std.fmt.bufPrint(&size_buffer, "{d:.1} kB", .{@as(f64, @floatFromInt(row.size)) / 1000}) else try std.fmt.bufPrint(&size_buffer, "{d:.1} MB", .{@as(f64, @floatFromInt(row.size)) / 1000000});
                    try label(ui, canvas, size, .{ .x = self.width - 198, .y = r.y, .width = 70, .height = r.height }, false, false, 0x9a9a9e);
                    if (row.modified > 0 and row.modified <= std.math.maxInt(i64)) {
                        const zone = ui.window.resources.localZone();
                        if (DateTime.fromUnix(zone, @intCast(row.modified))) |value| {
                            const today = if (DateTime.now(ui.window.io, zone)) |now| value.sameDay(now) else |_| false;
                            var date_buffer: [64]u8 = undefined;
                            if (value.format(&date_buffer, if (today) "Today, %H:%M" else "%b %e, %Y")) |formatted| {
                                try label(ui, canvas, formatted, .{ .x = self.width - 123, .y = r.y, .width = 108, .height = r.height }, false, false, 0x9a9a9e);
                            } else |_| {}
                        } else |_| {}
                    }
                }
                if (ui.focus == row.item) canvas.draw(&.{.{ .rounded_stroke = .{ .rect = .{ .x = r.x + inset + 1, .y = r.y + (if (self.grid) @as(f64, 3) else 5), .width = r.width - inset * 2 - 2, .height = r.height - (if (self.grid) @as(f64, 8) else 10) }, .radius = if (self.grid) 11 else 7, .width = 2 } }}, raster.Color.rgb(0x868688, 1));
            }
            raster.rounded(canvas, .{ .x = 0, .y = 0, .width = self.sidebar - 1, .height = self.height }, 0, 0x2e2e32);
            raster.rounded(canvas, .{ .x = self.sidebar, .y = 0, .width = self.width - self.sidebar, .height = header_height }, 0, 0x1d1d20);
            raster.rounded(canvas, .{ .x = self.sidebar, .y = self.height - footer_height, .width = self.width - self.sidebar, .height = footer_height }, 0, 0x1d1d20);
            if (!self.grid) {
                raster.rounded(canvas, .{ .x = self.sidebar, .y = header_height, .width = self.width - self.sidebar, .height = 42 }, 0, 0x1d1d20);
                try label(ui, canvas, "Name", .{ .x = self.sidebar + 30, .y = header_height, .width = 80, .height = 28 }, true, false, 0x9a9a9e);
                try label(ui, canvas, "Size", .{ .x = self.width - 198, .y = header_height, .width = 70, .height = 28 }, true, false, 0x9a9a9e);
                try label(ui, canvas, "Modified", .{ .x = self.width - 123, .y = header_height, .width = 108, .height = 28 }, true, false, 0x9a9a9e);
            }
            try label(ui, canvas, ui.title, .{ .x = 39, .y = 6, .width = self.sidebar - 80, .height = 34 }, true, true, 0xffffff);
            for (self.places) |p| {
                const field = ui.get(p.item);
                if (std.mem.eql(u8, self.folder, p.path) or ui.hover == p.item) raster.rounded(canvas, field.bounds, 6, if (std.mem.eql(u8, self.folder, p.path)) 0x47474b else 0x3b3b3f);
                try self.icon(ui, canvas, p.icon, 20, field.bounds.y + 10, 16);
                try label(ui, canvas, field.title, .{ .x = 44, .y = field.bounds.y, .width = self.sidebar - 56, .height = field.bounds.height }, false, false, 0xffffff);
            }
            try self.button(ui, canvas, self.search, "edit-find-symbolic");
            try self.button(ui, canvas, self.back, "go-previous-symbolic");
            try self.button(ui, canvas, self.forward, "go-next-symbolic");
            try self.button(ui, canvas, self.folder_search, "file-chooser-folder-search-symbolic");
            try self.button(ui, canvas, self.toggle_view, if (self.grid) "view-list-symbolic" else "view-grid-symbolic");
            try self.button(ui, canvas, self.menu, "pan-down-symbolic");
            raster.rounded(canvas, ui.get(self.cancel).bounds, 12, 0x333336);
            try self.button(ui, canvas, self.cancel, "window-close-symbolic");
            if (self.searching) {
                try ui.get(self.query).entry.?.paint(target, scale);
            } else if (self.editing_location) {
                try ui.get(self.path).entry.?.paint(target, scale);
            } else {
                const r = ui.get(self.location).bounds;
                raster.rounded(canvas, r, 9, 0x333336);
                try self.icon(ui, canvas, "drive-harddisk-symbolic", r.x + 12, r.y + 9, 16);
                const home = ui.window.resources.dirs().home;
                var path = std.mem.tokenizeScalar(u8, self.folder, '/');
                var x = r.x + 34;
                const root_label: []const u8 = if (std.mem.startsWith(u8, self.folder, home)) "Home" else "NixOS";
                try label(ui, canvas, root_label, .{ .x = x, .y = r.y, .width = 54, .height = r.height }, true, false, 0xb4b4b7);
                x += 54;
                while (path.next()) |part| {
                    if (std.mem.startsWith(u8, self.folder, home) and path.index <= home.len) continue;
                    if (x + 50 > r.x + r.width - 24) break;
                    try label(ui, canvas, "/", .{ .x = x, .y = r.y, .width = 16, .height = r.height }, false, false, 0x9a9a9e);
                    x += 20;
                    const mask = try ui.renderer.renderLayout(ui.allocator, part, .{ .weight = 700, .size = 14.666, .scale = canvas.scale, .width = @intFromFloat(@max(1, r.x + r.width - 24 - x) * canvas.scale), .ellipsize = true });
                    defer mask.deinit(ui.allocator);
                    mask.paint(canvas, x, r.y + (r.height - @as(f64, @floatFromInt(mask.logical_height)) / canvas.scale) / 2, raster.Color.rgb(if (path.index >= self.folder.len) @as(u32, 0xffffff) else 0xb4b4b7, 1));
                    x += @as(f64, @floatFromInt(mask.logical_width)) / canvas.scale + 20;
                }
                try self.icon(ui, canvas, "view-more-symbolic", r.x + r.width - 24, r.y + 9, 16);
            }
            const accept = ui.get(self.accept);
            raster.rounded(canvas, accept.bounds, 22, if (accept.enabled) (if (ui.hover == self.accept) @as(u32, 0x4b91e6) else 0x3584e4) else 0x295082);
            try label(ui, canvas, accept.title, accept.bounds, true, true, if (accept.enabled) @as(u32, 0xffffff) else 0x909093);
            try self.button(ui, canvas, self.options, "file-chooser-options-symbolic");
            if (self.filter) |id| try self.dropdown(ui, canvas, id);
            if (self.name) |id| try ui.get(id).entry.?.paint(target, scale);
            if (self.loading or self.count == 0) {
                const value: []const u8 = if (self.loading) "Loading…" else "Folder is Empty";
                try self.icon(ui, canvas, "folder-symbolic", self.sidebar + (self.width - self.sidebar) / 2 - 32, self.height / 2 - 72, 64);
                try label(ui, canvas, value, .{ .x = self.sidebar + 24, .y = self.height / 2 + 8, .width = self.width - self.sidebar - 48, .height = 30 }, true, true, 0x9a9a9e);
            }
            if (self.maxOffset() > 0) {
                const track = self.height - header_height - footer_height;
                const thumb = @max(32, track * track / (track + self.maxOffset()));
                raster.rounded(canvas, .{ .x = self.width - 7, .y = header_height + (track - thumb) * self.offset / self.maxOffset(), .width = 4, .height = thumb }, 2, 0x626266);
            }
            if (self.selected_count > 0) {
                const value = if (self.selected_count == 1)
                    if (self.selected_directory) try std.fmt.allocPrint(ui.allocator, "“{s}” selected", .{self.selected_name}) else try std.fmt.allocPrint(ui.allocator, "“{s}” selected ({d} bytes)", .{ self.selected_name, self.selected_size })
                else
                    try std.fmt.allocPrint(ui.allocator, "{d} items selected ({d} bytes)", .{ self.selected_count, self.selected_size });
                defer ui.allocator.free(value);
                const mask = try ui.renderer.renderLayout(ui.allocator, value, .{ .size = 14.666, .scale = canvas.scale, .width = @intFromFloat(@max(1, self.width - self.sidebar - 48) * canvas.scale), .ellipsize = true, .lines = 1 });
                defer mask.deinit(ui.allocator);
                const width = @min(self.width - self.sidebar - 24, @as(f64, @floatFromInt(mask.logical_width)) / canvas.scale + 20);
                const rect = Rect{ .x = self.width - width - 4, .y = self.height - footer_height - 36, .width = width, .height = 28 };
                raster.rounded(canvas, rect, 14, 0x333336);
                mask.paint(canvas, rect.x + 10, rect.y + (28 - @as(f64, @floatFromInt(mask.logical_height)) / canvas.scale) / 2, raster.Color.rgb(0xffffff, 1));
            }
            const message = ui.get(self.message).title;
            if (message.len > 0 and !self.loading) {
                const r = Rect{ .x = self.sidebar + 24, .y = self.height - footer_height - 54, .width = self.width - self.sidebar - 48, .height = 40 };
                raster.rounded(canvas, r, 9, 0x3b3b40);
                try label(ui, canvas, message, .{ .x = r.x + 12, .y = r.y, .width = r.width - 24, .height = 40 }, false, false, 0xffffff);
            }
            if (self.menu_open) {
                const r = ui.get(self.hidden).bounds;
                raster.rounded(canvas, .{ .x = r.x - 8, .y = r.y - 8, .width = r.width + 16, .height = 56 }, 12, 0x38383c);
                try self.paintOption(ui, canvas, self.hidden);
            }
            if (self.options_open and self.extras.len > 0) {
                const r = ui.get(self.extras[0]).bounds;
                raster.rounded(canvas, .{ .x = r.x - 8, .y = r.y - 8, .width = r.width + 16, .height = @as(f64, @floatFromInt(self.extras.len * 44)) + 12 }, 12, 0x38383c);
                for (self.extras) |id| try self.paintOption(ui, canvas, id);
            }
            try prefs.expanded(ui, canvas);
        }
        fn paintOption(self: *View, ui: *form.Form, canvas: raster.Canvas, id: usize) !void {
            const field = ui.get(id);
            if (ui.hover == id) raster.rounded(canvas, field.bounds, 6, 0x4b4b50);
            if (field.kind == .choice) return self.dropdown(ui, canvas, id);
            try label(ui, canvas, field.title, .{ .x = field.bounds.x + 12, .y = field.bounds.y, .width = field.bounds.width - 44, .height = field.bounds.height }, false, false, 0xffffff);
            if (field.checked) try self.icon(ui, canvas, "object-select-symbolic", field.bounds.x + field.bounds.width - 28, field.bounds.y + 12, 16);
        }
    };
};
const disk = @import("desktop-paths.zig");
const Resources = @import("desktop-resources.zig").Resources;
const Request = @import("desktop-portal.zig").Request;
pub const Choice = struct { id: []const u8, item: usize, boolean: bool };
pub const Filter = struct { value: dbus.Value, id: []const u8, name: []const u8, rules: []const files.Rule };
pub const Dialog = struct {
    allocator: std.mem.Allocator,
    window: *form.host.Window,
    ui: *form.Form,
    options: portal_options.Dict,
    method: enum { open, save, save_files },
    directory: bool,
    multiple: bool,
    request: *Request,
    filters: std.ArrayList(Filter) = .empty,
    choices: std.ArrayList(Choice) = .empty,
    names: std.ArrayList([]const u8) = .empty,
    rows: std.ArrayList(browser.Row) = .empty,
    visible_entries: std.ArrayList(usize) = .empty,
    places: std.ArrayList(browser.Place) = .empty,
    history: std.ArrayList([]const u8) = .empty,
    history_index: usize = 0,
    history_navigation: bool = false,
    selection_anchor: ?usize = null,
    view: browser.View = .{},
    read_only: ?usize = null,
    dynamic_start: usize = 0,
    /// Borrowed from `history`, which owns every visited folder.
    folder: []const u8 = "",
    listing: ?*files.Scan = null,
    pending: ?*files.Scan = null,
    pending_count: usize = 0,
    /// Empty when no file should be selected after the next scan.
    initial_file: std.ArrayList(u8) = .empty,
    accept_after_scan: bool = false,
    /// Empty until Save is pressed once on an existing file.
    overwrite: std.ArrayList(u8) = .empty,
    finished: bool = false,
    finish_idle: u32 = 0,
    finish_code: u32 = 1,
    finish_result: portal_options.Dict = portal_options.empty,
    result_entries: std.ArrayList(portal_options.Dict.Entry) = .empty,
    result_uris: std.ArrayList(dbus.Value) = .empty,
    result_choices: std.ArrayList(dbus.Value) = .empty,
    dead: bool = false,
    const window_items = 512;

    pub fn create(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, resources: *Resources, method: []const u8, _: []const u8, title: []const u8, options: portal_options.Dict, request: *Request) !*Dialog {
        const kind: @FieldType(Dialog, "method") = if (std.mem.eql(u8, method, "OpenFile")) .open else if (std.mem.eql(u8, method, "SaveFile")) .save else if (std.mem.eql(u8, method, "SaveFiles")) .save_files else return error.InvalidFileChooserMethod;
        const self = try allocator.create(Dialog);
        errdefer allocator.destroy(self);
        const ui = try form.Form.create(allocator, io, environ, loop, resources, title, self, mainloop.erase(action), mainloop.erase(changed));
        self.* = .{ .allocator = allocator, .window = ui.window, .ui = ui, .options = portal_options.empty, .method = kind, .directory = kind == .save_files, .multiple = false, .request = request };
        errdefer {
            ui.deinit();
            self.freeResources();
        }
        self.options = try dbus.cloneProperties(allocator, options);
        self.directory = kind == .save_files or (kind == .open and try boolean(options, "directory", false));
        self.multiple = kind == .open and try boolean(options, "multiple", false);
        _ = try boolean(options, "modal", true);
        self.view.path = try ui.add(.entry, "Location", false);
        self.view.location = try ui.add(.button, "Go", false);
        self.view.hidden = try ui.add(.toggle, "Show hidden files", false);
        if (kind == .save) {
            self.view.name = try ui.add(.entry, "File name", false);
            if (try Options.string(options, "current_name")) |name| try ui.setValue(self.view.name.?, name);
        }
        try self.configureFilters();
        try self.configureChoices(kind == .open and !self.directory);
        self.view.message = try ui.add(.label, "Loading folder…", false);
        self.view.cancel = try ui.add(.button, "Cancel", false);
        const accept_label = try Options.string(options, "accept_label");
        self.view.accept = try ui.add(.button, accept_label orelse if (kind == .open) "Open" else "Save", false);
        self.view.back = try ui.add(.button, "Back", false);
        self.view.forward = try ui.add(.button, "Forward", false);
        self.view.search = try ui.add(.button, "Search", false);
        self.view.query = try ui.add(.entry, "Search in this folder", false);
        self.view.folder_search = try ui.add(.button, "Search in this folder", false);
        self.view.toggle_view = try ui.add(.button, "View", false);
        self.view.menu = try ui.add(.button, "View options", false);
        self.view.options = try ui.add(.button, "File options", false);
        var extras: std.ArrayList(usize) = .empty;
        errdefer extras.deinit(allocator);
        for (self.choices.items) |choice| try extras.append(allocator, choice.item);
        if (self.read_only) |id| try extras.append(allocator, id);
        self.view.extras = try extras.toOwnedSlice(allocator);
        const dirs = resources.dirs();
        try self.addPlace("Home", dirs.home, "user-home-symbolic");
        for ([_][2][]const u8{
            .{ "Documents", "folder-documents-symbolic" },
            .{ "Downloads", "folder-download-symbolic" },
            .{ "Music", "folder-music-symbolic" },
            .{ "Pictures", "folder-pictures-symbolic" },
            .{ "Videos", "folder-videos-symbolic" },
        }) |entry| {
            const path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, dirs.home, "/"), entry[0] });
            defer allocator.free(path);
            if (disk.isDirectory(io, path)) try self.addPlace(entry[0], path, entry[1]);
        }
        try self.addBookmarks();
        try self.addPlace("File System", "/", "drive-harddisk-symbolic");
        self.view.places = self.places.items;
        self.dynamic_start = ui.items.items.len;
        self.window.setSize(900, 600);
        ui.window.surface.?.options.min_width = 580;
        ui.window.surface.?.options.min_height = 348;
        ui.layout = &layout;
        ui.painter = &paint;
        ui.scrolled = mainloop.erase(scrollBy);
        ui.double_clicked = mainloop.erase(activated);
        // Paths and names borrow from self.options, which lives as long as the dialog.
        const folder = try option(self.options, "current_folder", "ay");
        var initial: []const u8 = if (folder) |value| try bytes(value, false) else dirs.home;
        if (kind == .save) {
            const file = try option(self.options, "current_file", "ay");
            if (file) |value| {
                const path = try bytes(value, false);
                initial = std.fs.path.dirname(path) orelse "/";
                try ui.setValue(self.view.name.?, std.fs.path.basename(path));
            }
        }
        if (kind == .save_files) {
            const names = try option(self.options, "files", "aay");
            if (names) |list| {
                if (list.array.items.len > 256) return error.TooManyFiles;
                for (list.array.items) |name| {
                    try self.names.append(allocator, try bytes(name, true));
                }
            }
        }
        try self.navigate(initial);
        ui.close_callback = mainloop.erase(cancel);
        ui.shortcut = mainloop.erase(key);
        ui.show();
        ui.focus = null;
        return self;
    }
    fn freeResources(self: *Dialog) void {
        self.view.deinit(self.allocator);
        self.visible_entries.deinit(self.allocator);
        if (self.listing) |listing| listing.destroy();
        dbus.freeProperties(self.allocator, self.options);
        self.allocator.free(self.view.extras);
        for (self.filters.items) |filter| {
            self.allocator.free(filter.id);
            self.allocator.free(filter.rules);
        }
        self.filters.deinit(self.allocator);
        self.choices.deinit(self.allocator);
        self.names.deinit(self.allocator);
        self.rows.deinit(self.allocator);
        for (self.places.items) |place| self.allocator.free(place.path);
        self.places.deinit(self.allocator);
        for (self.history.items) |path| self.allocator.free(path);
        self.history.deinit(self.allocator);
        self.initial_file.deinit(self.allocator);
        self.overwrite.deinit(self.allocator);
        self.clearResults();
    }
    fn addPlace(self: *Dialog, label: []const u8, path: []const u8, icon: []const u8) !void {
        for (self.places.items) |place| if (std.mem.eql(u8, place.path, path)) return;
        try self.places.ensureUnusedCapacity(self.allocator, 1);
        const owned = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned);
        self.places.appendAssumeCapacity(.{ .item = try self.ui.add(.button, label, false), .path = owned, .icon = icon });
    }
    fn addBookmarks(self: *Dialog) !void {
        const allocator = self.allocator;
        const filename = try std.fmt.allocPrint(allocator, "{s}/gtk-3.0/bookmarks", .{self.window.resources.dirs().config});
        defer allocator.free(filename);
        // A missing or unreadable bookmarks file only leaves the bookmarks out.
        const contents = disk.readFile(allocator, self.window.io, filename, 1 << 20) catch |err| switch (err) {
            error.OutOfMemory => |e| oom(e),
            else => return,
        };
        defer allocator.free(contents);
        var lines = std.mem.splitScalar(u8, contents, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, "\r");
            const split = std.mem.indexOfScalar(u8, trimmed, ' ') orelse trimmed.len;
            if (!std.mem.startsWith(u8, trimmed, "file://")) continue;
            const path = (try disk.pathFromUri(allocator, trimmed[0..split])) orelse continue;
            defer allocator.free(path);
            if (!disk.isDirectory(self.window.io, path)) continue;
            const label = if (split < trimmed.len) trimmed[split + 1 ..] else std.fs.path.basename(path);
            if (!std.unicode.utf8ValidateSlice(label)) continue;
            try self.addPlace(label, path, "folder-symbolic");
        }
    }
    fn layout(ui: *form.Form) void {
        @as(*Dialog, @ptrCast(@alignCast(ui.context))).view.layout(ui);
    }
    fn paint(ui: *form.Form, target: @import("desktop-raster.zig").Buffer, scale: u32) !void {
        try @as(*Dialog, @ptrCast(@alignCast(ui.context))).view.paint(ui, target, scale);
    }
    pub fn scrollBy(self: *Dialog, delta: f64) void {
        self.view.offset = std.math.clamp(self.view.offset + delta, 0, self.view.maxOffset());
        self.renderRows();
    }
    fn activated(self: *Dialog, id: usize) void {
        for (self.rows.items) |row| if (row.item == id) return self.openEntry(row.entry);
    }
    fn openEntry(self: *Dialog, index: usize) void {
        const entry = &self.listing.?.entries.items[index];
        if (!entry.directory) {
            entry.selected = true;
            self.accept();
            return;
        }
        const path = std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ self.folder, entry.name }) catch |err| oom(err);
        defer self.allocator.free(path);
        self.navigate(path) catch self.message("Unable to open folder.");
    }
    pub fn destroy(self: *Dialog) void {
        if (self.dead) return;
        self.dead = true;
        self.window.loop.cancel(&self.finish_idle);
        if (self.pending) |pending| pending.cancel();
        self.ui.deinit();
        if (self.pending_count == 0) self.release();
    }
    fn release(self: *Dialog) void {
        self.freeResources();
        self.allocator.destroy(self);
    }
    fn bytes(value: dbus.Value, basename: bool) ![]const u8 {
        const ptr = value.bytes;
        const count = ptr.len;
        if (count == 0 or count > 4096 or ptr[count - 1] != 0 or std.mem.indexOfScalar(u8, ptr[0 .. count - 1], 0) != null) return error.InvalidFileName;
        const path = ptr[0 .. count - 1];
        if (path.len == 0) return error.InvalidFileName;
        if (basename) {
            if (std.mem.eql(u8, path, ".") or std.mem.eql(u8, path, "..") or std.mem.indexOfScalar(u8, path, '/') != null) return error.InvalidFileName;
        } else if (!std.fs.path.isAbsolute(path)) return error.InvalidFileName;
        return path;
    }
    fn validateFilter(value: dbus.Value) !void {
        const fields = value.structure;
        if (fields[0].string.len > 1024) return error.InvalidFileFilter;
        const rules = fields[1].array.items;
        if (rules.len > 128) return error.InvalidFileFilter;
        for (rules) |rule| {
            if (rule.structure[0].uint32 > 1 or rule.structure[1].string.len > 4096) return error.InvalidFileFilter;
        }
    }
    fn addFilter(self: *Dialog, value: dbus.Value) !void {
        try validateFilter(value);
        // Names and patterns borrow from value, which lives in self.options.
        const allocator = self.allocator;
        try self.filters.ensureUnusedCapacity(allocator, 1);
        const items = value.structure[1].array.items;
        const rules = try allocator.alloc(files.Rule, items.len);
        errdefer allocator.free(rules);
        for (rules, items) |*rule, item| rule.* = .{ .mime = item.structure[0].uint32 == 1, .pattern = item.structure[1].string };
        const id = try std.fmt.allocPrint(allocator, "{d}", .{self.filters.items.len});
        self.filters.appendAssumeCapacity(.{ .value = value, .id = id, .name = value.structure[0].string, .rules = rules });
    }
    fn configureFilters(self: *Dialog) !void {
        if (try option(self.options, "filters", "a(sa(us))")) |filters| {
            if (filters.array.items.len > 64) return error.TooManyFileFilters;
            for (filters.array.items) |value| try self.addFilter(value);
        }
        var selected: usize = 0;
        if (try option(self.options, "current_filter", "(sa(us))")) |value| {
            try validateFilter(value);
            if (self.filters.items.len == 0) try self.addFilter(value) else {
                var found = false;
                for (self.filters.items, 0..) |filter, index| if (std.mem.eql(u8, filter.name, value.structure[0].string)) {
                    selected = index;
                    found = true;
                    break;
                };
                if (!found) return error.InvalidFileFilter;
            }
        }
        if (self.filters.items.len > 0) {
            const id = try self.ui.add(.choice, "File type", false);
            self.view.filter = id;
            const options = try self.allocator.alloc(form.Option, self.filters.items.len);
            defer self.allocator.free(options);
            for (options, self.filters.items) |*entry, filter| entry.* = .{ .id = filter.id, .label = filter.name };
            try self.ui.setOptions(id, options);
            _ = self.ui.select(id, self.filters.items[selected].id);
        }
    }
    pub fn currentFilter(self: *const Dialog) ?Filter {
        const item = self.view.filter orelse return null;
        return self.filters.items[self.ui.get(item).selected.?];
    }
    fn configureChoices(self: *Dialog, readonly: bool) !void {
        if (try option(self.options, "choices", "a(ssa(ss)s)")) |choices| {
            if (choices.array.items.len > 32) return error.TooManyFileChoices;
            for (choices.array.items) |value| {
                const id = value.structure[0].string;
                const label = value.structure[1].string;
                const items = value.structure[2].array.items;
                const selected = value.structure[3].string;
                if (id.len == 0 or id.len > 128 or label.len > 4096 or items.len > 64) return error.InvalidFileChoice;
                for (self.choices.items) |choice| if (std.mem.eql(u8, choice.id, id)) return error.InvalidFileChoice;
                const is_boolean = items.len == 0;
                const item = try self.ui.add(if (is_boolean) .toggle else .choice, label, false);
                if (is_boolean) {
                    if (selected.len != 0 and !std.mem.eql(u8, selected, "true") and !std.mem.eql(u8, selected, "false")) return error.InvalidFileChoice;
                    self.ui.setChecked(item, std.mem.eql(u8, selected, "true"));
                } else {
                    var options: std.ArrayList(form.Option) = .empty;
                    defer options.deinit(self.allocator);
                    for (items) |entry| {
                        const option_id = entry.structure[0].string;
                        const option_label = entry.structure[1].string;
                        if (option_id.len == 0 or option_id.len > 128 or option_label.len > 4096) return error.InvalidFileChoice;
                        for (options.items) |previous| if (std.mem.eql(u8, previous.id, option_id)) return error.InvalidFileChoice;
                        try options.append(self.allocator, .{ .id = option_id, .label = option_label });
                    }
                    try self.ui.setOptions(item, options.items);
                    if (selected.len != 0 and !self.ui.select(item, selected)) return error.InvalidFileChoice;
                }
                try self.choices.append(self.allocator, .{ .id = id, .item = item, .boolean = is_boolean });
            }
        }
        if (readonly) self.read_only = try self.ui.add(.toggle, "Open files read-only", false);
    }
    fn message(self: *Dialog, value: []const u8) void {
        self.ui.setTitle(self.view.message, value);
    }
    pub fn navigate(self: *Dialog, path: []const u8) error{InvalidFileName}!void {
        if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidFileName;
        // History owns every folder; navigating through history reuses its entry.
        const copy = if (self.history_navigation) path else self.allocator.dupe(u8, path) catch |err| oom(err);
        // The location entry cannot show every path, such as one with a newline.
        self.ui.setValue(self.view.path, copy) catch {
            self.ui.setValue(self.view.path, "") catch unreachable;
        };
        self.ui.setValue(self.view.query, "") catch unreachable;
        if (!self.history_navigation) self.history.ensureUnusedCapacity(self.allocator, 1) catch |err| oom(err);
        const scan = files.Scan.start(self.allocator, self.window.io, self.window.loop, self.window.resources, copy, self) catch |err| oom(err);
        if (self.pending) |previous| previous.cancel();
        self.pending = scan;
        self.pending_count += 1;
        self.folder = copy;
        self.view.folder = copy;
        self.view.offset = 0;
        self.view.loading = true;
        self.view.count = 0;
        self.view.selected_count = 0;
        self.view.selected_name = "";
        self.view.rows = &.{};
        self.view.editing_location = false;
        self.ui.focus = null;
        self.view.searching = false;
        self.view.menu_open = false;
        self.view.options_open = false;
        self.selection_anchor = null;
        if (!self.history_navigation) {
            if (self.history.items.len != 0) {
                for (self.history.items[self.history_index + 1 ..]) |forward| self.allocator.free(forward);
                self.history.shrinkRetainingCapacity(self.history_index + 1);
            }
            self.history.appendAssumeCapacity(copy);
            self.history_index = self.history.items.len - 1;
        }
        self.ui.get(self.view.back).enabled = self.history_index > 0;
        self.ui.get(self.view.forward).enabled = self.history_index + 1 < self.history.items.len;
        self.overwrite.clearRetainingCapacity();
        self.initial_file.clearRetainingCapacity();
        self.accept_after_scan = false;
        self.rows.clearRetainingCapacity();
        self.visible_entries.clearRetainingCapacity();
        self.ui.truncate(self.dynamic_start);
        if (self.listing) |listing| listing.destroy();
        self.listing = null;
        self.ui.get(self.view.accept).enabled = false;
        self.message("Loading folder…");
    }
    pub fn scanned(self: *Dialog, scan: *files.Scan, failure: ?anyerror) void {
        self.pending_count -= 1;
        if (self.dead or self.pending != scan) {
            scan.destroy();
            if (self.dead and self.pending_count == 0) self.release();
            return;
        }
        self.pending = null;
        if (failure) |err| {
            self.view.loading = false;
            scan.destroy();
            self.message(if (err == error.DirectoryTooLarge) "Folder has too many files. Enter a more specific folder." else "Unable to read this folder. Check its path and permissions.");
            return;
        }
        self.listing = scan;
        self.view.loading = false;
        if (self.initial_file.items.len != 0) {
            for (scan.entries.items) |*entry| if (std.mem.eql(u8, entry.name, self.initial_file.items)) {
                entry.selected = true;
                break;
            };
            self.initial_file.clearRetainingCapacity();
        }
        self.rebuildRows();
        if (self.accept_after_scan) {
            self.accept_after_scan = false;
            self.accept();
        }
    }
    fn visible(self: *Dialog, entry: files.Entry) bool {
        if (entry.hidden and !self.ui.get(self.view.hidden).checked) return false;
        if (self.directory and !entry.directory) return false;
        const query = self.ui.get(self.view.query).value();
        if (std.ascii.findIgnoreCase(entry.label, query) == null) return false;
        return files.matches(entry, if (self.currentFilter()) |filter| filter.rules else &.{}, self.window.resources.mimeDatabase());
    }
    fn rebuildRows(self: *Dialog) void {
        self.visible_entries.clearRetainingCapacity();
        if (self.listing) |listing| for (listing.entries.items, 0..) |entry, i| {
            if (self.visible(entry)) self.visible_entries.append(self.allocator, i) catch |err| oom(err);
        };
        self.view.count = self.visible_entries.items.len;
        self.renderRows();
    }
    fn renderRows(self: *Dialog) void {
        self.view.rows = &.{};
        self.rows.clearRetainingCapacity();
        self.ui.updating = true;
        defer {
            self.ui.updating = false;
            self.view.rows = self.rows.items;
            self.ui.relayout();
        }
        self.ui.truncate(self.dynamic_start);
        const listing = self.listing orelse return;
        const first = @min(self.view.first(), self.visible_entries.items.len);
        const last = @min(first + window_items, self.visible_entries.items.len);
        for (self.visible_entries.items[first..last], first..) |index, ordinal| {
            const entry = listing.entries.items[index];
            const id = self.ui.add(.toggle, entry.label, false) catch |err| oom(@errorCast(err)); // only entries can fail otherwise
            self.ui.setChecked(id, entry.selected);
            const extension = std.fs.path.extension(entry.name);
            const icon: []const u8 = if (entry.directory)
                "folder"
            else if (std.ascii.eqlIgnoreCase(extension, ".pdf") or std.ascii.eqlIgnoreCase(extension, ".md"))
                "x-office-document"
            else if (entry.content_type) |mime|
                if (std.mem.startsWith(u8, mime, "image/"))
                    "image-x-generic"
                else if (std.mem.startsWith(u8, mime, "video/"))
                    "video-x-generic"
                else if (std.mem.startsWith(u8, mime, "audio/"))
                    "audio-x-generic"
                else if (std.mem.eql(u8, mime, "application/pdf"))
                    "application-pdf"
                else if (std.mem.indexOf(u8, mime, "zip") != null or std.mem.indexOf(u8, mime, "compressed") != null)
                    "package-x-generic"
                else
                    "text-x-generic"
            else
                "text-x-generic";
            self.rows.append(self.allocator, .{ .item = id, .entry = index, .ordinal = ordinal, .icon = icon, .size = entry.size, .modified = entry.modified, .directory = entry.directory }) catch |err| oom(err);
        }
        self.syncAccept();
        self.message("");
    }
    fn syncAccept(self: *Dialog) void {
        var selected = false;
        self.view.selected_count = 0;
        self.view.selected_size = 0;
        self.view.selected_name = "";
        if (self.listing) |listing| for (listing.entries.items) |entry| {
            if (entry.selected and self.visible(entry)) {
                selected = true;
                self.view.selected_count += 1;
                self.view.selected_size +|= if (entry.directory) 0 else entry.size;
                self.view.selected_name = entry.label;
                self.view.selected_directory = entry.directory;
            }
        };
        self.ui.get(self.view.accept).enabled = self.directory or (if (self.view.name) |id| self.ui.get(id).value().len > 0 else selected);
    }
    fn action(self: *Dialog, id: usize) void {
        if (self.finished) return;
        if (id == self.view.cancel) return self.finish(1, null);
        if (id == self.view.accept) return self.accept();
        self.overwrite.clearRetainingCapacity();
        if (id == self.view.location) {
            self.view.editing_location = true;
            self.view.searching = false;
            self.ui.relayout();
            self.ui.focusItem(self.view.path);
            self.ui.get(self.view.path).entry.?.buffer.selectAll();
        } else if (id == self.view.back or id == self.view.forward) {
            const previous = self.history_index;
            if (id == self.view.back and self.history_index > 0) self.history_index -= 1 else if (id == self.view.forward and self.history_index + 1 < self.history.items.len) self.history_index += 1 else return;
            self.history_navigation = true;
            defer self.history_navigation = false;
            self.navigate(self.history.items[self.history_index]) catch {
                self.history_index = previous;
                self.message("Unable to open folder.");
            };
        } else if (id == self.view.toggle_view) {
            self.view.grid = !self.view.grid;
            self.view.offset = 0;
            self.ui.relayout();
            self.renderRows();
        } else if (id == self.view.search or id == self.view.folder_search) {
            self.view.searching = !self.view.searching;
            self.view.editing_location = false;
            if (!self.view.searching) self.ui.setValue(self.view.query, "") catch unreachable;
            self.ui.relayout();
            if (self.view.searching) self.ui.focusItem(self.view.query);
            self.rebuildRows();
        } else if (id == self.view.menu or id == self.view.options) {
            if (id == self.view.menu) self.view.menu_open = !self.view.menu_open else self.view.options_open = !self.view.options_open;
            self.ui.relayout();
        } else {
            for (self.places.items) |place| if (place.item == id) return self.navigate(place.path) catch self.message("Unable to open folder.");
            for (self.rows.items) |row| if (row.item == id) {
                self.openEntry(row.entry);
                break;
            };
        }
    }
    fn changed(self: *Dialog, id: usize) void {
        if (self.finished) return;
        self.overwrite.clearRetainingCapacity();
        if (id == self.view.path) {
            self.initial_file.clearRetainingCapacity();
            self.accept_after_scan = false;
        }
        if (id == self.view.hidden or self.view.filter == id or id == self.view.query) {
            self.view.offset = 0;
            self.selection_anchor = null;
            if (self.listing) |listing| for (listing.entries.items) |*entry| {
                entry.selected = false;
            };
            self.rebuildRows();
        } else for (self.rows.items) |row| if (row.item == id) {
            self.view.menu_open = false;
            self.view.options_open = false;
            const selected = self.ui.get(id).checked;
            const control = self.ui.input_modifiers & keyboard.control != 0;
            const shift = self.ui.input_modifiers & keyboard.shift != 0;
            if (!self.multiple or (!control and !shift)) {
                for (self.listing.?.entries.items) |*entry| entry.selected = false;
                for (self.rows.items) |other| if (other.item != id) self.ui.setChecked(other.item, false);
            }
            const entry = &self.listing.?.entries.items[row.entry];
            entry.selected = if (self.multiple) selected else true;
            if (self.multiple and shift and self.selection_anchor != null) {
                const first = @min(row.ordinal, self.selection_anchor.?);
                const last = @max(row.ordinal, self.selection_anchor.?);
                for (self.visible_entries.items, 0..) |index, ordinal| self.listing.?.entries.items[index].selected = ordinal >= first and ordinal <= last;
                for (self.rows.items) |other| self.ui.setChecked(other.item, self.listing.?.entries.items[other.entry].selected);
            } else self.selection_anchor = row.ordinal;
            self.ui.setChecked(id, entry.selected);
            if (self.view.name) |name| if (selected) self.ui.setValue(name, entry.label) catch {}; // a name with a newline is left for the user to type
            self.ui.relayout();
            break;
        };
        self.syncAccept();
    }
    fn selectedPaths(self: *Dialog) error{InvalidFileName}!std.ArrayList([]const u8) {
        const separator = if (std.mem.endsWith(u8, self.folder, "/")) "" else "/";
        var selected: std.ArrayList([]const u8) = .empty;
        if (self.view.name) |id| {
            const name = self.ui.get(id).value();
            if (name.len == 0 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or std.mem.indexOfScalar(u8, name, '/') != null) return error.InvalidFileName;
            const path = std.fmt.allocPrint(self.allocator, "{s}{s}{s}", .{ self.folder, separator, name }) catch |err| oom(err);
            selected.append(self.allocator, path) catch |err| oom(err);
        } else if (self.listing) |listing| {
            for (listing.entries.items) |entry| if (entry.selected and self.visible(entry) and (self.directory or !entry.directory)) {
                const path = std.fmt.allocPrint(self.allocator, "{s}{s}{s}", .{ self.folder, separator, entry.name }) catch |err| oom(err);
                selected.append(self.allocator, path) catch |err| oom(err);
            };
        }
        if (self.directory and selected.items.len == 0) {
            const path = self.allocator.dupe(u8, self.folder) catch |err| oom(err);
            selected.append(self.allocator, path) catch |err| oom(err);
        }
        return selected;
    }
    pub fn accept(self: *Dialog) void {
        if (self.finished) return;
        if (self.pending != null) {
            self.accept_after_scan = true;
            return;
        }
        if (self.listing == null) return;
        if (self.method == .open and !self.directory) {
            var folder: ?usize = null;
            var files_selected = false;
            for (self.listing.?.entries.items, 0..) |entry, index| if (entry.selected and self.visible(entry)) {
                if (entry.directory) folder = index else files_selected = true;
            };
            if (!files_selected) if (folder) |index| return self.openEntry(index);
        }
        if (self.method == .save) {
            const paths = self.selectedPaths() catch return self.message("Enter a file name without slashes.");
            defer {
                for (paths.items) |path| self.allocator.free(path);
                var owned = paths;
                owned.deinit(self.allocator);
            }
            const path = paths.items[0];
            const found = disk.kind(self.window.io, path);
            if (found == .directory) {
                self.navigate(path) catch self.message("Unable to open folder.");
                return;
            }
            if (found != .missing and !std.mem.eql(u8, self.overwrite.items, path)) {
                self.overwrite.clearRetainingCapacity();
                self.overwrite.appendSlice(self.allocator, path) catch |err| oom(err);
                self.message("This file exists. Select Save again to replace it, or edit the name.");
                return;
            }
        }
        const result = self.results() catch |err| return self.message(if (err == error.NoSelection) "Select a file before opening." else "Unable to select these files.");
        self.finish(0, result);
    }
    pub fn cancel(self: *Dialog) void {
        self.finish(1, null);
    }
    fn key(self: *Dialog, symbol: u32, modifiers: u32) bool {
        if (self.finished) return false;
        self.ui.input_modifiers = modifiers;
        if (symbol == 0xff1b and (self.view.menu_open or self.view.options_open or self.view.editing_location or self.view.searching)) {
            self.view.menu_open = false;
            self.view.options_open = false;
            self.view.editing_location = false;
            self.view.searching = false;
            self.ui.expanded = null;
            self.ui.setValue(self.view.query, "") catch unreachable;
            self.rebuildRows();
            self.ui.focus = null;
            return true;
        }
        if ((symbol == 'l' or symbol == 'L') and modifiers & keyboard.control != 0) {
            self.view.editing_location = true;
            self.view.searching = false;
            self.ui.relayout();
            self.ui.focusItem(self.view.path);
            self.ui.get(self.view.path).entry.?.buffer.selectAll();
            self.ui.redraw();
            return true;
        }
        if ((symbol == 'f' or symbol == 'F') and modifiers & keyboard.control != 0) {
            if (!self.view.searching) action(self, self.view.search);
            return true;
        }
        if ((symbol == '1' or symbol == '2') and modifiers & keyboard.control != 0) {
            if (self.view.grid != (symbol == '2')) action(self, self.view.toggle_view);
            return true;
        }
        if ((symbol == 'h' or symbol == 'H') and modifiers & keyboard.control != 0) {
            self.ui.setChecked(self.view.hidden, !self.ui.get(self.view.hidden).checked);
            changed(self, self.view.hidden);
            return true;
        }
        if (modifiers & keyboard.alt != 0) switch (symbol) {
            0xff51 => {
                action(self, self.view.back);
                return true;
            },
            0xff53 => {
                action(self, self.view.forward);
                return true;
            },
            0xff52 => {
                const path = std.fs.path.dirname(self.folder) orelse "/";
                const owned = self.allocator.dupe(u8, path) catch |err| oom(err);
                defer self.allocator.free(owned);
                self.navigate(owned) catch self.message("Enter an absolute folder path.");
                return true;
            },
            else => {},
        };
        if ((symbol == 's' or symbol == 'S' or symbol == 'o' or symbol == 'O') and modifiers & keyboard.alt != 0) {
            self.accept();
            return true;
        }
        if (!self.view.editing_location and (!self.view.searching or self.ui.focus != self.view.query or symbol == 0xff54) and (self.view.name == null or self.ui.focus != self.view.name) and self.ui.expanded == null) {
            var ordinal: usize = 0;
            var focused = false;
            if (self.ui.focus) |id| for (self.rows.items) |row| if (row.item == id) {
                ordinal = row.ordinal;
                focused = true;
                break;
            };
            const count = self.visible_entries.items.len;
            if (count > 0 and (symbol == 0xff51 or symbol == 0xff52 or symbol == 0xff53 or symbol == 0xff54 or symbol == 0xff50 or symbol == 0xff57)) {
                const step = if (symbol == 0xff52 or symbol == 0xff54) self.view.columns else 1;
                ordinal = if (!focused and symbol != 0xff57) 0 else switch (symbol) {
                    0xff51, 0xff52 => ordinal -| step,
                    0xff50 => 0,
                    0xff57 => count - 1,
                    else => @min(count - 1, ordinal + step),
                };
                self.view.reveal(ordinal);
                self.renderRows();
                for (self.rows.items) |row| if (row.ordinal == ordinal) {
                    self.ui.focusItem(row.item);
                    self.ui.setChecked(row.item, true);
                    changed(self, row.item);
                    break;
                };
                return true;
            }
            if (self.multiple and (symbol == 'a' or symbol == 'A') and modifiers & keyboard.control != 0 and self.ui.focus != self.view.query) {
                if (self.listing) |listing| for (self.visible_entries.items) |index| {
                    listing.entries.items[index].selected = self.directory or !listing.entries.items[index].directory;
                };
                self.renderRows();
                return true;
            }
        }
        if (symbol != 0xff0d and symbol != 0xff8d) return false;
        if (self.ui.focus) |id| for (self.rows.items) |row| if (row.item == id) {
            self.openEntry(row.entry);
            return true;
        };
        if (self.ui.focus != self.view.path) {
            self.accept();
            return true;
        }
        const path = self.ui.get(self.view.path).value();
        if (!std.fs.path.isAbsolute(path)) {
            self.message("Enter an absolute folder or file path.");
            return true;
        }
        if (disk.isDirectory(self.window.io, path)) {
            self.navigate(path) catch self.message("Unable to open folder.");
        } else if (!self.directory) {
            // path is the location entry's text, which navigate replaces, so copy its parts first.
            const name = self.allocator.dupe(u8, std.fs.path.basename(path)) catch |err| oom(err);
            defer self.allocator.free(name);
            const folder = self.allocator.dupe(u8, std.fs.path.dirname(path) orelse "/") catch |err| oom(err);
            defer self.allocator.free(folder);
            self.initial_file.ensureTotalCapacity(self.allocator, name.len) catch |err| oom(err);
            if (self.view.name) |id| self.ui.setValue(id, name) catch {};
            self.navigate(folder) catch {
                self.message("Unable to open folder.");
                return true;
            };
            self.initial_file.appendSliceAssumeCapacity(name);
            self.accept_after_scan = true;
        }
        return true;
    }
    fn finish(self: *Dialog, code: u32, result: ?portal_options.Dict) void {
        if (self.finished) return;
        self.finished = true;
        self.window.hide();
        if (self.ui.dispatching) {
            self.finish_code = code;
            self.finish_result = result orelse portal_options.empty;
            self.window.loop.later(&self.finish_idle, self, deliverFinish);
        } else self.request.dialogFinished(code, result orelse portal_options.empty);
    }
    fn deliverFinish(self: *Dialog) void {
        self.request.dialogFinished(self.finish_code, self.finish_result);
    }
    /// Builds the response in result_* storage, which the dialog frees in freeResources.
    fn results(self: *Dialog) !portal_options.Dict {
        const allocator = self.allocator;
        errdefer self.clearResults();
        const selected = try self.selectedPaths();
        defer {
            for (selected.items) |path| allocator.free(path);
            var owned = selected;
            owned.deinit(allocator);
        }
        if (selected.items.len == 0) return error.NoSelection;
        if (self.method == .save_files) {
            const directory = selected.items[0];
            for (self.names.items) |name| {
                var renamed: ?[]u8 = null;
                defer if (renamed) |value| allocator.free(value);
                var suffix: usize = 0;
                while (true) {
                    const child = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ directory, renamed orelse name });
                    defer allocator.free(child);
                    try self.result_uris.ensureUnusedCapacity(allocator, 1);
                    const uri = try disk.fileUri(allocator, child);
                    var duplicate = false;
                    for (self.result_uris.items) |previous| if (std.mem.eql(u8, previous.string, uri)) {
                        duplicate = true;
                        break;
                    };
                    if (disk.kind(self.window.io, child) == .missing and !duplicate) {
                        self.result_uris.appendAssumeCapacity(.{ .string = uri });
                        break;
                    }
                    allocator.free(uri);
                    suffix += 1;
                    if (suffix > 10000) return error.TooManyExistingFiles;
                    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse name.len;
                    const split = if (dot == 0) name.len else dot;
                    const next = try std.fmt.allocPrint(allocator, "{s}({d}){s}", .{ name[0..split], suffix, name[split..] });
                    if (renamed) |value| allocator.free(value);
                    renamed = next;
                }
            }
        } else {
            try self.result_uris.ensureUnusedCapacity(allocator, selected.items.len);
            for (selected.items) |path| self.result_uris.appendAssumeCapacity(.{ .string = try disk.fileUri(allocator, path) });
        }
        try self.result_choices.ensureUnusedCapacity(allocator, self.choices.items.len);
        for (self.choices.items) |choice| {
            const value: []const u8 = if (choice.boolean) (if (self.ui.get(choice.item).checked) "true" else "false") else self.ui.get(choice.item).selectedId().?;
            const copy = try allocator.dupe(u8, value);
            errdefer allocator.free(copy);
            const pair = try allocator.dupe(dbus.Value, &.{ .{ .string = choice.id }, .{ .string = copy } });
            self.result_choices.appendAssumeCapacity(.{ .structure = pair });
        }
        try self.result_entries.ensureUnusedCapacity(allocator, 4);
        self.result_entries.appendAssumeCapacity(.{ .key = "uris", .value = .{ .array = .{ .element = "s", .items = self.result_uris.items } } });
        if (self.currentFilter()) |filter| self.result_entries.appendAssumeCapacity(.{ .key = "current_filter", .value = filter.value });
        self.result_entries.appendAssumeCapacity(.{ .key = "choices", .value = .{ .array = .{ .element = "(ss)", .items = self.result_choices.items } } });
        const writable = if (self.read_only) |id| !self.ui.get(id).checked else true;
        self.result_entries.appendAssumeCapacity(.{ .key = "writable", .value = .{ .boolean = writable } });
        return .{ .entries = self.result_entries.items };
    }
    fn clearResults(self: *Dialog) void {
        for (self.result_uris.items) |uri| self.allocator.free(uri.string);
        self.result_uris.clearAndFree(self.allocator);
        for (self.result_choices.items) |choice| {
            self.allocator.free(choice.structure[1].string);
            self.allocator.free(choice.structure);
        }
        self.result_choices.clearAndFree(self.allocator);
        self.result_entries.clearAndFree(self.allocator);
    }
};
