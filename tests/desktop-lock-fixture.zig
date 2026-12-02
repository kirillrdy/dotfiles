const std = @import("std");
const Environment = @import("desktop").env.Environment;
const mainloop = @import("desktop").mainloop;
fn authenticate(_: [*:0]const u8, password: [*:0]const u8) bool {
    const success = std.mem.eql(u8, std.mem.span(password), "fixture-password");
    std.debug.print("fixture-auth: {s}\n", .{if (success) "accepted" else "rejected"});
    return success;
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
    const start: usize = if (args.len > 1 and std.mem.eql(u8, args[1], "lock")) 2 else 1;
    var resources: @import("desktop").Resources = .init(init.gpa, std.heap.page_allocator, init.io, environ);
    defer resources.deinit();
    try @import("desktop").lock.runWithAuthenticator(init.gpa, init.io, environ, loop, &resources, args[0], args[start..], authenticate);
}
