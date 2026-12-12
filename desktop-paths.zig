//! User directories, file queries and file URIs in Zig, with the semantics the
//! desktop previously took from GLib: XDG base directories, xdg-user-dirs,
//! lexical path canonicalization and RFC 8089 file URIs.
const std = @import("std");
const fdio = @import("desktop-fd");
const linux = std.os.linux;
const darwin = @import("builtin").os.tag.isDarwin();

/// The xdg-user-dirs directories, in GLib's GUserDirectory order.
pub const Special = enum { desktop, documents, download, music, pictures, public_share, templates, videos };

/// The user's directories, read from the environment, the password database
/// and user-dirs.dirs. Owners load them once and pass them down.
pub const Dirs = struct {
    arena: std.heap.ArenaAllocator,
    /// $HOME, else the password database, else "/".
    home: []const u8,
    /// The login name from the password database.
    user_name: []const u8,
    /// The full name from the password database's GECOS field, or "".
    real_name: []const u8,
    /// $XDG_DATA_HOME or ~/.local/share.
    data: []const u8,
    /// $XDG_CONFIG_HOME or ~/.config.
    config: []const u8,
    /// $XDG_CACHE_HOME or ~/.cache.
    cache: []const u8,
    /// $XDG_RUNTIME_DIR, else the cache directory.
    runtime: []const u8,
    specials: [@typeInfo(Special).@"enum".field_names.len]?[]const u8,

    pub fn load(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) Dirs {
        var arena: std.heap.ArenaAllocator = .init(allocator);
        const a = arena.allocator();
        const user = @import("desktop-users.zig").byId(io, if (darwin) @import("desktop-darwin.zig").getuid() else linux.getuid());
        const home_dir = nonEmpty(a, environ, "HOME") orelse if (user) |*pw| (if (pw.home().len > 0) a.dupe(u8, pw.home()) catch "/" else "/") else "/";
        const name = if (user) |*pw| a.dupe(u8, pw.name()) catch "" else "";
        const full_name = if (user) |*pw| pw.fullName() else "";
        const cache = nonEmpty(a, environ, "XDG_CACHE_HOME") orelse join(a, home_dir, ".cache");
        const config = nonEmpty(a, environ, "XDG_CONFIG_HOME") orelse join(a, home_dir, ".config");
        var specials: [@typeInfo(Special).@"enum".field_names.len]?[]const u8 = @splat(null);
        if (readFile(a, io, join(a, config, "user-dirs.dirs"), 64 * 1024)) |contents| {
            parseUserDirs(a, home_dir, contents, &specials);
        } else |_| {}
        if (specials[@backingInt(Special.desktop)] == null) specials[@backingInt(Special.desktop)] = join(a, home_dir, "Desktop");
        const real_name = a.dupe(u8, full_name) catch "";
        const data = nonEmpty(a, environ, "XDG_DATA_HOME") orelse join(a, home_dir, ".local/share");
        return .{
            .arena = arena,
            .home = home_dir,
            .user_name = if (name.len > 0) name else "somebody",
            .real_name = real_name,
            .data = data,
            .config = config,
            .cache = cache,
            .runtime = nonEmpty(a, environ, "XDG_RUNTIME_DIR") orelse cache,
            .specials = specials,
        };
    }

    pub fn deinit(self: *Dirs) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// A directory from user-dirs.dirs. Only the desktop has a default (~/Desktop).
    pub fn special(self: *const Dirs, directory: Special) ?[]const u8 {
        return self.specials[@backingInt(directory)];
    }
};

fn nonEmpty(a: std.mem.Allocator, environ: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = environ.get(name) orelse return null;
    if (value.len == 0) return null;
    return a.dupe(u8, value) catch null;
}

fn join(a: std.mem.Allocator, base: []const u8, child: []const u8) []const u8 {
    return std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, base, "/"), child }) catch "/";
}

