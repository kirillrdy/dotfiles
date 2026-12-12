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
    /// Owns every string below.
    allocator: std.mem.Allocator,
    /// $HOME, else the password database, else "/".
    home: []const u8,
    /// The login name from the password database, else "somebody".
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
    specials: [special_count]?[]const u8,

    const special_count = @typeInfo(Special).@"enum".field_names.len;

    pub fn load(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) error{OutOfMemory}!Dirs {
        const user = @import("desktop-users.zig").byId(io, if (darwin) @import("desktop-darwin.zig").getuid() else linux.getuid());
        const user_home: []const u8 = if (user) |*pw| pw.home() else "";
        const home_dir = try allocator.dupe(u8, nonEmpty(environ, "HOME") orelse if (user_home.len > 0) user_home else "/");
        errdefer allocator.free(home_dir);
        const login: []const u8 = if (user) |*pw| pw.name() else "";
        const user_name = try allocator.dupe(u8, if (login.len > 0) login else "somebody");
        errdefer allocator.free(user_name);
        const real_name = try allocator.dupe(u8, if (user) |*pw| pw.fullName() else "");
        errdefer allocator.free(real_name);
        const data = try envOrJoin(allocator, environ, "XDG_DATA_HOME", home_dir, ".local/share");
        errdefer allocator.free(data);
        const config = try envOrJoin(allocator, environ, "XDG_CONFIG_HOME", home_dir, ".config");
        errdefer allocator.free(config);
        const cache = try envOrJoin(allocator, environ, "XDG_CACHE_HOME", home_dir, ".cache");
        errdefer allocator.free(cache);
        const runtime = try allocator.dupe(u8, nonEmpty(environ, "XDG_RUNTIME_DIR") orelse cache);
        errdefer allocator.free(runtime);
        var specials: [special_count]?[]const u8 = @splat(null);
        errdefer freeSpecials(allocator, &specials);
        try readUserDirs(allocator, io, home_dir, config, &specials);
        const desktop = &specials[@backingInt(Special.desktop)];
        if (desktop.* == null) desktop.* = try join(allocator, home_dir, "Desktop");
        return .{
            .allocator = allocator,
            .home = home_dir,
            .user_name = user_name,
            .real_name = real_name,
            .data = data,
            .config = config,
            .cache = cache,
            .runtime = runtime,
            .specials = specials,
        };
    }

    pub fn deinit(self: *Dirs) void {
        for ([_][]const u8{ self.home, self.user_name, self.real_name, self.data, self.config, self.cache, self.runtime }) |value| self.allocator.free(value);
        freeSpecials(self.allocator, &self.specials);
        self.* = undefined;
    }

    /// A directory from user-dirs.dirs. Only the desktop has a default (~/Desktop).
    pub fn special(self: *const Dirs, directory: Special) ?[]const u8 {
        return self.specials[@backingInt(directory)];
    }
};

fn freeSpecials(allocator: std.mem.Allocator, specials: []const ?[]const u8) void {
    for (specials) |value| if (value) |path| allocator.free(path);
}

/// The environment variable `name`, borrowed, unless unset or empty.
fn nonEmpty(environ: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = environ.get(name) orelse return null;
    return if (value.len == 0) null else value;
}

/// An owned copy of $`name`, else `base`/`child`.
fn envOrJoin(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map, name: []const u8, base: []const u8, child: []const u8) ![]const u8 {
    if (nonEmpty(environ, name)) |value| return allocator.dupe(u8, value);
    return join(allocator, base, child);
}

fn join(allocator: std.mem.Allocator, base: []const u8, child: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, base, "/"), child });
}

/// Fills `out` from $XDG_CONFIG_HOME/user-dirs.dirs; a missing or unreadable
/// file leaves it unchanged.
fn readUserDirs(allocator: std.mem.Allocator, io: std.Io, home_dir: []const u8, config: []const u8, out: *[8]?[]const u8) !void {
    const path = try join(allocator, config, "user-dirs.dirs");
    defer allocator.free(path);
    const contents = readFile(allocator, io, path, 64 * 1024) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer allocator.free(contents);
    try parseUserDirs(allocator, home_dir, contents, out);
}

