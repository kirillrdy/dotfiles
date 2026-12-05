//! The session's lock screen with the compositor in the same process, as in the
//! session. Starts unlocked so tests may map a window behind the lock, locks on
//! SIGUSR1, verifies duplicate locks are refused, and stays running until SIGTERM.
const std = @import("std");
const desktop = @import("desktop");
const Environment = desktop.env.Environment;
const mainloop = desktop.mainloop;
const lock = desktop.lock;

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
    stopping: bool = false,

    fn stop(self: *State) bool {
        self.stopping = true;
        return true;
    }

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

pub fn main(init: std.process.Init) !void {
    var process_environment: Environment = .init(init.gpa, init.minimal.environ);
    defer process_environment.deinit();
    const environ = &process_environment;
    var fixture_loop: mainloop.MainLoop = .init(init.gpa, init.io);
    defer fixture_loop.deinit();
    const loop = &fixture_loop;
    var resources: desktop.Resources = .init(init.gpa, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    const compositor = try desktop.compositor.Handle.start(init.gpa, init.io, environ, loop, &resources, .headless);
    defer {
        compositor.stop();
        while (loop.iteration(false)) {}
    }
    std.debug.print("display: {s}\n", .{environ.get("WAYLAND_DISPLAY").?});
    var state: State = .{ .allocator = init.gpa, .io = init.io, .environ = environ, .loop = loop, .resources = &resources };
    const term = loop.signal(mainloop.SIGTERM, &state, State.stop);
    defer _ = loop.remove(term);
    const usr1 = loop.signal(@as(c_int, @intCast(@backingInt(std.posix.SIG.USR1))), &state, State.lockNow);
    defer _ = loop.remove(usr1);
    while (!state.stopping) _ = loop.iteration(true);
    if (state.locker) |locker| locker.destroy();
    while (loop.iteration(false)) {}
}