/// Reads lines such as XDG_PICTURES_DIR="$HOME/Pictures", as GLib does.
fn parseUserDirs(a: std.mem.Allocator, home_dir: []const u8, contents: []const u8, out: *[8]?[]const u8) void {
    const keys = [_][]const u8{ "DESKTOP", "DOCUMENTS", "DOWNLOAD", "MUSIC", "PICTURES", "PUBLICSHARE", "TEMPLATES", "VIDEOS" };
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw| {
        var line = std.mem.trimStart(u8, raw, " \t");
        if (!std.mem.startsWith(u8, line, "XDG_")) continue;
        line = line[4..];
        const index = for (keys, 0..) |key, i| {
            if (std.mem.startsWith(u8, line, key) and std.mem.startsWith(u8, line[key.len..], "_DIR")) break i;
        } else continue;
        line = std.mem.trimStart(u8, line[keys[index].len + 4 ..], " \t");
        if (line.len == 0 or line[0] != '=') continue;
        line = std.mem.trimStart(u8, line[1..], " \t");
        if (line.len > 0 and line[0] == '"') {
            line = line[1..];
            line = line[0 .. std.mem.indexOfScalar(u8, line, '"') orelse continue];
        } else line = std.mem.trimEnd(u8, line, " \t\r");
        var relative = false;
        if (std.mem.startsWith(u8, line, "$HOME")) {
            line = line[5..];
            relative = true;
        } else if (line.len == 0 or line[0] != '/') continue;
        if (relative and line.len > 0 and line[0] != '/') continue;
        // Trailing slashes are dropped, but "/" stays "/".
        const trimmed = std.mem.trimEnd(u8, line, "/");
        const path = if (relative)
            std.fmt.allocPrint(a, "{s}{s}", .{ std.mem.trimEnd(u8, home_dir, "/"), trimmed }) catch continue
        else
            a.dupe(u8, if (trimmed.len == 0) "/" else trimmed) catch continue;
        out[index] = if (path.len == 0) "/" else path;
    }
}

pub const Kind = enum { missing, file, directory, other };

/// The type of `path`, following symbolic links.
pub fn kind(io: std.Io, path: []const u8) Kind {
    if (path.len == 0) return .missing;
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return .missing;
    return switch (stat.kind) {
        .directory => .directory,
        .file => .file,
        else => .other,
    };
}

/// The device and inode a path resolves to, identifying the file however it is reached.
pub fn identity(path: []const u8) ?u128 {
    var name: [std.fs.max_path_bytes:0]u8 = undefined;
    const z = terminate(path, &name) orelse return null;
    if (darwin) return @import("desktop-darwin.zig").identity(z);
    var info: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z, 0, .{ .INO = true }, &info)) != .SUCCESS or !info.mask.INO) return null;
    const device = (@as(u64, info.dev_major) << 32) | info.dev_minor;
    return (@as(u128, device) << 64) | info.ino;
}

pub fn exists(io: std.Io, path: []const u8) bool {
    return kind(io, path) != .missing;
}

pub fn isDirectory(io: std.Io, path: []const u8) bool {
    return kind(io, path) == .directory;
}

fn terminate(path: []const u8, buffer: *[std.fs.max_path_bytes:0]u8) ?[*:0]const u8 {
    if (path.len >= buffer.len or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    return buffer;
}

/// The names in a directory, without "." and "..", in directory order.
pub fn list(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]Listed {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return error.FileNotFound;
    defer dir.close(io);
    var entries: std.ArrayList(Listed) = .empty;
    errdefer {
        for (entries.items) |entry| a.free(entry.name);
        entries.deinit(a);
    }
    var it = dir.iterate();
    while (it.next(io) catch return error.ReadFailed) |entry| {
        const kind_value: Kind = switch (entry.kind) {
            .directory => .directory,
            .file => .file,
            .unknown, .sym_link => .missing,
            else => .other,
        };
        const owned = try a.dupe(u8, entry.name);
        errdefer a.free(owned);
        try entries.append(a, .{ .name = owned, .kind = kind_value, .resolved = kind_value != .missing });
    }
    return entries.toOwnedSlice(a);
}

/// A directory entry. When `resolved` is false (symbolic links and file systems
/// without types), `kind` is unknown and the caller asks `kind()` for the target.
pub const Listed = struct { name: []const u8, kind: Kind, resolved: bool };

/// Whether `path` is an executable regular file, following symbolic links.
pub fn isExecutable(io: std.Io, path: []const u8) bool {
    if (kind(io, path) != .file) return false;
    std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch return false;
    return true;
}

/// Finds a program as g_find_program_for_path does: a path containing a slash
/// is used as given, otherwise each $PATH directory is searched.
pub fn findProgram(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, program: []const u8) ?[]u8 {
    if (program.len == 0) return null;
    if (std.mem.indexOfScalar(u8, program, '/') != null) {
        if (!isExecutable(io, program)) return null;
        return a.dupe(u8, program) catch null;
    }
    const search = environ.get("PATH") orelse "/bin:/usr/bin:.";
    var directories = std.mem.splitScalar(u8, search, ':');
    while (directories.next()) |directory| {
        const candidate = std.fmt.allocPrint(a, "{s}/{s}", .{ if (directory.len == 0) "." else directory, program }) catch return null;
        if (isExecutable(io, candidate)) return candidate;
        a.free(candidate);
    }
    return null;
}

/// Creates `path` and any missing parents; succeeds if it is already a directory.
pub fn makeDirectories(io: std.Io, path: []const u8, mode: u32) !void {
    if (path.len == 0) return error.InvalidPath;
    _ = std.Io.Dir.cwd().createDirPathStatus(io, path, .fromMode(@intCast(mode))) catch return error.CreateDirectoryFailed;
    if (!isDirectory(io, path)) return error.CreateDirectoryFailed;
}

/// Reads a whole file, including procfs files that report a zero size.
pub fn readFile(a: std.mem.Allocator, io: std.Io, path: []const u8, limit: usize) ![]u8 {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.FileNotFound;
    defer file.close(io);
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(a);
    while (true) {
        if (data.items.len > limit) return error.FileTooBig;
        try data.ensureUnusedCapacity(a, 4096);
        const spare = data.unusedCapacitySlice();
        var bufs = [_][]u8{spare};
        const got = file.readStreaming(io, &bufs) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return error.ReadFailed,
        };
        data.items.len += got;
    }
    if (data.items.len > limit) return error.FileTooBig;
    return data.toOwnedSlice(a);
}

