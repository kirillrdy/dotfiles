//! Observe desktop commands without blocking the compositor or UI thread.
const std = @import("std");
const mainloop = @import("desktop-loop");
const notifications = @import("desktop-notifications.zig");

pub fn launch(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, name: []const u8, argv: []const []const u8) !void {
    if (argv.len == 0) return error.EmptyCommand;
    const child = try std.process.spawn(io, .{ .argv = argv, .environ_map = environ });
    const pending = try allocator.create(Pending);
    errdefer allocator.destroy(pending);
    pending.* = .{ .allocator = allocator, .io = io, .environ = environ, .loop = loop, .name = try allocator.dupe(u8, name), .child = child };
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
        std.log.err("{s}: {s}", .{ self.name, reason });
        var body: [192]u8 = undefined;
        notifications.send(self.allocator, self.io, self.environ, self.loop, .{ .app = "Desktop", .icon = "dialog-error-symbolic", .summary = "Desktop command failed", .body = std.fmt.bufPrint(&body, "{s}: {s}", .{ self.name, reason }) catch reason });
    }
};
