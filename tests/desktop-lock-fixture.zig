//! The session's lock screen with the compositor in the same process, as in the
//! session. Starts unlocked so tests may map a window behind the lock, locks on
//! SIGUSR1, verifies duplicate locks are refused, and stays running until SIGTERM.
const std = @import("std");
const desktop = @import("desktop");
const Environment = desktop.env.Environment;
const mainloop = desktop.mainloop;
const lock = desktop.lock;
const fixture_util = @import("fixture-util.zig");

fn authenticate(_: [*:0]const u8, password: [*:0]const u8) bool {
    const success = std.mem.eql(u8, std.mem.span(password), "fixture-password");
    std.debug.print("fixture-auth: {s}\n", .{if (success) "accepted" else "rejected"});
    return success;
}

const State = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *Environment,
    loop: *mainloop.MainLoop,
    resources: *desktop.Resources,
    locker: ?*lock.Locker = null,

    fn lockNow(self: *State) bool {
        if (self.locker != null) return true;
        const locker = lock.Locker.create(self.allocator, self.io, self.environ, self.loop, self.resources, .{ .authenticator = authenticate }, .{ .context = self, .locked = &locked, .finished = &finished }) catch |err| {
            std.debug.print("lock-create-failed: {s}\n", .{@errorName(err)});
            return true;
        };
        self.locker = locker;
        // A second lock while already locked must be refused.
        if (lock.Locker.create(self.allocator, self.io, self.environ, self.loop, self.resources, .{ .authenticator = authenticate }, .{ .context = self, .locked = &locked, .finished = &finished })) |dup| {
            dup.destroy();
            std.debug.print("duplicate-lock: accepted\n", .{});
        } else |_| {
            std.debug.print("duplicate-lock: rejected\n", .{});
        }
        return true;
    }

    fn locked(_: ?*anyopaque) void {}

    fn finished(data: ?*anyopaque, _: bool) void {
        const self: *State = @ptrCast(@alignCast(data));
        const locker = self.locker orelse return;
        self.locker = null;
        locker.destroy();
    }
};

pub fn main(ctx: fixture_util.Context) !void {
    var resources: desktop.Resources = .init(ctx.gpa, std.heap.page_allocator, ctx.io, ctx.environ);
    defer resources.deinit();
    const compositor = try desktop.compositor.Handle.start(ctx.gpa, ctx.io, ctx.environ, ctx.loop, &resources, .headless);
    defer {
        compositor.stop();
        while (ctx.loop.iteration(false)) {}
    }
    std.debug.print("display: {s}\n", .{ctx.environ.get("WAYLAND_DISPLAY").?});
    var state: State = .{ .allocator = ctx.gpa, .io = ctx.io, .environ = ctx.environ, .loop = ctx.loop, .resources = &resources };
    const usr1 = ctx.loop.signal(@as(c_int, @intCast(@backingInt(std.posix.SIG.USR1))), &state, State.lockNow);
    defer _ = ctx.loop.remove(usr1);
    fixture_util.runUntilTerm(ctx.loop);
    if (state.locker) |locker| locker.destroy();
    while (ctx.loop.iteration(false)) {}
}
