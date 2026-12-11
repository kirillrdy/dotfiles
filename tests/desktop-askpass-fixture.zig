//! Askpass protocol tests. Uses only synthetic credentials on an isolated display.
const std = @import("std");
const linux = std.os.linux;
const desktop = @import("desktop");
const askpass = desktop.askpass;
const keyboard = desktop.keyboard;
const assert = std.debug.assert;
const fixture_util = @import("fixture-util.zig");
const pump = fixture_util.pump;
fn checkEditing(ctx: fixture_util.Context) !void {
    var resources: desktop.Resources = .init(ctx.gpa, std.heap.page_allocator, ctx.io, ctx.environ);
    defer resources.deinit();
    const dialog = try askpass.Dialog.create(ctx.gpa, ctx.io, ctx.environ, ctx.loop, &resources, .password, "Synthetic clipboard and editing checks", .{});
    const entry = dialog.entry.?;
    entry.focus(true);
    const clipboard = entry.clipboard().?;
    clipboard.copy("paste-東京");
    entry.paste();
    const deadline = std.Io.Clock.awake.now(ctx.io).toMicroseconds() + 3_000_000;
    while (entry.refs > 1 and std.Io.Clock.awake.now(ctx.io).toMicroseconds() < deadline) pump(ctx.io, ctx.loop);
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
    while (!receipt.done and std.Io.Clock.awake.now(ctx.io).toMicroseconds() < deadline) pump(ctx.io, ctx.loop);
    try std.testing.expect(receipt.matches);
    try std.testing.expectEqualStrings("replacement", entry.buffer.value());
    // A late clipboard response must neither use the destroyed dialog nor
    // repopulate the password after clear/cancellation.
    entry.paste();
    dialog.clear();
    while (entry.refs > 1 and std.Io.Clock.awake.now(ctx.io).toMicroseconds() < deadline) pump(ctx.io, ctx.loop);
    try std.testing.expectEqualStrings("", entry.buffer.value());
    entry.paste();
    dialog.destroy();
    // Drain the outstanding clipboard request after the owner has been freed.
    fixture_util.pumpFor(ctx.io, ctx.loop, 100_000);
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
fn check(ctx: fixture_util.Context, root: []const u8, mode: askpass.Mode, accepted: bool, expected: []const u8, status: u8, trigger: Trigger) !void {
    const prompt = "Enter passphrase for <test-key> at 100%: 東京";
    var resources: desktop.Resources = .init(ctx.gpa, std.heap.page_allocator, ctx.io, ctx.environ);
    defer resources.deinit();
    const dialog = try askpass.Dialog.create(ctx.gpa, ctx.io, ctx.environ, ctx.loop, &resources, mode, prompt, .{});
    defer dialog.destroy();
    try std.testing.expectEqualStrings(prompt, dialog.prompt);
    if (dialog.entry) |entry| {
        try entry.insert("test-secret:$()\\ 東京");
    } else assert(mode != .password);
    var reply = Response{ .dialog = dialog, .accepted = accepted, .trigger = trigger };
    _ = ctx.loop.timeout(25, &reply, Response.send);
    dialog.run();
    const path = try std.fmt.allocPrint(ctx.gpa, "{s}/answer", .{root});
    defer ctx.gpa.free(path);
    const file = try std.Io.Dir.cwd().createFile(ctx.io, path, .{});
    {
        defer file.close(ctx.io);
        try std.testing.expectEqual(status, try dialog.writeAnswer(ctx.io, file));
    }
    const answer = try std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.gpa, .limited(4096));
    defer ctx.gpa.free(answer);
    try std.testing.expectEqualStrings(expected, answer);
    if (dialog.entry) |entry| {
        try std.testing.expectEqualStrings("", entry.buffer.value());
        for (entry.buffer.bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
    }
}
pub fn main(ctx: fixture_util.Context) !void {
    // Clipboard ownership keeps the shared connection after the last dialog closes.
    defer desktop.window.deinit(ctx.loop);
    try checkEditing(ctx);
    const root = try desktop.paths.createTemporaryDirectory(ctx.arena, ctx.io, ctx.environ, "desktop-askpass-");
    defer std.Io.Dir.cwd().deleteTree(ctx.io, root) catch {};
    try std.testing.expectEqual(askpass.Mode.confirm, askpass.Mode.fromHint("confirm"));
    try std.testing.expectEqual(askpass.Mode.information, askpass.Mode.fromHint("none"));
    try std.testing.expectEqual(askpass.Mode.password, askpass.Mode.fromHint(null));
    try std.testing.expectEqual(askpass.Mode.password, askpass.Mode.fromHint("unknown"));
    try check(ctx, root, .password, true, "test-secret:$()\\ 東京\n", 0, .response);
    try check(ctx, root, .password, false, "", 1, .response);
    try check(ctx, root, .confirm, true, "yes\n", 0, .response);
    try check(ctx, root, .confirm, false, "", 1, .response);
    try check(ctx, root, .information, true, "", 0, .enter);
    try check(ctx, root, .password, false, "", 1, .term);
    try check(ctx, root, .password, false, "", 1, .interrupt);
    try check(ctx, root, .password, true, "test-secret:$()\\ 東京\n", 0, .enter);
    try check(ctx, root, .password, true, "test-secret:$()\\ 東京\n", 0, .accept_click);
    try check(ctx, root, .password, false, "", 1, .cancel_click);
    try check(ctx, root, .password, false, "", 1, .escape);
    try check(ctx, root, .confirm, false, "", 1, .enter);
    try check(ctx, root, .confirm, true, "yes\n", 0, .allow_key);
    if (ctx.args.len > 1) {
        var env = try ctx.environ.createMap(ctx.arena);
        try env.put("DISPLAY", "");
        try env.put("WAYLAND_DISPLAY", "");
        const failed = try std.process.run(ctx.arena, ctx.io, .{ .argv = &.{ ctx.args[1], "A prompt that must not reach stdout" }, .environ_map = &env });
        assert(failed.term == .exited and failed.term.exited == 1);
        try std.testing.expectEqualStrings("", failed.stdout);
    }
    std.debug.print("desktop-askpass: masked input, Unicode prompts, stdout protocol, confirmation, information, cancellation, signals and missing display passed\n", .{});
}
