const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_bin = b.option([]const u8, "test-bin", "Fixture installation directory relative to the prefix") orelse "bin";
    const fixture_install: std.Build.Step.InstallArtifact.Options = .{ .dest_dir = .{ .override = .{ .custom = test_bin } } };
    const desktop = b.createModule(.{
        .root_source_file = b.path("desktop-zig.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Wayland clients and the compositor use the native wire runtime; nothing links libwayland.
    // PipeWire is spoken natively too, and text is shaped, read and rasterized in Zig.
    // The process environment as Zig code sees it; nothing reads or writes libc's environ.
    const env = b.createModule(.{ .root_source_file = b.path("desktop-env.zig"), .target = target, .optimize = optimize });
    desktop.addImport("desktop-env", env);
    // Descriptor and socket helpers shared by the loops, Wayland and D-Bus.
    const fd = b.createModule(.{ .root_source_file = b.path("desktop-fd.zig"), .target = target, .optimize = optimize });
    desktop.addImport("desktop-fd", fd);
    // The event loop that the shell, the compositor thread and the audio session each run.
    const loop = b.createModule(.{ .root_source_file = b.path("desktop-loop.zig"), .target = target, .optimize = optimize });
    loop.addImport("desktop-fd", fd);
    desktop.addImport("desktop-loop", loop);
    const protocol_dir = requiredPath(b, "WAYLAND_PROTOCOLS_DIR");
    const wlr_protocols = requiredPath(b, "WLR_PROTOCOLS_DIR");
    const wayland_xml = requiredPath(b, "WAYLAND_XML");
    const protocol_files = [_]std.Build.LazyPath{
        .{ .cwd_relative = b.fmt("{s}/unstable/xdg-output/xdg-output-unstable-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/stable/xdg-shell/xdg-shell.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/stable/viewporter/viewporter.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/stable/linux-dmabuf/linux-dmabuf-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/staging/linux-drm-syncobj/linux-drm-syncobj-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/staging/fractional-scale/fractional-scale-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/unstable/xdg-decoration/xdg-decoration-unstable-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/unstable/wlr-layer-shell-unstable-v1.xml", .{wlr_protocols}) },
        .{ .cwd_relative = b.fmt("{s}/unstable/wlr-data-control-unstable-v1.xml", .{wlr_protocols}) },
        .{ .cwd_relative = b.fmt("{s}/staging/ext-image-capture-source/ext-image-capture-source-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/staging/ext-image-copy-capture/ext-image-copy-capture-v1.xml", .{protocol_dir}) },
        // From wlroots: neither wayland-protocols nor wlr-protocols ships these.
        b.path("virtual-keyboard-unstable-v1.xml"),
        .{ .cwd_relative = b.fmt("{s}/unstable/primary-selection/primary-selection-unstable-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/staging/single-pixel-buffer/single-pixel-buffer-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/staging/xdg-activation/xdg-activation-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/staging/cursor-shape/cursor-shape-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/unstable/wlr-virtual-pointer-unstable-v1.xml", .{wlr_protocols}) },
        .{ .cwd_relative = b.fmt("{s}/unstable/idle-inhibit/idle-inhibit-unstable-v1.xml", .{protocol_dir}) },
        .{ .cwd_relative = b.fmt("{s}/unstable/wlr-output-management-unstable-v1.xml", .{wlr_protocols}) },
    };
    // Native Wayland client: the wire runtime plus typed bindings for every protocol used.
    const wire = b.createModule(.{ .root_source_file = b.path("desktop-wire.zig"), .target = target, .optimize = optimize });
    wire.addImport("desktop-env", env);
    wire.addImport("desktop-fd", fd);
    // Native Wayland server runtime, sharing the wire encoding with the client.
    const wire_server = b.createModule(.{ .root_source_file = b.path("desktop-wire-server.zig"), .target = target, .optimize = optimize });
    wire_server.addImport("desktop-env", env);
    wire_server.addImport("desktop-fd", fd);
    wire_server.addImport("desktop-loop", loop);
    wire_server.addImport("wayland-wire", wire);
    const wayland_generator = b.addExecutable(.{ .name = "wayland-zig", .root_module = b.createModule(.{ .root_source_file = b.path("tools/wayland-zig.zig"), .target = b.graph.host, .optimize = optimize }) });
    const client_command = b.addRunArtifact(wayland_generator);
    const client_source = client_command.addOutputFileArg("wayland-client.zig");
    client_command.addFileArg(.{ .cwd_relative = wayland_xml });
    for (protocol_files) |xml| client_command.addFileArg(xml);
    const wayland_client = b.createModule(.{ .root_source_file = client_source, .target = target, .optimize = optimize });
    wayland_client.addImport("wayland-wire", wire);
    desktop.addImport("wayland-wire", wire);
    desktop.addImport("wayland-client", wayland_client);
    // Typed bindings for the native compositor, served by desktop-wire-server.zig.
    const server_bindings_command = b.addRunArtifact(wayland_generator);
    server_bindings_command.addArg("--server");
    const server_bindings_source = server_bindings_command.addOutputFileArg("wayland-server.zig");
    server_bindings_command.addFileArg(.{ .cwd_relative = wayland_xml });
    for (protocol_files) |xml| server_bindings_command.addFileArg(xml);
    const wayland_server = b.createModule(.{ .root_source_file = server_bindings_source, .target = target, .optimize = optimize });
    wayland_server.addImport("wayland-server-wire", wire_server);
    desktop.addImport("wayland-server-wire", wire_server);
    desktop.addImport("wayland-server", wayland_server);
    // The native compositor serves a keymap compiled at build time; it needs no xkbcommon at runtime.
    // Physical keyboards use the default layout with Caps Lock off.
    const default_keymap = b.addSystemCommand(&.{ "xkbcli", "compile-keymap", "--layout", "us", "--options", "caps:none" });
    const default_keymap_files = b.addWriteFiles();
    _ = default_keymap_files.addCopyFile(default_keymap.captureStdOut(.{}), "us.xkb");
    desktop.addImport("default-keymap", b.createModule(.{ .root_source_file = default_keymap_files.add("default-keymap.zig", "pub const text = @embedFile(\"us.xkb\");\n") }));
    // Unicode case folding and normalization tables, generated from the UCD.
    const ucd = requiredPath(b, "UNICODE_DATA_DIR");
    const unicode_generator = b.addExecutable(.{ .name = "unicode-tables", .root_module = b.createModule(.{ .root_source_file = b.path("tools/unicode-tables.zig"), .target = b.graph.host, .optimize = optimize }) });
    const unicode_command = b.addRunArtifact(unicode_generator);
    for ([_][]const u8{ "UnicodeData.txt", "CaseFolding.txt", "DerivedNormalizationProps.txt", "Scripts.txt", "PropertyValueAliases.txt", "DerivedCoreProperties.txt", "BidiMirroring.txt" }) |name| unicode_command.addFileArg(.{ .cwd_relative = b.fmt("{s}/{s}", .{ ucd, name }) });
    const unicode_tables = b.createModule(.{ .root_source_file = unicode_command.addOutputFileArg("unicode-tables.zig"), .target = target, .optimize = optimize });
    desktop.addImport("unicode-tables", unicode_tables);
    // Keysym names and characters, generated from xkbcommon's keysym header.
    const keysym_header = requiredPath(b, "XKB_KEYSYMS_HEADER");
    const keysym_generator = b.addExecutable(.{ .name = "keysym-tables", .root_module = b.createModule(.{ .root_source_file = b.path("tools/keysym-tables.zig"), .target = b.graph.host, .optimize = optimize }) });
    const keysym_command = b.addRunArtifact(keysym_generator);
    const keysym_tables = b.createModule(.{ .root_source_file = keysym_command.addOutputFileArg("keysym-tables.zig"), .target = target, .optimize = optimize });
    keysym_command.addFileArg(.{ .cwd_relative = keysym_header });
    desktop.addImport("keysym-tables", keysym_tables);
    // Native D-Bus client runtime, independent of GLib.
    const dbus = b.createModule(.{ .root_source_file = b.path("desktop-dbus.zig"), .target = target, .optimize = optimize });
    dbus.addImport("desktop-env", env);
    dbus.addImport("desktop-fd", fd);
    desktop.addImport("dbus", dbus);
    const integration_tests = b.option(bool, "integration-tests", "Include system and Wayland integration tests") orelse false;
    const options = b.addOptions();
    options.addOption(bool, "integration_tests", integration_tests);
    options.addOption([]const u8, "SOUND_FILE", b.graph.environ_map.get("DESKTOP_RUNTIME_SOUND_FILE") orelse "");
    for ([_][]const u8{ "CODEX_ICON", "DATA_DIRS", "XLOCALE_DIR" }) |name| {
        options.addOption(?[]const u8, name, b.graph.environ_map.get(b.fmt("DESKTOP_RUNTIME_{s}", .{name})));
    }
    desktop.addOptions("options", options);
    // Input uses Linux evdev and netlink uevents directly; nothing links libinput or libudev.
    // GPU compositing: Vulkan into buffers shared with the display. The API comes from
    // its C header, and the shaders are compiled to SPIR-V and embedded.
    const vulkan_header = b.addWriteFiles().add("vulkan.h", "#include <vulkan/vulkan_core.h>\n");
    const vulkan = b.addTranslateC(.{ .root_source_file = vulkan_header, .target = target, .optimize = optimize });
    vulkan.addIncludePath(.{ .cwd_relative = requiredPath(b, "VULKAN_INCLUDE_DIR") });
    desktop.addImport("vulkan", vulkan.createModule());
    for ([_][]const u8{ "vert", "frag" }) |stage| {
        const compile = b.addSystemCommand(&.{ "glslangValidator", "--quiet", "-V", "--target-env", "vulkan1.3", "-o" });
        const spirv = compile.addOutputFileArg(b.fmt("desktop-vulkan.{s}.spv", .{stage}));
        compile.addFileArg(b.path(b.fmt("desktop-vulkan.{s}", .{stage})));
        desktop.addAnonymousImport(b.fmt("desktop-vulkan.{s}.spv", .{stage}), .{ .root_source_file = spirv });
    }
    if (target.result.os.tag == .linux) desktop.linkSystemLibrary("vulkan", .{});
    const session = b.addExecutable(.{ .name = "desktop-zig", .root_module = desktop });
    b.installArtifact(session);
    const icons = b.addInstallDirectory(.{ .source_dir = b.path("desktop-icons"), .install_dir = .prefix, .install_subdir = "share/icons/hicolor/scalable/status" });
    b.getInstallStep().dependOn(&icons.step);
    b.step("shell", "Build the desktop shell").dependOn(&b.addInstallArtifact(session, .{}).step);

    // The panel's indicators as macOS menu bar items, painted by the same views.
    if (target.result.os.tag.isDarwin()) {
        const macos = b.createModule(.{ .root_source_file = b.path("desktop-macos.zig"), .target = target, .optimize = optimize, .link_libc = true });
        for (desktop.import_table.keys(), desktop.import_table.values()) |name, dependency| macos.addImport(name, dependency);
        // Nix provides the SDK through SDKROOT; elsewhere Zig finds the system SDK itself.
        if (b.graph.environ_map.get("SDKROOT")) |sdk| {
            macos.addSystemFrameworkPath(.{ .cwd_relative = b.fmt("{s}/System/Library/Frameworks", .{sdk}) });
            macos.addLibraryPath(.{ .cwd_relative = b.fmt("{s}/usr/lib", .{sdk}) });
        }
        macos.linkSystemLibrary("objc", .{});
        for ([_][]const u8{ "AppKit", "CoreGraphics", "CoreFoundation" }) |name| macos.linkFramework(name, .{});
        const menu_bar = b.addExecutable(.{ .name = "desktop-macos", .root_module = macos });
        const step = b.step("macos", "Build the macOS menu bar indicators");
        step.dependOn(&b.addInstallArtifact(menu_bar, .{}).step);
        step.dependOn(&icons.step);
        const run = b.addRunArtifact(menu_bar);
        run.step.dependOn(step);
        b.step("run-macos", "Run the macOS menu bar indicators").dependOn(&run.step);
    }

    // Zig collects tests from files in the root module, not imported modules.
    // Compile the same production files with the same dependencies in one test root.
    const test_module = b.createModule(.{ .root_source_file = b.path("desktop-tests.zig"), .target = target, .optimize = optimize, .link_libc = true });
    for (desktop.import_table.keys(), desktop.import_table.values()) |name, dependency| test_module.addImport(name, dependency);
    test_module.link_objects.appendSlice(b.graph.arena, desktop.link_objects.items) catch @panic("OOM");
    const tests = b.addTest(.{ .name = "desktop-tests", .root_module = test_module, .filters = if (integration_tests) &.{"integration:"} else &.{} });
    // Elsewhere the GPU compositor's Vulkan symbols stay unresolved; unit tests never reach them.
    if (target.result.os.tag != .linux) tests.linker_allow_shlib_undefined = true;
    b.step("test-binary", "Build tests for execution in a NixOS VM").dependOn(&b.addInstallArtifact(tests, fixture_install).step);
    const test_step = b.step("test", "Run unit and protocol checks");
    const unit_run = b.addRunArtifact(tests);
    test_step.dependOn(&unit_run.step);
    // The wire runtime is its own module, so its tests need their own root.
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "desktop-dbus-tests", .root_module = dbus })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "desktop-env-tests", .root_module = env })).step);
    // Descriptor passing, epoll and Wayland sockets are Linux kernel interfaces.
    if (target.result.os.tag == .linux) {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "desktop-wire-tests", .root_module = wire })).step);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "desktop-wire-server-tests", .root_module = wire_server })).step);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "desktop-fd-tests", .root_module = fd })).step);
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "desktop-loop-tests", .root_module = loop })).step);
    }
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "wayland-zig-tests", .root_module = wayland_generator.root_module })).step);
    // A complete keymap as compositors send it, compiled by xkbcommon as the reference.
    const keymap = b.addSystemCommand(&.{ "xkbcli", "compile-keymap", "--layout", "us", "--variant", "intl" });
    const keymap_files = b.addWriteFiles();
    _ = keymap_files.addCopyFile(keymap.captureStdOut(.{}), "us-intl.xkb");
    // Two layouts with Alt+Shift switching between them.
    const layouts = b.addSystemCommand(&.{ "xkbcli", "compile-keymap", "--layout", "us,ru", "--options", "grp:alt_shift_toggle" });
    _ = keymap_files.addCopyFile(layouts.captureStdOut(.{}), "us-ru.xkb");
    test_module.addImport("xkb-reference", b.createModule(.{ .root_source_file = keymap_files.add("xkb-reference.zig", "pub const us_intl = @embedFile(\"us-intl.xkb\");\npub const us_ru = @embedFile(\"us-ru.xkb\");\n") }));

    const fixtures_module = b.createModule(.{ .root_source_file = b.path("tests/desktop-fixtures.zig"), .target = target, .optimize = optimize });
    fixtures_module.addImport("desktop", desktop);
    const desktop_fixture = b.addExecutable(.{ .name = "desktop-fixture", .root_module = fixtures_module });
    const install_fixture = b.addInstallArtifact(desktop_fixture, fixture_install);
    b.getInstallStep().dependOn(&install_fixture.step);
    b.step("fixtures", "Build multi-call test fixture binary").dependOn(&install_fixture.step);
    for ([_]struct { name: []const u8, source: []const u8, step: []const u8, filters: []const []const u8 }{
        .{ .name = "desktop-session-fixture", .source = "tests/desktop-session-fixture.zig", .step = "session-fixture", .filters = &.{"session:"} },
        .{ .name = "desktop-memory-tests", .source = "tests/desktop-memory-tests.zig", .step = "memory-tests", .filters = &.{"memory:"} },
    }) |target_spec| {
        const module = b.createModule(.{ .root_source_file = b.path(target_spec.source), .target = target, .optimize = optimize });
        module.addImport("desktop", desktop);
        const artifact = b.addTest(.{ .name = target_spec.name, .root_module = module, .filters = target_spec.filters });
        b.step(target_spec.step, "Build isolated test client").dependOn(&b.addInstallArtifact(artifact, fixture_install).step);
    }
}

/// Paths to build inputs, which the Nix package and `nix develop` provide.
fn requiredPath(b: *std.Build, name: []const u8) []const u8 {
    return b.graph.environ_map.get(name) orelse std.debug.panic("{s} is not set; build inside `nix develop`", .{name});
}
