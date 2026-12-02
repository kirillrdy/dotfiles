//! Run commands from a compositor-like worker while the main loop observes exits.
const std = @import("std");
const Environment = @import("desktop").env.Environment;
const linux = std.os.linux;
const desktop = @import("desktop");
const commands = desktop.commands;
const mainloop = desktop.mainloop;

fn work(allocator: std.mem.Allocator, io: std.Io, environ: *Environment, loop: *mainloop.MainLoop, binary: [:0]const u8) void {
    commands.launch(allocator, io, environ, loop, "Successful command", &.{ binary, "success" });
    commands.launch(allocator, io, environ, loop, "Nonzero command", &.{ binary, "failure" });
    commands.launch(allocator, io, environ, loop, "Signaled command", &.{ binary, "signal" });
    commands.commandLine(allocator, io, environ, loop, "Missing command", "/nonexistent/desktop-command-fixture");
    commands.commandLine(allocator, io, environ, loop, "Invalid command", "'");
}

fn stop(done: *bool) bool {
    done.* = true;
    return false;
}

pub fn main(init: std.process.Init) !void {
    var process_environment: Environment = .init(init.gpa, init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var fixture_loop: mainloop.MainLoop = .init(init.gpa, init.io);
    defer fixture_loop.deinit();
    const loop = &fixture_loop;
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const args = try init.minimal.args.toSlice(arena.allocator());
    if (args.len > 1) {
        if (std.mem.eql(u8, args[1], "failure")) std.process.exit(7);
        if (std.mem.eql(u8, args[1], "signal")) {
            _ = linux.tgkill(linux.getpid(), linux.gettid(), .TERM);
            unreachable;
        }
        return;
    }
    const thread = try std.Thread.spawn(.{}, work, .{ init.gpa, init.io, environ, loop, args[0] });
    thread.join();
    var done = false;
    _ = loop.timeout(1500, &done, stop);
    while (!done) _ = loop.iteration(true);
}
