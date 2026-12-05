//! Observe desktop commands without blocking the compositor or UI thread.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const mainloop = @import("desktop-loop");
const process = @import("desktop-process.zig");

pub fn commandLine(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, name: [:0]const u8, command: [:0]const u8) void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const argv = process.shellParse(arena.allocator(), command) catch |err| return report(a, io, environ, loop, name, switch (err) {
        error.EmptyCommand => "Text was empty (or contained only whitespace)",
        else => "Text ended before matching quote was found",
    });
    launch(a, io, environ, loop, name, argv);
}

pub fn launch(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, name: [:0]const u8, argv: []const [:0]const u8) void {
    const pending = a.create(Pending) catch @panic("command allocation");
    pending.* = .{ .allocator = a, .io = io, .environ = environ, .loop = loop, .name = a.dupeSentinel(u8, name, 0) catch @panic("command allocation") };
    _ = process.Process.spawn(a, io, environ, loop, argv, .{}, &exited, pending) catch |err| {
        pending.destroy();
        var buffer: [512]u8 = undefined;
        return report(a, io, environ, loop, name, std.fmt.bufPrint(&buffer, "Failed to execute child process “{s}” ({s})", .{ argv[0], switch (err) {
            error.FileNotFound => "No such file or directory",
            error.AccessDenied => "Permission denied",
            else => @errorName(err),
        } }) catch "Failed to execute child process");
    };
}

/// Something the running shell does on request: from a key binding, a panel
/// click, or a `desktop-zig VERB…` command line forwarded over the session bus.
pub const Action = union(enum) {
    overview,
    overview_corner,
    lock,
    settings: Page,
    media: Media,

    pub const Page = @import("desktop-settings.zig").Mode;
    pub const Media = @import("desktop-osd.zig").Work;
    pub const volume_up = parse(&.{ "volume", "up" }).?;
    pub const volume_down = parse(&.{ "volume", "down" }).?;
    pub const volume_mute = parse(&.{ "volume", "mute" }).?;
    pub const microphone_mute = parse(&.{ "microphone", "mute" }).?;
    pub const brightness_up = parse(&.{ "brightness", "up" }).?;
    pub const brightness_down = parse(&.{ "brightness", "down" }).?;

    /// The action named by command-line words such as `settings sound`.
    pub fn parse(args: []const []const u8) ?Action {
        if (args.len == 1 and std.mem.eql(u8, args[0], "overview")) return .overview;
        if (args.len == 1 and std.mem.eql(u8, args[0], "overview-corner")) return .overview_corner;
        if (args.len == 1 and std.mem.eql(u8, args[0], "lock")) return .lock;
        if (args.len >= 1 and args.len <= 2 and std.mem.eql(u8, args[0], "settings")) {
            if (args.len == 1) return .{ .settings = .network };
            return .{ .settings = std.meta.stringToEnum(Page, args[1]) orelse return null };
        }
        if (@import("desktop-osd.zig").parseCommand(args)) |work| return .{ .media = work };
        return null;
    }

    /// The command-line words that `parse` reads back as this action.
    pub fn words(self: Action) []const [:0]const u8 {
        return switch (self) {
            .overview => &.{"overview"},
            .overview_corner => &.{"overview-corner"},
            .lock => &.{"lock"},
            .settings => |page| switch (page) {
                inline else => |p| &.{ "settings", @tagName(p) },
            },
            .media => |work| switch (work.kind) {
                .volume => if (work.delta > 0) &.{ "volume", "up" } else if (work.delta < 0) &.{ "volume", "down" } else &.{ "volume", "mute" },
                .microphone => &.{ "microphone", "mute" },
                .brightness => if (work.delta > 0) &.{ "brightness", "up" } else &.{ "brightness", "down" },
            },
        };
    }
};

/// The running shell's action handler. The shell registers it on its main loop
/// while it serves, so the compositor and panels in the same process reach it directly.
pub const Shell = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, Action) anyerror!void,
    pub const key = "desktop-shell-commands";
};