/// The target of a symbolic link, such as /proc/self/exe.
pub fn readLink(a: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var target: [std.fs.max_path_bytes]u8 = undefined;
    const got = std.Io.Dir.cwd().readLink(io, path, &target) catch return error.ReadLinkFailed;
    if (got >= target.len) return error.ReadLinkFailed;
    return a.dupe(u8, target[0..got]);
}

fn fillRandomSuffix(io: std.Io, tail: []u8) void {
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    var random: [6]u8 = undefined;
    io.random(&random);
    for (random, tail) |byte, *slot| slot.* = alphabet[byte % alphabet.len];
}

/// Creates a new file named `prefix` plus six random characters, readable and
/// writable only by the user, like mkstemp. The caller closes the descriptor.
pub fn createTemporary(a: std.mem.Allocator, io: std.Io, prefix: []const u8) !struct { fd: std.Io.File.Handle, path: []u8 } {
    const path = try std.fmt.allocPrint(a, "{s}XXXXXX", .{prefix});
    errdefer a.free(path);
    for (0..100) |_| {
        fillRandomSuffix(io, path[prefix.len..]);
        const file = std.Io.Dir.cwd().createFile(io, path, .{
            .read = true,
            .exclusive = true,
            .permissions = .fromMode(0o600),
        }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return error.CreateFileFailed,
        };
        return .{ .fd = file.handle, .path = path };
    }
    return error.CreateFileFailed;
}

/// Creates a new private directory named `prefix` plus six random characters
/// in $TMPDIR or /tmp, like g_dir_make_tmp.
pub fn createTemporaryDirectory(a: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, prefix: []const u8) ![]u8 {
    const base = environ.get("TMPDIR") orelse "/tmp";
    const path = try std.fmt.allocPrint(a, "{s}/{s}XXXXXX", .{ std.mem.trimEnd(u8, if (base.len > 0) base else "/tmp", "/"), prefix });
    errdefer a.free(path);
    for (0..100) |_| {
        fillRandomSuffix(io, path[path.len - 6 ..]);
        std.Io.Dir.cwd().createDir(io, path, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return error.CreateDirectoryFailed,
        };
        return path;
    }
    return error.CreateDirectoryFailed;
}

/// Resolves "." and ".." and repeated or trailing slashes without touching the
/// file system, as GLib does for file paths. Exactly two leading slashes stay,
/// as POSIX allows them a distinct meaning.
pub fn canonicalize(a: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0 or path[0] != '/') return error.RelativePath;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    const leading = std.mem.indexOfNone(u8, path, "/") orelse path.len;
    try out.appendNTimes(a, '/', if (leading == 2) 2 else 1);
    const root = out.items.len;
    var parts = std.mem.tokenizeScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (out.items.len > root) {
                const slash = std.mem.lastIndexOfScalar(u8, out.items[root..], '/');
                out.items.len = if (slash) |s| root + s else root;
            }
            continue;
        }
        if (out.items.len > root) try out.append(a, '/');
        try out.appendSlice(a, part);
    }
    return out.toOwnedSlice(a);
}