/// Reads lines such as XDG_PICTURES_DIR="$HOME/Pictures", as GLib does. Each
/// path in `out` is owned; a later line for the same directory replaces it.
fn parseUserDirs(allocator: std.mem.Allocator, home_dir: []const u8, contents: []const u8, out: *[8]?[]const u8) !void {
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
        const prefix = if (relative) std.mem.trimEnd(u8, home_dir, "/") else "";
        const trimmed = std.mem.trimEnd(u8, line, "/");
        const path = if (prefix.len + trimmed.len == 0) try allocator.dupe(u8, "/") else try std.mem.concat(allocator, u8, &.{ prefix, trimmed });
        if (out[index]) |old| allocator.free(old);
        out[index] = path;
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
pub fn list(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]Listed {
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return error.FileNotFound;
    defer dir.close(io);
    var entries: std.ArrayList(Listed) = .empty;
    errdefer {
        for (entries.items) |entry| allocator.free(entry.name);
        entries.deinit(allocator);
    }
    var it = dir.iterate();
    while (it.next(io) catch return error.ReadFailed) |entry| {
        const kind_value: Kind = switch (entry.kind) {
            .directory => .directory,
            .file => .file,
            .unknown, .sym_link => .missing,
            else => .other,
        };
        const owned = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(owned);
        try entries.append(allocator, .{ .name = owned, .kind = kind_value, .resolved = kind_value != .missing });
    }
    return entries.toOwnedSlice(allocator);
}

/// Frees a listing returned by `list`.
pub fn freeList(allocator: std.mem.Allocator, entries: []const Listed) void {
    for (entries) |entry| allocator.free(entry.name);
    allocator.free(entries);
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
pub fn findProgram(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, program: []const u8) ?[]u8 {
    if (program.len == 0) return null;
    if (std.mem.indexOfScalar(u8, program, '/') != null) {
        if (!isExecutable(io, program)) return null;
        return allocator.dupe(u8, program) catch null;
    }
    const search = environ.get("PATH") orelse "/bin:/usr/bin:.";
    var directories = std.mem.splitScalar(u8, search, ':');
    while (directories.next()) |directory| {
        const candidate = std.fmt.allocPrint(allocator, "{s}/{s}", .{ if (directory.len == 0) "." else directory, program }) catch return null;
        if (isExecutable(io, candidate)) return candidate;
        allocator.free(candidate);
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
pub fn readFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, limit: usize) ![]u8 {
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.FileNotFound;
    defer file.close(io);
    var data: std.ArrayList(u8) = .empty;
    errdefer data.deinit(allocator);
    while (true) {
        if (data.items.len > limit) return error.FileTooBig;
        try data.ensureUnusedCapacity(allocator, 4096);
        const spare = data.unusedCapacitySlice();
        var bufs = [_][]u8{spare};
        const got = file.readStreaming(io, &bufs) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return error.ReadFailed,
        };
        data.items.len += got;
    }
    if (data.items.len > limit) return error.FileTooBig;
    return data.toOwnedSlice(allocator);
}

fn fillRandomSuffix(io: std.Io, tail: []u8) void {
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
    var random: [6]u8 = undefined;
    io.random(&random);
    for (random, tail) |byte, *slot| slot.* = alphabet[byte % alphabet.len];
}

/// Creates a new file named `prefix` plus six random characters, readable and
/// writable only by the user, like mkstemp. The caller closes the descriptor.
pub fn createTemporary(allocator: std.mem.Allocator, io: std.Io, prefix: []const u8) !struct { fd: std.Io.File.Handle, path: []u8 } {
    const path = try std.fmt.allocPrint(allocator, "{s}XXXXXX", .{prefix});
    errdefer allocator.free(path);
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
pub fn createTemporaryDirectory(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, prefix: []const u8) ![]u8 {
    const base = environ.get("TMPDIR") orelse "/tmp";
    const path = try std.fmt.allocPrint(allocator, "{s}/{s}XXXXXX", .{ std.mem.trimEnd(u8, if (base.len > 0) base else "/tmp", "/"), prefix });
    errdefer allocator.free(path);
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
pub fn canonicalize(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (path.len == 0 or path[0] != '/') return error.RelativePath;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const leading = std.mem.indexOfNone(u8, path, "/") orelse path.len;
    try out.appendNTimes(allocator, '/', if (leading == 2) 2 else 1);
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
        if (out.items.len > root) try out.append(allocator, '/');
        try out.appendSlice(allocator, part);
    }
    return out.toOwnedSlice(allocator);
}

/// A file:// URI for an absolute path, canonicalized and percent-encoded like
/// g_file_get_uri.
pub fn fileUri(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const canonical = try canonicalize(allocator, path);
    defer allocator.free(canonical);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "file://");
    for (canonical) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.indexOfScalar(u8, "!$&'()*+,-./:=@_~", byte) != null) {
            try out.append(allocator, byte);
        } else try out.print(allocator, "%{X:0>2}", .{byte});
    }
    return out.toOwnedSlice(allocator);
}

