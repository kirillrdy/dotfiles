//! Isolated desktop-entry, native-control and launch integration checks.
const std = @import("std");
const desktop = @import("desktop");
const apps = desktop.apps;
const decode = desktop.decode;
const icons = desktop.icons;
const keyboard = desktop.keyboard;
const mainloop = desktop.mainloop;
const Resources = desktop.Resources;
const assert = std.debug.assert;
const fixture_util = @import("fixture-util.zig");
const eq = fixture_util.assertEq;
fn pump(io: std.Io, loop: *mainloop.MainLoop) void {
    fixture_util.pumpFor(io, loop, 100_000);
}
fn firstName(launcher: *apps.Launcher) []const u8 {
    return launcher.first().?.name;
}
pub fn main(ctx: fixture_util.Context) !void {
    const environ = ctx.environ;
    const loop = ctx.loop;
    const allocator = ctx.arena;
    const args = ctx.args;
    if (args.len == 3 and std.mem.eql(u8, args[1], "--record")) {
        try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = args[2], .data = "launched" });
        return;
    }
    // GLib can cache XDG paths in library constructors, before main. Re-exec
    // with the isolated paths already in the environment.
    if (environ.get("DESKTOP_APPS_FIXTURE_ROOT") == null) {
        const root = try desktop.paths.createTemporaryDirectory(allocator, ctx.io, environ, "desktop-apps-");
        defer std.Io.Dir.cwd().deleteTree(ctx.io, root) catch {};
        var env = try environ.clone(allocator);
        for ([_][]const u8{ "DESKTOP_APPS_FIXTURE_ROOT", "XDG_DATA_HOME", "XDG_DATA_DIRS", "XDG_CONFIG_HOME", "XDG_CONFIG_DIRS", "XDG_CACHE_HOME" }) |key| try env.put(key, root);
        try env.put("XDG_CURRENT_DESKTOP", "wlroots");
        try env.put("LANGUAGE", "C");
        var child = try std.process.spawn(ctx.io, .{ .argv = &.{args[0]}, .environ_map = &env });
        const term = try child.wait(ctx.io);
        if (term != .exited or term.exited != 0) return error.FixtureFailed;
        return;
    }
    const base = environ.get("DESKTOP_APPS_FIXTURE_ROOT").?;
    const applications = try std.fmt.allocPrint(allocator, "{s}/applications", .{base});
    try std.Io.Dir.createDirAbsolute(ctx.io, applications, .default_dir);
    const theme = try std.fmt.allocPrint(allocator, "{s}/icons/hicolor", .{base});
    const icon_directory = try std.fmt.allocPrint(allocator, "{s}/scalable/apps", .{theme});
    try std.Io.Dir.cwd().createDirPath(ctx.io, icon_directory);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fmt.allocPrint(allocator, "{s}/index.theme", .{theme}),
        .data = "[Icon Theme]\nName=Fixture\nDirectories=scalable/apps\n[scalable/apps]\nSize=96\nMinSize=1\nMaxSize=512\nType=Scalable\nContext=Applications\n",
    });
    try std.Io.Dir.cwd().writeFile(ctx.io, .{
        .sub_path = try std.fmt.allocPrint(allocator, "{s}/desktop-apps-fixture-icon.svg", .{icon_directory}),
        .data = "<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"96\" height=\"96\"><rect width=\"96\" height=\"96\" fill=\"red\"/></svg>",
    });
    const fixtures = [_]struct { name: []const u8, text: []const u8 }{
        .{ .name = "a", .text = "Name=A Text Editor\n" },
        .{ .name = "b", .text = "Name=Text Editor\n" },
        .{ .name = "c", .text = "Name=Straße\n" },
        .{ .name = "d", .text = "Name=Café\n" },
        .{ .name = "hidden", .text = "Name=Hidden\nHidden=true\n" },
        .{ .name = "nodisplay", .text = "Name=Invisible\nNoDisplay=true\n" },
        .{ .name = "only", .text = "Name=GNOME only\nOnlyShowIn=GNOME;\n" },
        .{ .name = "not", .text = "Name=Not wlroots\nNotShowIn=wlroots;\n" },
        .{ .name = "try", .text = "Name=Missing executable\nTryExec=/nonexistent-desktop-apps-fixture\n" },
    };
    for (fixtures) |fixture| {
        try std.Io.Dir.cwd().writeFile(ctx.io, .{
            .sub_path = try std.fmt.allocPrint(allocator, "{s}/{s}.desktop", .{ applications, fixture.name }),
            .data = try std.fmt.allocPrint(allocator, "[Desktop Entry]\nType=Application\nExec=/proc/self/exe\nComment=unrelated description\n{s}", .{fixture.text}),
        });
    }
    var resources: Resources = .init(ctx.gpa, std.heap.page_allocator, ctx.io, environ);
    defer resources.deinit();
    const svg = icons.load(&resources, ctx.gpa, "desktop-apps-fixture-icon", 96, 1, null).?;
    defer decode.free(ctx.gpa, svg);
    assert(svg.width == 96 and svg.height == 96);
    var launcher = apps.Launcher.init(ctx.gpa, ctx.io, environ, loop, &resources);
    defer launcher.deinit();
    launcher.bind();
    try launcher.load();
    // Nix's patched GIO also searches installed profiles outside XDG_DATA_DIRS.
    var fixture_count: usize = 0;
    for (launcher.entries.items) |item| {
        const filename = item.info.filename orelse continue;
        if (std.mem.startsWith(u8, filename, applications)) fixture_count += 1;
    }
    assert(fixture_count == 4);
    launcher.present();
    pump(ctx.io, loop);
    try launcher.setSearch("EDITOR");
    eq(firstName(&launcher), "A Text Editor");
    try launcher.setSearch("text");
    eq(firstName(&launcher), "Text Editor");
    try launcher.setSearch("STRASSE");
    eq(firstName(&launcher), "Straße");
    try launcher.setSearch("Cafe\xcc\x81");
    eq(firstName(&launcher), "Café");
    for ([_][*:0]const u8{ "unrelated", "/proc/self/exe", "txed", "missing" }) |query| {
        try launcher.setSearch(std.mem.span(query));
        assert(launcher.first() == null);
        assert(launcher.visible.items.len == 0);
    }
    launcher.present();
    pump(ctx.io, loop);
    assert(launcher.visible.items.len > 0);
    eq(launcher.searchText(), "");

    // Paging and keyboard selection must stay on valid results, including the
    // last partial page. Exercise actual native input-method commits as well.
    for (0..30) |index| {
        const source = try std.fmt.allocPrint(allocator, "[Desktop Entry]\nType=Application\nName=Paged fixture {d:0>2}\nExec=true\n", .{index});
        const info = (try apps.App.parse(ctx.gpa, ctx.io, environ, source, "", null)).?;
        try launcher.add(info);
        info.unref();
    }
    try launcher.setSearch("Paged fixture");
    pump(ctx.io, loop);
    try std.testing.expectEqual(@as(usize, 30), launcher.visible.items.len);
    launcher.focusGrid();
    pump(ctx.io, loop);
    var navigation = apps.KeyEvent{ .state = 0, .keyval = 0xff56 };
    assert(apps.keyPress(&launcher, &navigation));
    try std.testing.expectEqual(@as(usize, 1), launcher.page);
    try std.testing.expectEqual(@as(usize, 24), launcher.selected);
    navigation.keyval = 0xff57; // End
    _ = apps.keyPress(&launcher, &navigation);
    try std.testing.expectEqual(@as(usize, 29), launcher.selected);
    navigation.keyval = keyboard.keys.Right;
    _ = apps.keyPress(&launcher, &navigation);
    try std.testing.expectEqual(@as(usize, 29), launcher.selected);
    navigation.keyval = 0xff50; // Home
    _ = apps.keyPress(&launcher, &navigation);
    assert(launcher.page == 0 and launcher.selected == 0);
    try launcher.setSearch("Paged fixture 29");
    assert(launcher.page == 0 and launcher.visible.items.len == 1);
    launcher.present();
    pump(ctx.io, loop);
    // A headless compositor may have no keyboard device/focus yet.
    launcher.search_input.?.focus(true);
    try launcher.search_input.?.insert("東京");
    eq(launcher.searchText(), "東京");
    assert(launcher.visible.items.len == 0);
    try launcher.reload();
    launcher.present();
    pump(ctx.io, loop);

    // Verify desktop Exec quoting/field expansion for terminal applications.
    const data = "[Desktop Entry]\nType=Application\nName=Terminal Fixture\nIcon=utilities-terminal\nTerminal=true\nExec=/proc/self/exe \"two words\" %c %i %% %F %u\n";
    const terminal = (try apps.App.parse(ctx.gpa, ctx.io, environ, data, "terminal-fixture.desktop", null)).?;
    defer terminal.unref();
    const argv = try terminal.launchArgs(allocator);
    const expected = [_][]const u8{ "ghostty", "-e", "/proc/self/exe", "two words", "Terminal Fixture", "--icon", "utilities-terminal", "%" };
    assert(argv.len == expected.len);
    for (argv, expected) |actual, want| eq(actual, want);

    // A failed launch must leave the grid visible and show an actionable error.
    const failing = try apps.App.fromCommandLine(ctx.gpa, "/nonexistent-desktop-apps-fixture", "Broken");
    defer failing.unref();
    assert(!launcher.launch(failing));
    assert(launcher.visible_window);
    assert(launcher.status.len != 0);

    // Exercise Escape and repeat activation, including clearing a stale query.
    var escape = apps.KeyEvent{ .state = 0, .keyval = keyboard.keys.Escape };
    assert(apps.keyPress(&launcher, &escape));
    assert(!launcher.visible_window);
    var state: ?apps.Launcher = null;
    defer if (state) |*instance| instance.deinit();
    apps.activate(ctx.gpa, ctx.io, environ, loop, &resources, &state);
    const window = state.?.host.?.surface.?;
    assert(state.?.visible_window);
    try state.?.setSearch("stale");
    apps.activate(ctx.gpa, ctx.io, environ, loop, &resources, &state);
    assert(!state.?.visible_window);
    apps.activate(ctx.gpa, ctx.io, environ, loop, &resources, &state);
    assert(state.?.host.?.surface.? == window and state.?.visible_window);
    eq(state.?.searchText(), "");
    state.?.hide();

    launcher.present();
    const marker = try std.fmt.allocPrint(allocator, "{s}/launched", .{base});
    var command: std.ArrayList(u8) = .empty;
    try apps.appinfo.shellQuote(allocator, &command, args[0]);
    try command.appendSlice(allocator, " --record ");
    try apps.appinfo.shellQuote(allocator, &command, marker);
    const success = try apps.App.fromCommandLine(ctx.gpa, command.items, "Launch fixture");
    defer success.unref();
    assert(launcher.launch(success));
    assert(!launcher.visible_window);
    const deadline = @divTrunc(std.Io.Clock.awake.now(ctx.io).toMicroseconds(), 1000) + 5000;
    while (@divTrunc(std.Io.Clock.awake.now(ctx.io).toMicroseconds(), 1000) < deadline) {
        if (std.Io.Dir.openFileAbsolute(ctx.io, marker, .{})) |file| {
            file.close(ctx.io);
            break;
        } else |_| {}
        pump(ctx.io, loop);
    }
    const recorded = try std.Io.Dir.cwd().readFileAlloc(ctx.io, marker, allocator, .limited(1024));
    eq(recorded, "launched");

    // Render a screenshot when explicitly requested for visual inspection.
    if (environ.get("DESKTOP_APPS_SCREENSHOT")) |path| {
        launcher.present();
        pump(ctx.io, loop);
        const host = launcher.host.?;
        const scale = host.surface.?.output.scale;
        const width = host.surface.?.width * scale;
        const height = host.surface.?.height * scale;
        const pixels = ctx.gpa.alloc(u32, width * height) catch @panic("out of memory");
        defer ctx.gpa.free(pixels);
        @memset(pixels, 0);
        apps.Host.draw(host, .{ .pixels = pixels, .width = width, .height = height });
        const encoded = desktop.png.encode(ctx.gpa, .{ .pixels = std.mem.sliceAsBytes(pixels), .width = width, .height = height, .stride = width * 4, .alpha = true }) catch @panic("PNG encoding failed");
        defer ctx.gpa.free(encoded);
        try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = encoded });
    }
    std.debug.print("desktop-apps: discovery, Unicode search, IME, paging, keyboard selection, terminal argv and launch lifecycle passed\n", .{});
}
