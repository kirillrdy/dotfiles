//! The local user and group databases, read from /etc/passwd and /etc/group.
//!
//! Lookups use fixed buffers and system calls only, so a forked child may make
//! them before exec. Like libc's "files" NSS source, they see local accounts
//! only: accounts from LDAP, systemd-homed or DynamicUser= are not listed.
const std = @import("std");
const linux = std.os.linux;

const passwd_path = "/etc/passwd";
const group_path = "/etc/group";

/// One /etc/passwd entry. Its text fields point into its own line, so a copy
/// of the struct stays valid while the original goes away.
pub const User = struct {
    line: [1024]u8 = undefined,
    fields: [7]Field = undefined,
    uid: linux.uid_t = 0,
    gid: linux.gid_t = 0,

    const Field = struct { start: u16, len: u16 };

    fn field(self: *const User, index: usize) [:0]const u8 {
        const f = self.fields[index];
        return self.line[f.start .. f.start + f.len :0];
    }
    pub fn name(self: *const User) [:0]const u8 {
        return self.field(0);
    }
    /// The first comma-separated part of the comment (GECOS) field.
    pub fn fullName(self: *const User) []const u8 {
        return std.mem.sliceTo(self.field(4), ',');
    }
    pub fn home(self: *const User) [:0]const u8 {
        return self.field(5);
    }
    pub fn shell(self: *const User) [:0]const u8 {
        return self.field(6);
    }

    /// Parses a passwd line; null for comments, malformed or oversized lines.
    pub fn parse(text: []const u8) ?User {
        if (text.len == 0 or text.len >= @sizeOf(@FieldType(User, "line")) or text[0] == '#') return null;
        // NIS compatibility entries name no account of their own.
        if (text[0] == '+' or text[0] == '-') return null;
        if (std.mem.indexOfScalar(u8, text, 0) != null) return null;
        var user: User = .{};
        @memcpy(user.line[0..text.len], text);
        user.line[text.len] = 0;
        var start: usize = 0;
        for (&user.fields, 0..) |*slot, index| {
            const end = if (index == 6) text.len else std.mem.indexOfScalarPos(u8, text, start, ':') orelse return null;
            if (index == 6 and std.mem.indexOfScalarPos(u8, text, start, ':') != null) return null;
            slot.* = .{ .start = @intCast(start), .len = @intCast(end - start) };
            user.line[end] = 0;
            start = end + 1;
        }
        if (user.fields[0].len == 0) return null;
        user.uid = std.fmt.parseInt(linux.uid_t, user.field(2), 10) catch return null;
        user.gid = std.fmt.parseInt(linux.gid_t, user.field(3), 10) catch return null;
        return user;
    }
};

/// Reads a file line by line through a fixed buffer. Lines longer than the
/// buffer are skipped whole. The std.Io.Threaded file calls this makes are
/// plain system calls, so a forked child may use it before exec.
const Lines = struct {
    reader: std.Io.File.Reader,
    buffer: [4096]u8 = undefined,

    fn open(io: std.Io, path: []const u8) error{Unavailable}!Lines {
        const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.Unavailable;
        return .{ .reader = file.readerStreaming(io, &.{}) };
    }

    fn close(self: *Lines) void {
        self.reader.file.close(self.reader.io);
    }

    fn next(self: *Lines) ?[]const u8 {
        const reader = &self.reader.interface;
        // The buffer moves with the struct, so point the reader at it anew.
        reader.buffer = &self.buffer;
        while (true) return reader.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                _ = reader.discardDelimiterInclusive('\n') catch return null;
                continue;
            },
            error.ReadFailed => return null,
        };
    }
};

/// Iterates over every entry of a passwd file, like getpwent(3).
pub const Iterator = struct {
    lines: Lines,

    pub fn next(self: *Iterator) ?User {
        while (self.lines.next()) |line| if (User.parse(line)) |user| return user;
        return null;
    }

    pub fn close(self: *Iterator) void {
        self.lines.close();
    }
};

pub fn iterateFile(io: std.Io, path: []const u8) error{Unavailable}!Iterator {
    return .{ .lines = try Lines.open(io, path) };
}

pub fn iterate(io: std.Io) error{Unavailable}!Iterator {
    return iterateFile(io, passwd_path);
}

const Key = union(enum) { name: []const u8, id: linux.uid_t };