/// The local path of a file: URI, like g_filename_from_uri: any host is
/// accepted, a query or fragment is dropped, and escaped slashes or NULs and
/// relative paths are rejected.
pub fn pathFromUri(allocator: std.mem.Allocator, uri: []const u8) ?[]u8 {
    return decodeFileUri(allocator, uri) catch null;
}

fn decodeFileUri(allocator: std.mem.Allocator, uri: []const u8) ![]u8 {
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
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        var byte = rest[i];
        if (byte == '%') {
            if (i + 2 >= rest.len) return error.InvalidUri;
            byte = std.fmt.parseInt(u8, rest[i + 1 .. i + 3], 16) catch return error.InvalidUri;
            if (byte == 0 or byte == '/') return error.InvalidUri;
            i += 2;
        }
        try out.append(allocator, byte);
    }
    if (out.items.len == 0 or out.items[0] != '/') return error.InvalidUri;
    return out.toOwnedSlice(allocator);
}

test "file URIs and canonical paths roundtrip" {
    const allocator = std.testing.allocator;
    const canonical_cases = [_][2][]const u8{
        .{ "/", "/" },
        .{ "/a//b/./c/../d/", "/a/b/d" },
        .{ "/..", "/" },
    };
    for (canonical_cases) |case| {
        const actual = try canonicalize(allocator, case[0]);
        defer allocator.free(actual);
        try std.testing.expectEqualStrings(case[1], actual);
    }
    for ([_][]const u8{ "/", "/home/user/Pictures/東京 #1?.png", "/tmp/50% off;x=[1]{2}<3>|\"4\"" }) |path| {
        const uri = try fileUri(allocator, path);
        defer allocator.free(uri);
        const back = pathFromUri(allocator, uri).?;
        defer allocator.free(back);
        try std.testing.expectEqualStrings(path, back);
    }
    const decoded = pathFromUri(allocator, "file:///a%20b").?;
    defer allocator.free(decoded);
    try std.testing.expectEqualStrings("/a b", decoded);
    const plain = pathFromUri(allocator, "file:/plain").?;
    defer allocator.free(plain);
    try std.testing.expectEqualStrings("/plain", plain);
    for ([_][]const u8{ "file:///a%2Fb", "file:///a%00b", "file://bad host/x", "file:relative", "http://x/y", "file:///%zz", "file:///a%2" }) |invalid| {
        try std.testing.expect(pathFromUri(allocator, invalid) == null);
    }
}

test "user directories parse like xdg-user-dirs" {
    var out: [8]?[]const u8 = @splat(null);
    defer freeSpecials(std.testing.allocator, &out);
    try parseUserDirs(std.testing.allocator, "/home/u",
        \\# comment
        \\XDG_DESKTOP_DIR="$HOME/Old"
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

test "user directories load from the environment and free everything when an allocation fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "user-dirs.dirs", .data = "XDG_MUSIC_DIR=\"$HOME/A\"\nXDG_MUSIC_DIR=\"$HOME/Music\"\nXDG_DESKTOP_DIR=\"/desk\"\n" });
    const config = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(config);
    var test_environment: std.process.Environ.Map = .init(std.testing.allocator);
    defer test_environment.deinit();
    try test_environment.put("HOME", "/home/u/");
    try test_environment.put("XDG_CONFIG_HOME", config);
    try test_environment.put("XDG_RUNTIME_DIR", "");

    var dirs: Dirs = try .load(std.testing.allocator, std.testing.io, &test_environment);
    defer dirs.deinit();
    try std.testing.expectEqualStrings("/home/u/", dirs.home);
    try std.testing.expectEqualStrings("/home/u/.cache", dirs.cache);
    try std.testing.expectEqualStrings("/home/u/.local/share", dirs.data);
    try std.testing.expectEqualStrings(config, dirs.config);
    // An empty XDG_RUNTIME_DIR falls back to its own copy of the cache directory.
    try std.testing.expectEqualStrings(dirs.cache, dirs.runtime);
    try std.testing.expect(dirs.runtime.ptr != dirs.cache.ptr);
    try std.testing.expectEqualStrings("/home/u/Music", dirs.special(.music).?);
    try std.testing.expectEqualStrings("/desk", dirs.special(.desktop).?);

    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn load(allocator: std.mem.Allocator, environ: *const std.process.Environ.Map) !void {
            var loaded: Dirs = try .load(allocator, std.testing.io, environ);
            loaded.deinit();
        }
    }.load, .{&test_environment});
}