/// Runs `action` on `loop`'s thread after the current event; callable from any thread.
/// Without a shell on the loop, as in a bare compositor, it starts
/// `desktop-zig VERB…`, which forwards the action to the session's shell.
pub fn run(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, action: Action) void {
    const Posted = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: *Environment,
        loop: *mainloop.MainLoop,
        action: Action,
        fn run(self: *@This()) bool {
            defer self.allocator.destroy(self);
            const name = @tagName(self.action);
            const handler = self.loop.getShared(Shell, Shell.key) orelse {
                const verb = self.action.words();
                var argv: [3][:0]const u8 = undefined;
                argv[0] = "/proc/self/exe";
                @memcpy(argv[1..][0..verb.len], verb);
                launch(self.allocator, self.io, self.environ, self.loop, name, argv[0 .. verb.len + 1]);
                return false;
            };
            handler.run(handler.context, self.action) catch |err| report(self.allocator, self.io, self.environ, self.loop, name, @errorName(err));
            return false;
        }
    };
    const posted = a.create(Posted) catch return;
    posted.* = .{ .allocator = a, .io = io, .environ = environ, .loop = loop, .action = action };
    _ = loop.idle(posted, Posted.run);
}

test "actions read back from their command-line words" {
    const actions = [_]Action{ .overview, .overview_corner, .lock, .{ .settings = .network }, .{ .settings = .sound }, .{ .settings = .power }, .{ .media = .{ .kind = .volume, .delta = 5 } }, .{ .media = .{ .kind = .volume, .delta = -5 } }, .{ .media = .{ .kind = .volume } }, .{ .media = .{ .kind = .microphone } }, .{ .media = .{ .kind = .brightness, .delta = 5 } }, .{ .media = .{ .kind = .brightness, .delta = -5 } } };
    for (actions) |action| {
        const verb = action.words();
        var args: [2][]const u8 = undefined;
        for (args[0..verb.len], verb) |*arg, word| arg.* = word;
        try std.testing.expectEqualDeep(action, Action.parse(args[0..verb.len]).?);
    }
    try std.testing.expectEqual(Action{ .settings = .network }, Action.parse(&.{"settings"}).?);
    try std.testing.expect(Action.parse(&.{ "settings", "bogus" }) == null);
    try std.testing.expect(Action.parse(&.{ "lock", "now" }) == null);
}

const Pending = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    name: [:0]u8,

    fn destroy(self: *Pending) void {
        self.allocator.free(self.name);
        self.allocator.destroy(self);
    }
};

fn exited(data: ?*anyopaque, result: *const process.Result) void {
    const pending: *Pending = @ptrCast(@alignCast(data.?));
    defer pending.destroy();
    if (result.successful()) return;
    var buffer: [128]u8 = undefined;
    report(pending.allocator, pending.io, pending.environ, pending.loop, pending.name, result.describe(&buffer));
}

fn report(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, name: []const u8, reason: []const u8) void {
    std.log.err("{s}: {s}", .{ name, reason });
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(a);
    escapeMarkup(a, &message, name) catch return;
    message.appendSlice(a, ": ") catch return;
    escapeMarkup(a, &message, reason) catch return;
    @import("desktop-notifications.zig").send(a, io, environ, loop, .{ .app = "Desktop", .icon = "dialog-error-symbolic", .summary = "Desktop command failed", .body = message.items });
}

/// Escapes text for notification body markup, as g_markup_escape_text.
pub fn escapeMarkup(a: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |byte| switch (byte) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        '\'' => try out.appendSlice(a, "&apos;"),
        '"' => try out.appendSlice(a, "&quot;"),
        else => try out.append(a, byte),
    };
}

test "markup escaping encodes XML entities" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "plain", "plain" },
        .{ "a & b <c> \"d\" 'e'", "a &amp; b &lt;c&gt; &quot;d&quot; &apos;e&apos;" },
        .{ "東京 &amp;", "東京 &amp;amp;" },
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        try escapeMarkup(a, &out, case[0]);
        try std.testing.expectEqualStrings(case[1], out.items);
    }
}
