//! Observe desktop commands without blocking the compositor or UI thread.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const mainloop = @import("desktop-loop.zig");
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

/// The running shell's command handler. The shell registers it on its main loop
/// while it serves, so a compositor in the same process need not start a
/// `desktop-zig` child that forwards the command back over the session bus.
pub const Shell = struct {
    context: *anyopaque,
    run: *const fn (*anyopaque, []const []const u8) anyerror!void,
    pub const key = "desktop-shell-commands";
};

/// Runs a shell verb such as "volume up" on `loop`'s thread; callable from any thread.
/// Without a registered shell it starts `desktop-zig COMMAND`, which forwards to one.
pub fn shell(a: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, comptime command: [:0]const u8) void {
    const Posted = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: *Environment,
        loop: *mainloop.MainLoop,
        fn run(self: *@This()) bool {
            defer self.allocator.destroy(self);
            const handler = self.loop.getShared(Shell, Shell.key) orelse {
                commandLine(self.allocator, self.io, self.environ, self.loop, command, "/proc/self/exe " ++ command);
                return false;
            };
            comptime var args: []const []const u8 = &.{};
            comptime {
                var words = std.mem.tokenizeScalar(u8, command, ' ');
                while (words.next()) |word| args = args ++ .{word};
            }
            handler.run(handler.context, args) catch |err| report(self.allocator, self.io, self.environ, self.loop, command, @errorName(err));
            return false;
        }
    };
    const posted = a.create(Posted) catch return;
    posted.* = .{ .allocator = a, .io = io, .environ = environ, .loop = loop };
    _ = loop.idle(posted, Posted.run);
}

/// Runs a configured command line, such as a panel button's, from `loop`'s thread.
/// `desktop-zig VERB…` goes straight to this process's shell when the shell
/// knows the verb; anything else starts detached, as from a terminal.
pub fn spawnConfigured(a: std.mem.Allocator, environ: *Environment, loop: *mainloop.MainLoop, command: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const argv = process.shellParse(arena.allocator(), command) catch |err| return std.log.warn("{s}: {s}", .{ command, @errorName(err) });
    if (argv.len > 1 and std.mem.eql(u8, std.fs.path.basename(argv[0]), "desktop-zig") and loop.getShared(Shell, Shell.key) != null) {
        // After the click's own event handling, as a forwarding child used to run.
        const posted = a.create(Configured) catch return;
        posted.* = .{ .allocator = a, .environ = environ, .loop = loop, .command = a.dupe(u8, command) catch {
            a.destroy(posted);
            return;
        } };
        _ = loop.idle(posted, Configured.run);
        return;
    }
    process.spawnDetached(environ, a, argv, .{}) catch |err| std.log.warn("{s}: {s}", .{ command, @errorName(err) });
}
const Configured = struct {
    allocator: std.mem.Allocator,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    command: []u8,
    fn run(self: *Configured) bool {
        const a = self.allocator;
        defer {
            a.free(self.command);
            a.destroy(self);
        }
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const argv = process.shellParse(arena.allocator(), self.command) catch return false;
        if (self.loop.getShared(Shell, Shell.key)) |handler| {
            const args = arena.allocator().alloc([]const u8, argv.len - 1) catch return false;
            for (args, argv[1..]) |*arg, value| arg.* = value;
            // Verbs the shell does not serve, such as `lock`, run as their own process.
            if (handler.run(handler.context, args)) |_| return false else |err| if (err != error.InvalidCommand) {
                std.log.warn("{s}: {s}", .{ self.command, @errorName(err) });
                return false;
            }
        }
        process.spawnDetached(self.environ, a, argv, .{}) catch |err| std.log.warn("{s}: {s}", .{ self.command, @errorName(err) });
        return false;
    }
};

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
    // The reply is ignored, so a missing notification service cannot interfere
    // with the original command's status reporting.
    @import("desktop-dbus-loop.zig").notify(a, io, environ, loop, "Desktop", "dialog-error-symbolic", "Desktop command failed", message.items, null);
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
