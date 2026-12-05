//! The session's lock screen run as its own client with a fixture password,
//! for checking the compositor's session lock. `--ready-fd N` receives "1"
//! once the compositor confirms the lock; the process exits 0 once unlocked.
const std = @import("std");
const desktop = @import("desktop");
const Environment = desktop.env.Environment;
const mainloop = desktop.mainloop;
const linux = std.os.linux;
fn authenticate(_: [*:0]const u8, password: [*:0]const u8) bool {
    const success = std.mem.eql(u8, std.mem.span(password), "fixture-password");
    std.debug.print("fixture-auth: {s}\n", .{if (success) "accepted" else "rejected"});
    return success;
}
const Outcome = struct {
    ready_fd: c_int,
    ended: bool = false,
    unlocked: bool = false,
    fn locked(data: ?*anyopaque) void {
        const self: *Outcome = @ptrCast(@alignCast(data));
        if (self.ready_fd < 0) return;
        _ = linux.write(self.ready_fd, "1", 1);
        _ = linux.close(self.ready_fd);
        self.ready_fd = -1;
    }
    fn finished(data: ?*anyopaque, unlocked: bool) void {
        const self: *Outcome = @ptrCast(@alignCast(data));
        self.ended = true;
        self.unlocked = unlocked;
    }
};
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
    var ready_fd: c_int = -1;
    if (args.len == 3 and std.mem.eql(u8, args[1], "--ready-fd")) {
        ready_fd = try std.fmt.parseInt(c_int, args[2], 10);
    } else if (args.len != 1) return error.InvalidArguments;
    var resources: desktop.Resources = .init(init.gpa, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    var outcome: Outcome = .{ .ready_fd = ready_fd };
    const locker = try desktop.lock.Locker.create(init.gpa, init.io, environ, loop, &resources, .{ .authenticator = authenticate }, .{ .context = &outcome, .locked = &Outcome.locked, .finished = &Outcome.finished });
    while (!outcome.ended) _ = loop.iteration(true);
    locker.destroy();
    if (!outcome.unlocked) return error.LockNotUnlocked;
}
