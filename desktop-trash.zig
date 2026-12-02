//! Moving files to the home trash, per the freedesktop.org Trash specification:
//! the file goes to $XDG_DATA_HOME/Trash/files and a matching .trashinfo in
//! Trash/info records where it came from and when it was deleted.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const paths = @import("desktop-paths.zig");
const DateTime = @import("desktop-datetime.zig").DateTime;
const Zone = @import("desktop-datetime.zig").Zone;
const Resources = @import("desktop-resources.zig").Resources;

pub const Error = error{ CrossDevice, TrashFailed, OutOfMemory };

/// Moves the absolute `path` to the trash. Files on another file system than
/// the home trash fail with error.CrossDevice rather than being copied.
pub fn trash(a: std.mem.Allocator, resources: *Resources, path: []const u8) Error!void {
    const root = try std.fmt.allocPrint(a, "{s}/Trash", .{std.mem.trimEnd(u8, resources.dirs().data, "/")});
    defer a.free(root);
    return trashInto(a, resources.io, resources.localZone(), root, path);
}

fn trashInto(a: std.mem.Allocator, io: std.Io, zone: *const Zone, root: []const u8, path: []const u8) Error!void {
    const files_dir = try std.fmt.allocPrint(a, "{s}/files", .{root});
    defer a.free(files_dir);
    const info_dir = try std.fmt.allocPrint(a, "{s}/info", .{root});
    defer a.free(info_dir);
    paths.makeDirectories(io, files_dir, 0o700) catch return error.TrashFailed;
    paths.makeDirectories(io, info_dir, 0o700) catch return error.TrashFailed;

    const contents = try infoContents(a, io, zone, path);
    defer a.free(contents);
    const name = std.fs.path.basename(path);
    const extension = std.fs.path.extension(name);
    const stem = if (extension.len == name.len) name else name[0 .. name.len - extension.len];
    const cwd = std.Io.Dir.cwd();
    var attempt: usize = 1;
    while (attempt < 10_000) : (attempt += 1) {
        // "name.ext", then "name.2.ext", "name.3.ext", ... as GIO names duplicates.
        const candidate = if (attempt == 1) try a.dupe(u8, name) else try std.fmt.allocPrint(a, "{s}.{d}{s}", .{ stem, attempt, extension });
        defer a.free(candidate);
        const info_path = try std.fmt.allocPrint(a, "{s}/{s}.trashinfo", .{ info_dir, candidate });
        defer a.free(info_path);
        // Claiming the info file first reserves the name, as the spec requires.
        const file = cwd.createFile(io, info_path, .{ .exclusive = true, .permissions = .fromMode(0o600) }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return error.TrashFailed,
        };
        file.writeStreamingAll(io, contents) catch {
            file.close(io);
            cwd.deleteFile(io, info_path) catch {};
            return error.TrashFailed;
        };
        file.close(io);
        const target = try std.fmt.allocPrint(a, "{s}/{s}", .{ files_dir, candidate });
        defer a.free(target);
        cwd.renamePreserve(path, cwd, target, io) catch |err| {
            cwd.deleteFile(io, info_path) catch {};
            switch (err) {
                // A stray file without info holds the name; try the next one.
                error.PathAlreadyExists => continue,
                error.CrossDevice => return error.CrossDevice,
                else => return error.TrashFailed,
            }
        };
        return;
    }
    return error.TrashFailed;
}

fn infoContents(a: std.mem.Allocator, io: std.Io, zone: *const Zone, path: []const u8) Error![]u8 {
    const uri = paths.fileUri(a, path) catch return error.TrashFailed;
    defer a.free(uri);
    // The spec stores the path percent-encoded like a URI, without the scheme.
    const escaped = if (std.mem.startsWith(u8, uri, "file://")) uri["file://".len..] else return error.TrashFailed;
    const now = DateTime.now(io, zone) catch return error.TrashFailed;
    var buffer: [32]u8 = undefined;
    const stamp = now.format(&buffer, "%Y-%m-%dT%H:%M:%S") catch return error.TrashFailed;
    return std.fmt.allocPrint(a, "[Trash Info]\nPath={s}\nDeletionDate={s}\n", .{ escaped, stamp });
}

test "trash info records the percent-encoded original path" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const data = try paths.createTemporaryDirectory(a, std.testing.io, environ, "trash-test-");
    defer {
        std.Io.Dir.cwd().deleteTree(io, data) catch {};
        a.free(data);
    }
    const original = try std.fmt.allocPrint(a, "{s}/a b.txt", .{data});
    defer a.free(original);
    const contents = try infoContents(a, std.testing.io, &Zone.utc, original);
    defer a.free(contents);
    try std.testing.expect(std.mem.startsWith(u8, contents, "[Trash Info]\nPath="));
    try std.testing.expect(std.mem.indexOf(u8, contents, "/a%20b.txt\nDeletionDate=") != null);
}

test "trashing keeps both files when names collide" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    const a = std.testing.allocator;
    const io = std.testing.io;
    const cwd = std.Io.Dir.cwd();
    const data = try paths.createTemporaryDirectory(a, std.testing.io, environ, "trash-test-");
    defer {
        cwd.deleteTree(io, data) catch {};
        a.free(data);
    }
    const root = try std.fmt.allocPrint(a, "{s}/Trash", .{data});
    defer a.free(root);
    const original = try std.fmt.allocPrint(a, "{s}/notes.txt", .{data});
    defer a.free(original);
    for (0..2) |_| {
        const file = try cwd.createFile(io, original, .{});
        file.close(io);
        try trashInto(a, io, &Zone.utc, root, original);
        try std.testing.expect(!paths.exists(std.testing.io, original));
    }
    for ([_][]const u8{ "files/notes.txt", "files/notes.2.txt", "info/notes.txt.trashinfo", "info/notes.2.txt.trashinfo" }) |name| {
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ root, name });
        defer a.free(path);
        try std.testing.expect(paths.exists(std.testing.io, path));
    }
}
