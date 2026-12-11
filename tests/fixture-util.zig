//! Shared helpers for isolated Zig test fixtures.
const std = @import("std");
const desktop = @import("desktop");
const mainloop = desktop.mainloop;

pub const Context = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.mem.Allocator,
    environ: *std.process.Environ.Map,
    loop: *mainloop.MainLoop,
    args: []const [:0]const u8,
};

pub fn pump(io: std.Io, loop: *mainloop.MainLoop) void {
    while (loop.iteration(false)) {}
    io.sleep(.fromMilliseconds(1), .awake) catch {};
}

pub fn pumpFor(io: std.Io, loop: *mainloop.MainLoop, duration_us: i64) void {
    const deadline = std.Io.Clock.awake.now(io).toMicroseconds() + duration_us;
    while (std.Io.Clock.awake.now(io).toMicroseconds() < deadline) pump(io, loop);
}

fn stopFlag(done: *bool) bool {
    done.* = true;
    return true;
}

/// Runs `loop` until SIGTERM arrives.
pub fn runUntilTerm(loop: *mainloop.MainLoop) void {
    var done = false;
    const signal = loop.signal(mainloop.SIGTERM, &done, stopFlag);
    defer _ = loop.remove(signal);
    while (!done) _ = loop.iteration(true);
}

pub fn assertEq(actual: anytype, expected: []const u8) void {
    const info = @typeInfo(@TypeOf(actual));
    const slice: []const u8 = if (info == .pointer and info.pointer.size == .slice) actual else std.mem.span(actual);
    std.debug.assert(std.mem.eql(u8, slice, expected));
}

pub fn printOut(io: std.Io, comptime format: []const u8, args: anytype) void {
    var buffer: [4096]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, format, args) catch buffer[0..];
    std.Io.File.stdout().writeStreamingAll(io, text) catch {};
}