/// A file:// URI for an absolute path, canonicalized and percent-encoded like
/// g_file_get_uri.
pub fn fileUri(a: std.mem.Allocator, path: []const u8) ![]u8 {
    const canonical = try canonicalize(a, path);
    defer a.free(canonical);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "file://");
    for (canonical) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "!$&'()*+,-./:=@_~", byte) != null) {
            try out.append(a, byte);
        } else try out.print(a, "%{X:0>2}", .{byte});
    }
    return out.toOwnedSlice(a);
}

/// The local path of a file: URI, like g_filename_from_uri: any host is
/// accepted, a query or fragment is dropped, and escaped slashes or NULs and
/// relative paths are rejected.
pub fn pathFromUri(a: std.mem.Allocator, uri: []const u8) ?[]u8 {
    return decodeFileUri(a, uri) catch null;
}

fn decodeFileUri(a: std.mem.Allocator, uri: []const u8) ![]u8 {
    if (uri.len < 6 or !std.ascii.eqlIgnoreCase(uri[0..5], "file:") or uri[5] != '/') return error.InvalidUri;
    var rest = uri[5..];
    if (std.mem.startsWith(u8, rest, "//")) {
        const slash = std.mem.indexOfScalarPos(u8, rest, 2, '/') orelse return error.InvalidUri;
        for (rest[2..slash]) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '.')) return error.InvalidUri;
        rest = rest[slash..];
    }
    // A query or fragment is not part of the path.
    rest = rest[0 .. std.mem.indexOfAny(u8, rest, "?#") orelse rest.len];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        var byte = rest[i];
        if (byte == '%') {
            if (i + 2 >= rest.len) return error.InvalidUri;
            byte = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch return error.InvalidUri;
            if (byte == 0 or byte == '/') return error.InvalidUri;
            i += 2;
        }
        try out.append(a, byte);
    }
    if (out.items.len == 0 or out.items[0] != '/') return error.InvalidUri;
    return out.toOwnedSlice(a);
}

test "file URIs and canonical paths roundtrip" {
    const a = std.testing.allocator;
    const canonical_cases = [_][2][]const u8{
        .{ "/", "/" },
        .{ "/a//b/./c/../d/", "/a/b/d" },
        .{ "/..", "/" },
    };
    for (canonical_cases) |case| {
        const actual = try canonicalize(a, case[0]);
        defer a.free(actual);
        try std.testing.expectEqualStrings(case[1], actual);
    }
    for ([_][]const u8{ "/", "/home/user/Pictures/東京 #1?.png", "/tmp/50% off;x=[1]{2}<3>|\"4\"" }) |path| {
        const uri = try fileUri(a, path);
        defer a.free(uri);
        const back = pathFromUri(a, uri).?;
        defer a.free(back);
        try std.testing.expectEqualStrings(path, back);
    }
    const decoded = pathFromUri(a, "file:///a%20b").?;
    defer a.free(decoded);
    try std.testing.expectEqualStrings("/a b", decoded);
    const plain = pathFromUri(a, "file:/plain").?;
    defer a.free(plain);
    try std.testing.expectEqualStrings("/plain", plain);
    for ([_][]const u8{ "file:///a%2Fb", "file:///a%00b", "file://bad host/x", "file:relative", "http://x/y", "file:///%zz", "file:///a%2" }) |invalid| {
        try std.testing.expect(pathFromUri(a, invalid) == null);
    }
}

test "user directories parse like xdg-user-dirs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var out: [8]?[]const u8 = @splat(null);
    parseUserDirs(arena.allocator(), "/home/u",
        \\# comment
        \\XDG_DESKTOP_DIR="$HOME/Desktop"
        \\  XDG_PICTURES_DIR = "$HOME/Media/Pictures/"
        \\XDG_MUSIC_DIR="/srv/music"
        \\XDG_VIDEOS_DIR="$HOME"
        \\XDG_DOCUMENTS_DIR="relative"
        \\XDG_DOWNLOAD_DIR="$HOMEbad"
        \\XDG_PUBLICSHARE_DIR="/"
    , &out);
    try std.testing.expectEqualStrings("/home/u/Desktop", out[0].?);
    try std.testing.expect(out[1] == null);
    try std.testing.expect(out[2] == null);
    try std.testing.expectEqualStrings("/srv/music", out[3].?);
    try std.testing.expectEqualStrings("/home/u/Media/Pictures", out[4].?);
    try std.testing.expectEqualStrings("/", out[5].?);
    try std.testing.expectEqualStrings("/home/u", out[7].?);
}

