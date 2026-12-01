//! Real PAM dispatcher with an isolated login substack and a fixed dummy token.
const std = @import("std");
const linux = std.os.linux;
const pam = @import("desktop").pam;
fn converse(_: c_int, _: [*c][*c]const pam.pam_message, _: [*c][*c]pam.pam_response, _: ?*anyopaque) callconv(.c) c_int {
    return pam.PAM_CONV_ERR;
}
pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    if (args.len != 2) return error.ExpectedPrivatePolicy;
    const conversation = pam.pam_conv{ .conv = &converse, .appdata_ptr = null };
    var handle: ?*pam.pam_handle_t = null;
    const user = @import("desktop").users.byId(init.io, linux.getuid()) orelse return error.NoUser;
    try std.testing.expectEqual(@as(c_int, 0), pam.pam_start_confdir("greetd-test", user.name().ptr, &conversation, (try allocator.dupeSentinel(u8, args[1], 0)).ptr, &handle));
    defer _ = pam.pam_end(handle, 0);
    const authenticated = pam.pam_authenticate(handle, 0);
    std.debug.print("private PAM authentication: {d}\n", .{authenticated});
    try std.testing.expectEqual(@as(c_int, 0), authenticated);
    const opened = pam.pam_open_session(handle, 0);
    std.debug.print("private PAM session: {d}\n", .{opened});
    try std.testing.expectEqual(@as(c_int, 0), opened);
    try std.testing.expectEqual(@as(c_int, 0), pam.pam_close_session(handle, 0));
}
