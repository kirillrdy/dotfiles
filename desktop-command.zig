//! Observe desktop commands without blocking the compositor or UI thread.
const std = @import("std");
const mainloop = @import("desktop-loop");

pub fn launch(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, name: []const u8, argv: []const []const u8) void {
    if (argv.len == 0) return report(allocator, io, environ, loop, name, "Failed to execute child process (EmptyCommand)");
    const child = std.process.spawn(io, .{ .argv = argv, .environ_map = environ }) catch |err| {
        var buffer: [512]u8 = undefined;
        return report(allocator, io, environ, loop, name, std.fmt.bufPrint(&buffer, "Failed to execute child process “{s}” ({s})", .{ argv[0], switch (err) {
            error.FileNotFound, error.NotDir => "No such file or directory",
            error.AccessDenied, error.PermissionDenied => "Permission denied",
            else => @errorName(err),
        } }) catch "Failed to execute child process");
    };
    const pending = allocator.create(Pending) catch @panic("command allocation");
    pending.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .name = allocator.dupe(u8, name) catch @panic("command allocation"), .child = child };
    loop.background(pending, Pending.wait, Pending.finish);
}

const Pending = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    name: []u8,
    child: std.process.Child,

    fn wait(self: *Pending) std.process.Child.Term {
        return self.child.wait(self.io) catch .{ .unknown = 0 };
    }

    fn finish(self: *Pending, term: std.process.Child.Term) void {
        defer {
            self.allocator.free(self.name);
            self.allocator.destroy(self);
        }
        var buffer: [128]u8 = undefined;
        const reason = switch (term) {
            .exited => |code| if (code == 0) return else std.fmt.bufPrint(&buffer, "Child process exited with code {d}", .{code}),
            .signal => |sig| std.fmt.bufPrint(&buffer, "Child process killed by signal {d}", .{@backingInt(sig)}),
            .stopped => |sig| std.fmt.bufPrint(&buffer, "Child process killed by signal {d}", .{@backingInt(sig)}),
            .unknown => |val| std.fmt.bufPrint(&buffer, "Child process killed by signal {d}", .{val}),
        } catch "Child process failed";
        report(self.allocator, self.io, self.environ, self.loop, self.name, reason);
    }
};

pub fn report(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, name: []const u8, reason: []const u8) void {
    std.log.err("{s}: {s}", .{ name, reason });
    var message: std.ArrayList(u8) = .empty;
    defer message.deinit(allocator);
    escapeMarkup(allocator, &message, name) catch return;
    message.appendSlice(allocator, ": ") catch return;
    escapeMarkup(allocator, &message, reason) catch return;
    @import("desktop-notifications.zig").send(allocator, io, environ, loop, .{ .app = "Desktop", .icon = "dialog-error-symbolic", .summary = "Desktop command failed", .body = message.items });
}

fn escapeMarkup(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |byte| switch (byte) {
        '&' => try out.appendSlice(allocator, "&amp;"),
        '<' => try out.appendSlice(allocator, "&lt;"),
        '>' => try out.appendSlice(allocator, "&gt;"),
        '\'' => try out.appendSlice(allocator, "&apos;"),
        '"' => try out.appendSlice(allocator, "&quot;"),
        else => try out.append(allocator, byte),
    };
}

test "markup escaping encodes XML entities" {
    const allocator = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "plain", "plain" },
        .{ "a & b <c> \"d\" 'e'", "a &amp; b &lt;c&gt; &quot;d&quot; &apos;e&apos;" },
        .{ "東京 &amp;", "東京 &amp;amp;" },
    };
    for (cases) |case| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try escapeMarkup(allocator, &out, case[0]);
        try std.testing.expectEqualStrings(case[1], out.items);
    }
}