test "files, links, directories and temporary files" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var dirs: Dirs = try .load(allocator, io, environ);
    defer dirs.deinit();
    const base = try std.fmt.allocPrint(allocator, "{s}/desktop-paths-test-{d}", .{ dirs.runtime, linux.getpid() });
    defer allocator.free(base);
    const nested = try std.fmt.allocPrint(allocator, "{s}/a/b//c/", .{base});
    defer allocator.free(nested);
    try makeDirectories(io, nested, 0o700);
    try makeDirectories(io, nested, 0o700);
    try std.testing.expect(isDirectory(io, nested));
    const prefix = try std.fmt.allocPrint(allocator, "{s}/tmp-", .{base});
    defer allocator.free(prefix);
    const temporary = try createTemporary(allocator, io, prefix);
    defer allocator.free(temporary.path);
    {
        const file = fdio.blockingFile(temporary.fd);
        defer file.close(io);
        try file.writeStreamingAll(io, "hello");
    }
    try std.testing.expectEqual(Kind.file, kind(io, temporary.path));
    const contents = try readFile(allocator, io, temporary.path, 1024);
    defer allocator.free(contents);
    try std.testing.expectEqualStrings("hello", contents);
    try std.testing.expectError(error.FileTooBig, readFile(allocator, io, temporary.path, 2));
    const stat = try readFile(allocator, io, "/proc/self/stat", 1 << 20);
    defer allocator.free(stat);
    try std.testing.expect(stat.len > 0);
    try std.testing.expectEqual(Kind.missing, kind(io, "/nonexistent/desktop-paths"));
    std.Io.Dir.cwd().deleteFile(io, temporary.path) catch {};
    for ([_][]const u8{ "/a/b/c", "/a/b", "/a" }) |suffix| {
        const dir = try std.fmt.allocPrint(allocator, "{s}{s}", .{ base, suffix });
        defer allocator.free(dir);
        std.Io.Dir.cwd().deleteDir(io, dir) catch {};
    }
    std.Io.Dir.cwd().deleteDir(io, base) catch {};
}

/// Prepends package data directories to XDG_DATA_DIRS, which launched
/// applications also read.
pub fn setupDataDirs(environ: *std.process.Environ.Map, allocator: std.mem.Allocator) !void {
    if (@import("options").DATA_DIRS) |prefix| {
        const inherited = environ.get("XDG_DATA_DIRS");
        const dirs = try dataDirs(allocator, prefix, inherited orelse "");
        defer allocator.free(dirs);
        environ.put("XDG_DATA_DIRS", dirs) catch return error.EnvironmentSetupFailed;
    }
}

fn dataDirs(allocator: std.mem.Allocator, prefix: []const u8, inherited: []const u8) ![:0]u8 {
    var dirs: std.ArrayList([]const u8) = .empty;
    defer dirs.deinit(allocator);
    for ([_][]const u8{ prefix, inherited }) |paths| {
        var iter = std.mem.splitScalar(u8, paths, ':');
        next: while (iter.next()) |path| {
            if (path.len == 0) continue;
            for (dirs.items) |existing| if (std.mem.eql(u8, existing, path)) continue :next;
            try dirs.append(allocator, path);
        }
    }
    return std.mem.joinZ(allocator, ":", dirs.items);
}

test "package data directories precede inherited paths without duplicates" {
    const allocator = std.testing.allocator;
    const dirs = try dataDirs(allocator, "/desktop/share:/icons/share:/schemas", "/custom/share:/icons/share:/desktop/share");
    defer allocator.free(dirs);
    try std.testing.expectEqualStrings("/desktop/share:/icons/share:/schemas:/custom/share", dirs);
    const repeated = try dataDirs(allocator, "/desktop/share:/icons/share:/schemas", dirs);
    defer allocator.free(repeated);
    try std.testing.expectEqualStrings(dirs, repeated);
}

test "empty inherited directories do not add the current working directory" {
    const allocator = std.testing.allocator;
    const dirs = try dataDirs(allocator, "/desktop/share", "::");
    defer allocator.free(dirs);
    try std.testing.expectEqualStrings("/desktop/share", dirs);
}

test "configured startup prepends data directories idempotently" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const allocator = std.testing.allocator;
    try setupDataDirs(environ, allocator);
    if (@import("options").DATA_DIRS != null) {
        const first = try allocator.dupe(u8, environ.get("XDG_DATA_DIRS").?);
        defer allocator.free(first);
        try setupDataDirs(environ, allocator);
        try std.testing.expectEqualStrings(first, environ.get("XDG_DATA_DIRS").?);
    }
}
