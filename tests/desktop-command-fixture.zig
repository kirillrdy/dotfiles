//! Run commands from a compositor-like worker while the main loop observes exits.
const std = @import("std");
const linux = std.os.linux;
const desktop = @import("desktop");
const commands = desktop.commands;
const mainloop = desktop.mainloop;

fn work(allocator: std.mem.Allocator, io: std.Io, binary: [:0]const u8) void {
    commands.launch(allocator, io, "Successful command", &.{ binary, "success" });
    commands.launch(allocator, io, "Nonzero command", &.{ binary, "failure" });
    commands.launch(allocator, io, "Signaled command", &.{ binary, "signal" });
    commands.commandLine(allocator, io, "Missing command", "/nonexistent/desktop-command-fixture");
    commands.commandLine(allocator, io, "Invalid command", "'");
}

fn stop(done: *bool) bool {
    done.* = true;
    return false;
}

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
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
    const thread = try std.Thread.spawn(.{}, work, .{ init.gpa, init.io, args[0] });
    thread.join();
    var done = false;
    _ = mainloop.timeout(init.io, 1500, &done, stop);
    while (!done) _ = mainloop.iteration(init.io, true);
}