test "files, links, directories and temporary files" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const a = std.testing.allocator;
    const io = std.testing.io;
    var dirs: Dirs = .load(a, io, environ);
    defer dirs.deinit();
    const base = try std.fmt.allocPrint(a, "{s}/desktop-paths-test-{d}", .{ dirs.runtime, linux.getpid() });
    defer a.free(base);
    const nested = try std.fmt.allocPrint(a, "{s}/a/b//c/", .{base});
    defer a.free(nested);
    try makeDirectories(io, nested, 0o700);
    try makeDirectories(io, nested, 0o700);
    try std.testing.expect(isDirectory(io, nested));
    const prefix = try std.fmt.allocPrint(a, "{s}/tmp-", .{base});
    defer a.free(prefix);
    const temporary = try createTemporary(a, io, prefix);
    defer a.free(temporary.path);
    {
        const file = fdio.blockingFile(temporary.fd);
        defer file.close(io);
        try file.writeStreamingAll(io, "hello");
    }
    try std.testing.expectEqual(Kind.file, kind(io, temporary.path));
    const contents = try readFile(a, io, temporary.path, 1024);
    defer a.free(contents);
    try std.testing.expectEqualStrings("hello", contents);
    try std.testing.expectError(error.FileTooBig, readFile(a, io, temporary.path, 2));
    const exe = try readLink(a, io, "/proc/self/exe");
    defer a.free(exe);
    try std.testing.expect(exe[0] == '/');
    const stat = try readFile(a, io, "/proc/self/stat", 1 << 20);
    defer a.free(stat);
    try std.testing.expect(stat.len > 0);
    try std.testing.expectEqual(Kind.missing, kind(io, "/nonexistent/desktop-paths"));
    std.Io.Dir.cwd().deleteFile(io, temporary.path) catch {};
    for ([_][]const u8{ "/a/b/c", "/a/b", "/a" }) |suffix| {
        const dir = try std.fmt.allocPrint(a, "{s}{s}", .{ base, suffix });
        defer a.free(dir);
        std.Io.Dir.cwd().deleteDir(io, dir) catch {};
    }
    std.Io.Dir.cwd().deleteDir(io, base) catch {};
}

/// Prepends package data directories to XDG_DATA_DIRS, which launched
/// applications also read.
pub fn setupDataDirs(environ: *std.process.Environ.Map, a: std.mem.Allocator) !void {
    if (@import("options").DATA_DIRS) |prefix| {
        const inherited = environ.get("XDG_DATA_DIRS");
        const dirs = try dataDirs(a, prefix, inherited orelse "");
        defer a.free(dirs);
        environ.put("XDG_DATA_DIRS", dirs) catch return error.EnvironmentSetupFailed;
    }
}

fn dataDirs(a: std.mem.Allocator, prefix: []const u8, inherited: []const u8) ![:0]u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(a);
    for ([_][]const u8{ prefix, inherited }) |paths| {
        var iter = std.mem.splitScalar(u8, paths, ':');
        next: while (iter.next()) |path| {
            if (path.len == 0) continue;
            for (dirs.items) |existing| if (std.mem.eql(u8, existing, path)) continue :next;
            try dirs.append(a, path);
        }
    }
    return std.mem.joinZ(a, ":", dirs.items);
}

test "package data directories precede inherited paths without duplicates" {
    const a = std.testing.allocator;
    const dirs = try dataDirs(a, "/desktop/share:/icons/share:/schemas", "/custom/share:/icons/share:/desktop/share");
    defer a.free(dirs);
    try std.testing.expectEqualStrings("/desktop/share:/icons/share:/schemas:/custom/share", dirs);
    const repeated = try dataDirs(a, "/desktop/share:/icons/share:/schemas", dirs);
    defer a.free(repeated);
    try std.testing.expectEqualStrings(dirs, repeated);
}

test "empty inherited directories do not add the current working directory" {
    const a = std.testing.allocator;
    const dirs = try dataDirs(a, "/desktop/share", "::");
    defer a.free(dirs);
    try std.testing.expectEqualStrings("/desktop/share", dirs);
}

test "configured startup prepends data directories idempotently" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const a = std.testing.allocator;
    try setupDataDirs(environ, a);
    if (@import("options").DATA_DIRS != null) {
        const first = try a.dupe(u8, environ.get("XDG_DATA_DIRS").?);
        defer a.free(first);
        try setupDataDirs(environ, a);
        try std.testing.expectEqualStrings(first, environ.get("XDG_DATA_DIRS").?);
    }
}