/// The first account in the passwd file at `path` matching `key`.
fn lookupIn(io: std.Io, path: []const u8, key: Key) ?User {
    var users = iterateFile(io, path) catch return null;
    defer users.close();
    while (users.next()) |user| {
        const matches = switch (key) {
            .name => |name| std.mem.eql(u8, user.name(), name),
            .id => |uid| user.uid == uid,
        };
        if (matches) return user;
    }
    return null;
}

/// The first local account with this name, like getpwnam(3).
pub fn byName(io: std.Io, name: []const u8) ?User {
    return lookupIn(io, passwd_path, .{ .name = name });
}

/// The first local account with this user ID, like getpwuid(3).
pub fn byId(io: std.Io, uid: linux.uid_t) ?User {
    return lookupIn(io, passwd_path, .{ .id = uid });
}

/// The most supplementary groups one user is given, bounding the stack buffer.
pub const max_groups = 1024;

/// `primary` followed by every group in the group file listing `user` as a
/// member, like getgrouplist(3). Groups past `out.len` are left out.
pub fn groupsIn(io: std.Io, path: []const u8, user: []const u8, primary: linux.gid_t, out: []linux.gid_t) []linux.gid_t {
    if (out.len == 0) return out;
    out[0] = primary;
    var count: usize = 1;
    var lines = Lines.open(io, path) catch return out[0..count];
    defer lines.close();
    while (lines.next()) |line| {
        if (count == out.len) break;
        if (line.len == 0 or line[0] == '#' or line[0] == '+' or line[0] == '-') continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        _ = fields.next() orelse continue; // name
        _ = fields.next() orelse continue; // password
        const gid = std.fmt.parseInt(linux.gid_t, fields.next() orelse continue, 10) catch continue;
        var members = std.mem.splitScalar(u8, fields.next() orelse continue, ',');
        while (members.next()) |member| {
            if (!std.mem.eql(u8, member, user)) continue;
            if (std.mem.indexOfScalar(linux.gid_t, out[0..count], gid) == null) {
                out[count] = gid;
                count += 1;
            }
            break;
        }
    }
    return out[0..count];
}

/// Sets the calling thread's supplementary groups for `user`, like
/// initgroups(3). Linux applies credentials per thread, so call this in a
/// single-threaded child, as with `setIdentity`.
pub fn initGroups(io: std.Io, user: []const u8, primary: linux.gid_t) error{SetGroupsFailed}!void {
    var buffer: [max_groups]linux.gid_t = undefined;
    const list = groupsIn(io, group_path, user, primary, &buffer);
    if (linux.errno(linux.setgroups(list.len, list.ptr)) != .SUCCESS) return error.SetGroupsFailed;
}

/// Drops to `user`'s groups, group and user ID, in that order. The system
/// calls change only the calling thread, so this is for a forked child.
pub fn setIdentity(io: std.Io, user: []const u8, uid: linux.uid_t, gid: linux.gid_t) error{ SetGroupsFailed, SetIdFailed }!void {
    try initGroups(io, user, gid);
    if (linux.errno(linux.setresgid(gid, gid, gid)) != .SUCCESS) return error.SetIdFailed;
    if (linux.errno(linux.setresuid(uid, uid, uid)) != .SUCCESS) return error.SetIdFailed;
}

test "passwd lines parse like the files database" {
    const user = User.parse("alice:x:1000:100:Alice Example,Room 1,,:/home/alice:/run/current-system/sw/bin/bash").?;
    try std.testing.expectEqualStrings("alice", user.name());
    try std.testing.expectEqual(@as(linux.uid_t, 1000), user.uid);
    try std.testing.expectEqual(@as(linux.gid_t, 100), user.gid);
    try std.testing.expectEqualStrings("Alice Example", user.fullName());
    try std.testing.expectEqualStrings("/home/alice", user.home());
    try std.testing.expectEqualStrings("/run/current-system/sw/bin/bash", user.shell());
    const copy = user;
    try std.testing.expectEqualStrings("/home/alice", copy.home());
    const empty_shell = User.parse("bob:x:1001:100::/home/bob:").?;
    try std.testing.expectEqualStrings("", empty_shell.shell());
    try std.testing.expectEqual(@as(?User, null), User.parse("# comment"));
    try std.testing.expectEqual(@as(?User, null), User.parse("+@netgroup::::::"));
    try std.testing.expectEqual(@as(?User, null), User.parse("short:x:1"));
    try std.testing.expectEqual(@as(?User, null), User.parse("extra:x:1:1::/:/bin/sh:more"));
    try std.testing.expectEqual(@as(?User, null), User.parse("bad:x:one:1::/:/bin/sh"));
}

