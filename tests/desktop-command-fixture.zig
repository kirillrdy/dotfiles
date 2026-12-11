//! Run commands from a compositor-like worker while the main loop observes exits.
const std = @import("std");
const linux = std.os.linux;
const desktop = @import("desktop");
const Environment = desktop.env.Environment;
const commands = desktop.commands;
const mainloop = desktop.mainloop;
const fixture_util = @import("fixture-util.zig");

fn work(allocator: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, binary: [:0]const u8) void {
    commands.launch(allocator, io, environ, loop, "Successful command", &.{ binary, "success" });
    commands.launch(allocator, io, environ, loop, "Nonzero command", &.{ binary, "failure" });
    commands.launch(allocator, io, environ, loop, "Signaled command", &.{ binary, "signal" });
    commands.launch(allocator, io, environ, loop, "Missing command", &.{"/nonexistent/desktop-command-fixture"});
}

fn stop(done: *bool) bool {
    done.* = true;
    return false;
}

pub fn main(ctx: fixture_util.Context) !void {
    if (ctx.args.len > 1) {
        if (std.mem.eql(u8, ctx.args[1], "failure")) std.process.exit(7);
        if (std.mem.eql(u8, ctx.args[1], "signal")) {
            _ = linux.tgkill(linux.getpid(), linux.gettid(), .TERM);
            unreachable;
        }
        return;
    }
    const thread = try std.Thread.spawn(.{}, work, .{ ctx.gpa, ctx.io, ctx.environ, ctx.loop, ctx.args[0] });
    thread.join();
    var done = false;
    _ = ctx.loop.timeout(1500, &done, stop);
    while (!done) _ = ctx.loop.iteration(true);
}
