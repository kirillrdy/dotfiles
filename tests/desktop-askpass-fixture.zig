//! Askpass protocol tests. Uses only synthetic credentials on an isolated display.
const std = @import("std");
const Environment = @import("desktop").env.Environment;
const linux = std.os.linux;
const askpass = @import("desktop").askpass;
const keyboard = @import("desktop").keyboard;
const mainloop = @import("desktop").mainloop;
const assert = std.debug.assert;
const pump = @import("fixture-util.zig").pump;
fn checkEditing(init: std.process.Init, environ: *Environment, loop: *mainloop.MainLoop) !void {
    var resources: @import("desktop").Resources = .init(init.gpa, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    const dialog = try askpass.Dialog.create(init.gpa, init.io, environ, loop, &resources, .password, "Synthetic clipboard and editing checks");
    const entry = dialog.entry.?;
    entry.focus(true);
    const clipboard = entry.clipboard().?;
    clipboard.copy("paste-東京");
    entry.paste();
    var deadline = std.Io.Clock.awake.now(init.io).toMicroseconds() + 3_000_000;
    while (entry.refs > 1 and std.Io.Clock.awake.now(init.io).toMicroseconds() < deadline) pump(init.io, loop);
    try std.testing.expectEqualStrings("paste-東京", entry.buffer.value());
    try std.testing.expect(dialog.handleKey('a', keyboard.control));
    try entry.insert("replacement");
    try std.testing.expectEqualStrings("replacement", entry.buffer.value());
    clipboard.copy("clipboard-guard");
    try std.testing.expect(dialog.handleKey('c', keyboard.control));
    try std.testing.expect(dialog.handleKey('x', keyboard.control));
    const Receipt = struct {
        done: bool = false,
        matches: bool = false,
        fn received(data: ?*anyopaque, value: ?[]const u8) void {
            const self: *@This() = @ptrCast(@alignCast(data));
            self.done = true;
            self.matches = value != null and std.mem.eql(u8, value.?, "clipboard-guard");
        }
    };
    var receipt: Receipt = .{};
    clipboard.paste(&Receipt.received, &receipt);
    while (!receipt.done and std.Io.Clock.awake.now(init.io).toMicroseconds() < deadline) pump(init.io, loop);
    try std.testing.expect(receipt.matches);
    try std.testing.expectEqualStrings("replacement", entry.buffer.value());
    // A late clipboard response must neither use the destroyed dialog nor
    // repopulate the password after clear/cancellation.
    entry.paste();
    dialog.clear();
    while (entry.refs > 1 and std.Io.Clock.awake.now(init.io).toMicroseconds() < deadline) pump(init.io, loop);
    try std.testing.expectEqualStrings("", entry.buffer.value());
    entry.paste();
    dialog.destroy();
    // Drain the outstanding clipboard request after the owner has been freed.
    deadline = std.Io.Clock.awake.now(init.io).toMicroseconds() + 100_000;
    while (std.Io.Clock.awake.now(init.io).toMicroseconds() < deadline) pump(init.io, loop);
}
const Trigger = enum { response, enter, escape, allow_key, accept_click, cancel_click, term, interrupt };
const Response = struct {
    dialog: *askpass.Dialog,
    accepted: bool,
    trigger: Trigger = .response,
    fn send(self: *Response) bool {
        switch (self.trigger) {
            .response => self.dialog.respond(self.accepted),
            .enter => _ = self.dialog.handleKey(0xff0d, 0),
            .escape => _ = self.dialog.handleKey(0xff1b, 0),
            .allow_key => {
                _ = self.dialog.handleKey(0xff09, 0);
                _ = self.dialog.handleKey(0xff0d, 0);
            },
            .accept_click, .cancel_click => {
                const rect = self.dialog.view.buttonRect(if (self.trigger == .accept_click) .accept else .cancel);
                self.dialog.pointerButton(true, rect.x + rect.width / 2, rect.y + rect.height / 2 - self.dialog.offset);
                self.dialog.pointerButton(false, rect.x + rect.width / 2, rect.y + rect.height / 2 - self.dialog.offset);
            },
            .term => _ = linux.tgkill(linux.getpid(), linux.gettid(), .TERM),
            .interrupt => _ = linux.tgkill(linux.getpid(), linux.gettid(), .INT),
        }
        return false;
    }
};
fn check(init: std.process.Init, environ: *Environment, loop: *mainloop.MainLoop, root: []const u8, mode: askpass.Mode, accepted: bool, expected: []const u8, status: u8, trigger: Trigger) !void {
    const prompt = "Enter passphrase for <test-key> at 100%: 東京";
    var resources: @import("desktop").Resources = .init(init.gpa, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    const dialog = try askpass.Dialog.create(init.gpa, init.io, environ, loop, &resources, mode, prompt);
    defer dialog.destroy();
    try std.testing.expectEqualStrings(prompt, dialog.prompt);
    if (dialog.entry) |entry| {
        try entry.insert("test-secret:$()\\ 東京");
    } else assert(mode != .password);
    var reply = Response{ .dialog = dialog, .accepted = accepted, .trigger = trigger };
    _ = loop.timeout(25, &reply, Response.send);
    dialog.run();
    const path = try std.fmt.allocPrint(init.gpa, "{s}/answer", .{root});
    defer init.gpa.free(path);
    const file = try std.Io.Dir.cwd().createFile(init.io, path, .{});
    {
        defer file.close(init.io);
        try std.testing.expectEqual(status, try dialog.writeAnswer(init.io, file));
    }
    const answer = try std.Io.Dir.cwd().readFileAlloc(init.io, path, init.gpa, .limited(4096));
    defer init.gpa.free(answer);
    try std.testing.expectEqualStrings(expected, answer);
    if (dialog.entry) |entry| {
        try std.testing.expectEqualStrings("", entry.buffer.value());
        for (entry.buffer.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    }
}
pub fn main(init: std.process.Init) !void {
    var process_environment: Environment = .init(init.gpa, init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var fixture_loop: mainloop.MainLoop = .init(init.gpa, init.io);
    defer fixture_loop.deinit();
    const loop = &fixture_loop;
    // Clipboard ownership keeps the shared connection after the last dialog closes.
    defer @import("desktop").window.deinit(loop);
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const args = try init.minimal.args.toSlice(arena.allocator());
    try checkEditing(init, environ, loop);
    const root = try @import("desktop").paths.createTemporaryDirectory(arena.allocator(), init.io, environ, "desktop-askpass-");
    defer std.Io.Dir.cwd().deleteTree(init.io, root) catch {};
    try std.testing.expectEqual(askpass.Mode.confirm, askpass.Mode.fromHint("confirm"));
    try std.testing.expectEqual(askpass.Mode.information, askpass.Mode.fromHint("none"));
    try std.testing.expectEqual(askpass.Mode.password, askpass.Mode.fromHint(null));
    try std.testing.expectEqual(askpass.Mode.password, askpass.Mode.fromHint("unknown"));
    try check(init, environ, loop, root, .password, true, "test-secret:$()\\ 東京\n", 0, .response);
    try check(init, environ, loop, root, .password, false, "", 1, .response);
    try check(init, environ, loop, root, .confirm, true, "yes\n", 0, .response);
    try check(init, environ, loop, root, .confirm, false, "", 1, .response);
    try check(init, environ, loop, root, .information, true, "", 0, .enter);
    try check(init, environ, loop, root, .password, false, "", 1, .term);
    try check(init, environ, loop, root, .password, false, "", 1, .interrupt);
    try check(init, environ, loop, root, .password, true, "test-secret:$()\\ 東京\n", 0, .enter);
    try check(init, environ, loop, root, .password, true, "test-secret:$()\\ 東京\n", 0, .accept_click);
    try check(init, environ, loop, root, .password, false, "", 1, .cancel_click);
    try check(init, environ, loop, root, .password, false, "", 1, .escape);
    try check(init, environ, loop, root, .confirm, false, "", 1, .enter);
    try check(init, environ, loop, root, .confirm, true, "yes\n", 0, .allow_key);
    if (args.len > 1) {
        var env = try init.minimal.environ.createMap(arena.allocator());
        try env.put("GDK_BACKEND", "wayland");
        try env.put("DISPLAY", "");
        try env.put("WAYLAND_DISPLAY", "");
        const failed = try std.process.run(arena.allocator(), init.io, .{ .argv = &.{ args[1], "askpass", "A prompt that must not reach stdout" }, .environ_map = &env });
        assert(failed.term == .exited and failed.term.exited == 1);
        try std.testing.expectEqualStrings("", failed.stdout);
    }
    std.debug.print("desktop-askpass: masked input, Unicode prompts, stdout protocol, confirmation, information, cancellation, signals and missing display passed\n", .{});
}