test "lookups and group lists read database files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const long: [5000]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "passwd", .data = "root:x:0:0:System administrator:/root:/bin/sh\n" ++ &long ++ "\n\nalice:x:1000:100::/home/alice:/bin/sh\nalias:x:1000:100::/home/alias:/bin/sh" });
    try tmp.dir.writeFile(io, .{ .sub_path = "group", .data = "root:x:0:\nusers:x:100:\nwheel:x:1:root,alice\nvideo:x:26:bob,alice\naudio:x:17:alicex\n" });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const passwd = try std.fmt.bufPrint(&path_buffer, "{s}/passwd", .{dir});
    try std.testing.expectEqualStrings("/home/alice", lookupIn(io, passwd, .{ .name = "alice" }).?.home());
    try std.testing.expectEqualStrings("alice", lookupIn(io, passwd, .{ .id = 1000 }).?.name());
    try std.testing.expectEqualStrings("System administrator", lookupIn(io, passwd, .{ .id = 0 }).?.fullName());
    try std.testing.expectEqual(@as(?User, null), lookupIn(io, passwd, .{ .name = "nobody" }));
    var count: usize = 0;
    var users = try iterateFile(io, passwd);
    defer users.close();
    while (users.next()) |_| count += 1;
    try std.testing.expectEqual(@as(usize, 3), count);
    var group_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const group = try std.fmt.bufPrint(&group_buffer, "{s}/group", .{dir});
    var groups: [8]linux.gid_t = undefined;
    try std.testing.expectEqualSlices(linux.gid_t, &.{ 100, 1, 26 }, groupsIn(io, group, "alice", 100, &groups));
    try std.testing.expectEqualSlices(linux.gid_t, &.{ 1, 26 }, groupsIn(io, group, "alice", 1, &groups));
    try std.testing.expectEqualSlices(linux.gid_t, &.{100}, groupsIn(io, group, "alice", 100, groups[0..1]));
}

test "lines that fill the buffer are kept and longer ones skipped" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const fits: [4095]u8 = @splat('x');
    const too_long: [4096]u8 = @splat('y');
    try tmp.dir.writeFile(io, .{ .sub_path = "lines", .data = "a\n" ++ &fits ++ "\n" ++ &too_long ++ "\nb\n" ++ &too_long });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buffer[0..try tmp.dir.realPath(io, &buffer)];
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var lines = try Lines.open(io, try std.fmt.bufPrint(&path_buffer, "{s}/lines", .{dir}));
    defer lines.close();
    try std.testing.expectEqualStrings("a", lines.next().?);
    try std.testing.expectEqualStrings(&fits, lines.next().?);
    try std.testing.expectEqualStrings("b", lines.next().?);
    try std.testing.expectEqual(@as(?[]const u8, null), lines.next());
}

test "the running user matches libc's account database" {
    const c = @import("libc-reference");
    const uid = linux.getuid();
    const reference = c.getpwuid(uid) orelse return error.SkipZigTest;
    // An account libc found through another NSS source has no line of its own.
    const user = byId(std.testing.io, uid) orelse return error.SkipZigTest;
    try std.testing.expectEqualStrings(std.mem.span(reference.*.pw_name), user.name());
    try std.testing.expectEqualStrings(std.mem.span(reference.*.pw_dir), user.home());
    try std.testing.expectEqualStrings(std.mem.span(reference.*.pw_shell), user.shell());
    try std.testing.expectEqual(reference.*.pw_gid, user.gid);
    var expected: [max_groups]c.gid_t = undefined;
    var expected_count: c_int = expected.len;
    if (c.getgrouplist(reference.*.pw_name, reference.*.pw_gid, &expected, &expected_count) < 0) return error.SkipZigTest;
    var actual: [max_groups]linux.gid_t = undefined;
    const groups = groupsIn(std.testing.io, group_path, user.name(), user.gid, &actual);
    const want = expected[0..@intCast(expected_count)];
    std.mem.sort(c.gid_t, want, {}, std.sort.asc(c.gid_t));
    std.mem.sort(linux.gid_t, groups, {}, std.sort.asc(linux.gid_t));
    // NSS modules beyond files may add groups; every local one must agree.
    for (groups) |gid| try std.testing.expect(std.mem.indexOfScalar(c.gid_t, want, gid) != null);
}
