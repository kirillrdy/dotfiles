//! Native file controls under the headless compositor; portal result contracts.
const std = @import("std");
const keyboard = @import("desktop").keyboard;
const dbus = @import("desktop").dbus;
const mainloop = @import("desktop").mainloop;
const Dialog = @import("desktop").chooser.Dialog;
const fixture_util = @import("fixture-util.zig");
const pump = fixture_util.pump;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectStrings = std.testing.expectEqualStrings;
const Dict = dbus.Dict([]const u8, dbus.Value);
const text_filter: dbus.Value = .{ .structure = &.{ .{ .string = "Text" }, .{ .array = .{ .element = "(us)", .items = &.{.{ .structure = &.{ .{ .uint32 = 0 }, .{ .string = "*.txt" } } }} } } } };
const image_filter: dbus.Value = .{ .structure = &.{ .{ .string = "Images" }, .{ .array = .{ .element = "(us)", .items = &.{.{ .structure = &.{ .{ .uint32 = 1 }, .{ .string = "image/png" } } }} } } } };
const choices: dbus.Value = .{ .array = .{ .element = "(ssa(ss)s)", .items = &.{
    .{ .structure = &.{ .{ .string = "encoding" }, .{ .string = "Encoding" }, .{ .array = .{ .element = "(ss)", .items = &.{
        .{ .structure = &.{ .{ .string = "utf8" }, .{ .string = "UTF-8" } } },
        .{ .structure = &.{ .{ .string = "raw" }, .{ .string = "Raw" } } },
    } } }, .{ .string = "raw" } } },
    .{ .structure = &.{ .{ .string = "remember" }, .{ .string = "Remember" }, .{ .array = .{ .element = "(ss)", .items = &.{} } }, .{ .string = "true" } } },
} } };
const chosen: dbus.Value = .{ .array = .{ .element = "(ss)", .items = &.{
    .{ .structure = &.{ .{ .string = "encoding" }, .{ .string = "utf8" } } },
    .{ .structure = &.{ .{ .string = "remember" }, .{ .string = "false" } } },
} } };
/// Options holding one constant entry, in static memory.
fn oneOption(comptime key: []const u8, comptime value: dbus.Value) Dict {
    return .{ .entries = &.{.{ .key = key, .value = value }} };
}
/// Options with `current_folder` set to `root` as a nul-terminated byte string.
const Builder = struct {
    allocator: std.mem.Allocator,
    folder: []const u8,
    entries: std.ArrayList(Dict.Entry) = .empty,
    fn init(allocator: std.mem.Allocator, root: []const u8) Builder {
        var self: Builder = .{ .allocator = allocator, .folder = std.fmt.allocPrint(allocator, "{s}\x00", .{root}) catch @panic("out of memory") };
        self.put("current_folder", .{ .bytes = self.folder });
        return self;
    }
    fn deinit(self: *Builder) void {
        self.entries.deinit(self.allocator);
        self.allocator.free(self.folder);
    }
    fn put(self: *Builder, key: []const u8, value: dbus.Value) void {
        self.entries.append(self.allocator, .{ .key = key, .value = value }) catch @panic("out of memory");
    }
    fn dict(self: *const Builder) Dict {
        return .{ .entries = self.entries.items };
    }
};
fn lookup(result: Dict, key: []const u8) ?dbus.Value {
    for (result.entries) |entry| if (std.mem.eql(u8, entry.key, key)) return entry.value;
    return null;
}
const Done = struct {
    allocator: std.mem.Allocator,
    code: ?u32 = null,
    result: Dict = .{ .entries = &.{} },
    fn completed(self: *Done, code: u32, result: Dict) void {
        self.code = code;
        // Results are only borrowed for the call.
        const copy = dbus.cloneProperties(self.allocator, result) catch @panic("out of memory");
        dbus.freeProperties(self.allocator, self.result);
        self.result = copy;
    }
    fn deinit(self: *Done) void {
        dbus.freeProperties(self.allocator, self.result);
    }
    fn accept(self: *Done, dialog: *Dialog) !void {
        const io = dialog.window.io;
        const deadline = std.Io.Clock.awake.now(io).toMicroseconds() + 5_000_000;
        while (self.code == null and std.Io.Clock.awake.now(io).toMicroseconds() < deadline) {
            pump(io, dialog.window.loop);
            dialog.accept();
        }
        try expectEqual(@as(?u32, 0), self.code);
    }
};
fn loaded(dialog: *Dialog) !void {
    const io = dialog.window.io;
    const deadline = std.Io.Clock.awake.now(io).toMicroseconds() + 5_000_000;
    while (dialog.pending != null and std.Io.Clock.awake.now(io).toMicroseconds() < deadline) pump(io, dialog.window.loop);
    try expect(dialog.pending == null and dialog.listing != null);
}
fn select(dialog: *Dialog, paths: []const []const u8) !void {
    try loaded(dialog);
    for (paths) |path| try dialog.selectPath(path);
}
fn uris(result: Dict) []const dbus.Value {
    return lookup(result, "uris").?.array.items;
}
fn checkUri(allocator: std.mem.Allocator, result: Dict, expected: []const u8) !void {
    const uri = try @import("desktop").paths.fileUri(allocator, expected);
    defer allocator.free(uri);
    var found = false;
    for (uris(result)) |item| {
        if (std.mem.eql(u8, uri, item.string)) found = true;
    }
    if (!found) std.debug.print("expected URI {s}, got {any}\n", .{ uri, lookup(result, "uris").? });
    try expect(found);
}
pub fn main(ctx: fixture_util.Context) !void {
    const environ = ctx.environ;
    const loop = ctx.loop;
    const io = ctx.io;
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer if (debug_allocator.deinit() == .leak) @panic("file chooser allocation leak");
    const allocator = debug_allocator.allocator();
    defer @import("desktop").window.deinit(loop);
    var resources: @import("desktop").Resources = .init(allocator, io, environ);
    defer resources.deinit();
    if (ctx.args.len != 2) return error.ExpectedFixtureDirectory;
    const root = ctx.args[1];
    const first = try std.fmt.allocPrint(allocator, "{s}/one.txt", .{root});
    defer allocator.free(first);
    const report = try std.fmt.allocPrint(allocator, "{s}/report.txt", .{root});
    defer allocator.free(report);
    const unicode = try std.fmt.allocPrint(allocator, "{s}/日本語.txt", .{root});
    defer allocator.free(unicode);
    {
        var b = Builder.init(allocator, root);
        defer b.deinit();
        b.put("multiple", .{ .boolean = true });
        b.put("filters", .{ .array = .{ .element = "(sa(us))", .items = &.{ text_filter, image_filter } } });
        b.put("current_filter", text_filter);
        b.put("choices", choices);
        var done: Done = .{ .allocator = allocator };
        defer done.deinit();
        const dialog = try Dialog.create(allocator, io, environ, loop, &resources, "OpenFile", "", "Open fixture", b.dict(), mainloop.erase(Done.completed), &done);
        defer dialog.destroy();
        try expect(dialog.multiple);
        try expectStrings("Text", dialog.currentFilter().?.name);
        try expectEqual(@as(usize, 2), dialog.choices.items.len);
        try expectStrings("raw", dialog.ui.get(dialog.choices.items[0].item).selectedId().?);
        try expect(dialog.ui.get(dialog.choices.items[1].item).checked);
        _ = dialog.ui.select(dialog.choices.items[0].item, "utf8");
        dialog.ui.setChecked(dialog.choices.items[1].item, false);
        dialog.ui.setChecked(dialog.read_only.?, true);
        try select(dialog, &.{ first, unicode, report });
        try done.accept(dialog);
        try expectEqual(@as(usize, 3), uris(done.result).len);
        try checkUri(allocator, done.result, first);
        try checkUri(allocator, done.result, unicode);
        // Values are compared structurally, as g_variant_equal compared them.
        try std.testing.expectEqualDeep(text_filter, lookup(done.result, "current_filter").?);
        try expect(!lookup(done.result, "writable").?.boolean);
        try std.testing.expectEqualDeep(chosen, lookup(done.result, "choices").?);
    }
    {
        var b = Builder.init(allocator, root);
        defer b.deinit();
        b.put("current_name", .{ .string = "native-save.txt" });
        var done: Done = .{ .allocator = allocator };
        defer done.deinit();
        const dialog = try Dialog.create(allocator, io, environ, loop, &resources, "SaveFile", "", "Save fixture", b.dict(), mainloop.erase(Done.completed), &done);
        defer dialog.destroy();
        try expect(dialog.method == .save);
        try done.accept(dialog);
        const target = try std.fmt.allocPrint(allocator, "{s}/native-save.txt", .{root});
        defer allocator.free(target);
        try checkUri(allocator, done.result, target);
    }
    {
        var b = Builder.init(allocator, root);
        defer b.deinit();
        b.put("files", .{ .array = .{ .element = "ay", .items = &.{ .{ .bytes = "report.txt\x00" }, .{ .bytes = "report.txt\x00" } } } });
        var done: Done = .{ .allocator = allocator };
        defer done.deinit();
        const dialog = try Dialog.create(allocator, io, environ, loop, &resources, "SaveFiles", "", "Save files fixture", b.dict(), mainloop.erase(Done.completed), &done);
        defer dialog.destroy();
        try expect(dialog.directory);
        try loaded(dialog);
        try done.accept(dialog);
        const one = try std.fmt.allocPrint(allocator, "{s}/report(1).txt", .{root});
        defer allocator.free(one);
        const two = try std.fmt.allocPrint(allocator, "{s}/report(2).txt", .{root});
        defer allocator.free(two);
        try checkUri(allocator, done.result, one);
        try checkUri(allocator, done.result, two);
    }
    {
        var done: Done = .{ .allocator = allocator };
        defer done.deinit();
        const dialog = try Dialog.create(allocator, io, environ, loop, &resources, "OpenFile", "", "Cancel fixture", oneOption("directory", .{ .boolean = true }), mainloop.erase(Done.completed), &done);
        defer dialog.destroy();
        try expect(dialog.directory);
        dialog.cancel();
        try expectEqual(@as(?u32, 1), done.code);
    }
    {
        // An existing output requires a second, explicit acceptance. Editing
        // the name after the warning must not retain overwrite consent.
        var b = Builder.init(allocator, root);
        defer b.deinit();
        b.put("current_name", .{ .string = "report.txt" });
        var done: Done = .{ .allocator = allocator };
        defer done.deinit();
        const dialog = try Dialog.create(allocator, io, environ, loop, &resources, "SaveFile", "", "Overwrite fixture", b.dict(), mainloop.erase(Done.completed), &done);
        defer dialog.destroy();
        try loaded(dialog);
        dialog.accept();
        try expect(done.code == null);
        try expect(dialog.overwrite != null);
        dialog.ui.focusItem(dialog.name_item.?);
        try expect(dialog.ui.handleKey('a', keyboard.control));
        try expect(dialog.ui.handleKey('b', 0));
        try expect(dialog.overwrite == null);
        try dialog.ui.setText(dialog.name_item.?, "report.txt");
        dialog.accept();
        try expect(done.code == null);
        try done.accept(dialog);
        try checkUri(allocator, done.result, report);
    }
    {
        const left = try std.fmt.allocPrint(allocator, "{s}/folder-a", .{root});
        defer allocator.free(left);
        const right = try std.fmt.allocPrint(allocator, "{s}/folder-b", .{root});
        defer allocator.free(right);
        try std.Io.Dir.cwd().createDirPath(io, left);
        try std.Io.Dir.cwd().createDirPath(io, right);
        var b = Builder.init(allocator, root);
        defer b.deinit();
        b.put("directory", .{ .boolean = true });
        b.put("multiple", .{ .boolean = true });
        var done: Done = .{ .allocator = allocator };
        defer done.deinit();
        const dialog = try Dialog.create(allocator, io, environ, loop, &resources, "OpenFile", "", "Multiple folders fixture", b.dict(), mainloop.erase(Done.completed), &done);
        defer dialog.destroy();
        try loaded(dialog);
        try dialog.selectPath(left);
        try dialog.selectPath(right);
        try done.accept(dialog);
        try expectEqual(@as(usize, 2), uris(done.result).len);
        try checkUri(allocator, done.result, left);
        try checkUri(allocator, done.result, right);
    }
    {
        const hidden = try std.fmt.allocPrint(allocator, "{s}/.hidden.txt", .{root});
        defer allocator.free(hidden);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hidden, .data = "hidden" });
        for (0..600) |index| {
            const path = try std.fmt.allocPrint(allocator, "{s}/page-{d}.txt", .{ root, index });
            defer allocator.free(path);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "page" });
        }
        var b = Builder.init(allocator, root);
        defer b.deinit();
        var done: Done = .{ .allocator = allocator };
        defer done.deinit();
        const dialog = try Dialog.create(allocator, io, environ, loop, &resources, "OpenFile", "", "Scrolling fixture", b.dict(), mainloop.erase(Done.completed), &done);
        defer dialog.destroy();
        try loaded(dialog);
        try expect(dialog.view.count > 600);
        var second: usize = 0;
        var tenth: usize = 0;
        for (dialog.listing.?.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.name, "page-2.txt")) second = index;
            if (std.mem.eql(u8, entry.name, "page-10.txt")) tenth = index;
        }
        try expect(second < tenth);
        try expect(dialog.rows.items.len <= 512);
        dialog.scrollBy(100000);
        try expect(dialog.view.offset > 0);
        try expect(dialog.rows.items[0].ordinal > 0);
        try expect(dialog.rows.items.len <= 512);
        try expect(dialog.ui.shortcut.?(dialog, 0xff57, 0)); // End reveals and selects the last file.
        try expectEqual(dialog.view.count - 1, dialog.rows.items[dialog.rows.items.len - 1].ordinal);
        dialog.ui.activate(dialog.view.toggle_view);
        try expect(!dialog.view.grid and dialog.view.columns == 1);
        try expectEqual(@as(f64, 52), dialog.ui.get(dialog.rows.items[0].item).bounds.height);
        dialog.ui.activate(dialog.view.toggle_view);
        try expect(dialog.view.grid);
        try expect(dialog.ui.shortcut.?(dialog, 'f', keyboard.control));
        try dialog.ui.setText(dialog.view.query, "PAGE-599");
        dialog.ui.changed(dialog, dialog.view.query);
        try expectEqual(@as(usize, 1), dialog.view.count);
        try expect(dialog.ui.shortcut.?(dialog, 0xff1b, 0));
        try expect(dialog.view.count > 600);
        try std.testing.expectError(error.NoSelection, dialog.selectPath(hidden));
        _ = dialog.ui.shortcut.?(dialog, 'h', keyboard.control);
        try expectEqual(@as(f64, 0), dialog.view.offset);
        try dialog.selectPath(first);
        try dialog.selectPath(hidden);
        try done.accept(dialog);
        try expectEqual(@as(usize, 1), uris(done.result).len);
        try checkUri(allocator, done.result, hidden);
    }
    {
        var b = Builder.init(allocator, root);
        defer b.deinit();
        var done: Done = .{ .allocator = allocator };
        defer done.deinit();
        // Both scans may finish after the dialog has been destroyed. Neither
        // may touch its controls or deliver a portal response.
        const dialog = try Dialog.create(allocator, io, environ, loop, &resources, "OpenFile", "", "Cancelled scan fixture", b.dict(), mainloop.erase(Done.completed), &done);
        try dialog.navigate(root);
        dialog.destroy();
        for (0..100) |_| pump(io, loop);
        try expect(done.code == null);
    }
    {
        var done: Done = .{ .allocator = allocator };
        defer done.deinit();
        try std.testing.expectError(error.InvalidFileName, Dialog.create(allocator, io, environ, loop, &resources, "OpenFile", "", "Invalid", oneOption("current_folder", .{ .bytes = "/tmp" }), mainloop.erase(Done.completed), &done));
        try std.testing.expectError(error.InvalidFileFilter, Dialog.create(allocator, io, environ, loop, &resources, "OpenFile", "", "Invalid", oneOption("filters", .{ .array = .{ .element = "(sa(us))", .items = &.{.{ .structure = &.{ .{ .string = "Invalid" }, .{ .array = .{ .element = "(us)", .items = &.{.{ .structure = &.{ .{ .uint32 = 2 }, .{ .string = "*" } } }} } } } }} } }), mainloop.erase(Done.completed), &done));
        try std.testing.expectError(error.InvalidFileChoice, Dialog.create(allocator, io, environ, loop, &resources, "OpenFile", "", "Invalid", oneOption("choices", .{ .array = .{ .element = "(ssa(ss)s)", .items = &.{ .{ .structure = &.{ .{ .string = "same" }, .{ .string = "First" }, .{ .array = .{ .element = "(ss)", .items = &.{} } }, .{ .string = "true" } } }, .{ .structure = &.{ .{ .string = "same" }, .{ .string = "Second" }, .{ .array = .{ .element = "(ss)", .items = &.{} } }, .{ .string = "false" } } } } } }), mainloop.erase(Done.completed), &done));
    }
    // Drain cancelled asynchronous enumeration before the leak assertion.
    for (0..30) |_| pump(io, loop);
    std.debug.print("PASS native file dialogs: Unicode, filters, choices, read-only, overwrite consent, multi-save, multiple folders, virtual scrolling, keyboard selection, grid/list, search, hidden files, cancelled scans and invalid options\n", .{});
}
