//! Installed applications from XDG desktop entries, in Zig, with the semantics
//! of GIO's GDesktopAppInfo: the application
//! directories and desktop file IDs, GKeyFile parsing with localized keys,
//! visibility rules, Exec field codes and command-line parsing, and launching
//! either by executing the command or by D-Bus activation.
//!
//! Applications are reference counted and owned by their callers. The catalog
//! of installed applications is cached for the main thread and rescanned when
//! an application directory changes.
const std = @import("std");
const mainloop = @import("desktop-loop");
const linux = std.os.linux;
const paths = @import("desktop-paths.zig");
const Resources = @import("desktop-resources.zig").Resources;

/// One desktop entry. Every string and list is owned and freed by the last `unref`.
pub const App = struct {
    allocator: std.mem.Allocator,
    refs: u32 = 1,
    id: []const u8 = "",
    filename: ?[]const u8 = null,
    name: []const u8 = "Unnamed",
    display_name: []const u8 = "Unnamed",
    icon_value: ?[]const u8 = null,
    icon: ?[]const u8 = null,
    exec: ?[]const u8 = null,
    path: ?[]const u8 = null,
    terminal: bool = false,
    no_display: bool = false,
    hidden: bool = false,
    dbus_activatable: bool = false,
    only_show_in: ?[]const []const u8 = null,
    not_show_in: ?[]const []const u8 = null,
    mime_types: []const []const u8 = &.{},

    pub fn ref(self: *App) *App {
        self.refs += 1;
        return self;
    }

    pub fn unref(self: *App) void {
        self.refs -= 1;
        if (self.refs == 0) self.destroy();
    }

    fn destroy(self: *App) void {
        const gpa = self.allocator;
        gpa.free(self.id);
        if (self.filename) |value| gpa.free(value);
        gpa.free(self.name);
        gpa.free(self.display_name);
        for ([_]?[]const u8{ self.icon_value, self.icon, self.exec, self.path }) |field| if (field) |value| gpa.free(value);
        for ([_]?[]const []const u8{ self.only_show_in, self.not_show_in, self.mime_types }) |field| if (field) |values| freeStrings(gpa, values);
        gpa.destroy(self);
    }

    pub fn parse(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, data: []const u8, id: []const u8, filename: ?[]const u8) !?*App {
        return build(gpa, io, environ, data, id, filename) catch |err| if (err == error.NotApplication) null else err;
    }

    fn build(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, data: []const u8, id: []const u8, filename: ?[]const u8) !*App {
        var file = KeyFile.parse(gpa, data) catch return error.NotApplication;
        defer file.deinit();
        if (file.first_group == null or !std.mem.eql(u8, file.first_group.?, "Desktop Entry")) return error.NotApplication;
        const group = "Desktop Entry";
        {
            const kind = file.string(group, "Type") orelse return error.NotApplication;
            defer gpa.free(kind);
            if (!std.mem.eql(u8, kind, "Application")) return error.NotApplication;
        }
        if (file.string(group, "TryExec")) |try_exec| {
            defer gpa.free(try_exec);
            if (try_exec.len > 0) gpa.free(paths.findProgram(gpa, io, environ, try_exec) orelse return error.NotApplication);
        }
        const self = try gpa.create(App);
        self.* = .{ .allocator = gpa, .name = "", .display_name = "" };
        errdefer self.destroy();
        self.exec = file.string(group, "Exec");
        if (self.exec) |command| if (command.len > 0) {
            const words = shellParse(gpa, command) catch return error.NotApplication;
            defer freeArgv(gpa, words);
            gpa.free(paths.findProgram(gpa, io, environ, words[0]) orelse return error.NotApplication);
        };
        const languages = languageNames(environ, gpa) catch &.{};
        defer freeStrings(gpa, languages);
        self.id = try gpa.dupe(u8, id);
        self.filename = if (filename) |value| try gpa.dupe(u8, value) else null;
        self.name = file.localeString(group, "Name", languages) orelse try gpa.dupe(u8, "Unnamed");
        self.display_name = file.localeString(group, "X-GNOME-FullName", languages) orelse try gpa.dupe(u8, self.name);
        self.icon_value = file.string(group, "Icon");
        if (file.localeString(group, "Icon", languages)) |value| {
            defer gpa.free(value);
            self.icon = try gpa.dupe(u8, iconName(value));
        }
        self.path = file.string(group, "Path");
        self.terminal = file.boolean(group, "Terminal");
        self.no_display = file.boolean(group, "NoDisplay");
        self.hidden = file.boolean(group, "Hidden");
        self.dbus_activatable = file.boolean(group, "DBusActivatable");
        self.only_show_in = file.list(group, "OnlyShowIn");
        self.not_show_in = file.list(group, "NotShowIn");
        self.mime_types = file.list(group, "MimeType") orelse &.{};
        return self;
    }

    pub fn shouldShow(self: *const App, environ: *const std.process.Environ.Map) bool {
        if (self.no_display) return false;
        var desktops = std.mem.splitScalar(u8, environ.get("XDG_CURRENT_DESKTOP") orelse "", ':');
        while (desktops.next()) |desktop| {
            if (desktop.len == 0) continue;
            if (self.only_show_in) |names| for (names) |value| if (std.mem.eql(u8, value, desktop)) return true;
            if (self.not_show_in) |names| for (names) |value| if (std.mem.eql(u8, value, desktop)) return false;
        }
        return self.only_show_in == null;
    }

    fn argvFor(self: *const App, allocator: std.mem.Allocator, uris: *[]const []const u8) ![][]u8 {
        const command = self.exec orelse return error.MissingCommand;
        var expanded: std.ArrayList(u8) = .empty;
        defer expanded.deinit(allocator);
        const offered = uris.len;
        var i: usize = 0;
        while (i < command.len) : (i += 1) {
            if (command[i] != '%' or i + 1 == command.len) {
                try expanded.append(allocator, command[i]);
                continue;
            }
            i += 1;
            try self.expandCode(allocator, &expanded, command[i], uris);
        }
        if (offered > 0 and uris.len == offered) {
            try expanded.append(allocator, ' ');
            try self.expandCode(allocator, &expanded, 'f', uris);
        }
        return shellParse(allocator, expanded.items);
    }

    fn expandCode(self: *const App, allocator: std.mem.Allocator, out: *std.ArrayList(u8), code: u8, uris: *[]const []const u8) !void {
        switch (code) {
            '%' => try out.append(allocator, '%'),
            'i' => if (self.icon) |icon| {
                try out.appendSlice(allocator, "--icon ");
                try shellQuote(allocator, out, icon);
            },
            'c' => try shellQuote(allocator, out, self.name),
            'k' => if (self.filename) |filename| try shellQuote(allocator, out, filename),
            'u', 'f' => if (uris.len > 0) {
                try expandUri(allocator, out, code, uris.*[0]);
                uris.* = uris.*[1..];
            },
            'U', 'F' => {
                for (uris.*, 0..) |uri, n| {
                    if (n > 0) try out.append(allocator, ' ');
                    try expandUri(allocator, out, code, uri);
                }
                uris.* = uris.*[uris.len..];
            },
            else => {},
        }
    }

    fn expandUri(allocator: std.mem.Allocator, out: *std.ArrayList(u8), code: u8, uri: []const u8) !void {
        if (code == 'u' or code == 'U') return shellQuote(allocator, out, uri);
        if (std.fs.path.isAbsolute(uri)) return shellQuote(allocator, out, uri);
        const path = paths.pathFromUri(allocator, uri) orelse return;
        defer allocator.free(path);
        try shellQuote(allocator, out, path);
    }

    pub fn launch(self: *const App, gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, options: LaunchOptions, done: ?Done, context: ?*anyopaque) !void {
        if (self.dbus_activatable) if (busName(self.id)) |name| return activate(gpa, io, environ, loop, name, options, done, context);
        const directory = if (self.path) |value| (if (value.len > 0) value else null) else null;
        const launched_file = if (self.filename) |filename| try std.fmt.allocPrint(gpa, "GIO_LAUNCHED_DESKTOP_FILE={s}", .{filename}) else null;
        defer if (launched_file) |value| gpa.free(value);
        const environment: []const []const u8 = if (launched_file) |*value| value[0..1] else &.{};
        var remaining = options.uris;
        while (true) {
            const args = try self.launchArgsFor(gpa, &remaining);
            defer freeArgv(gpa, args);
            try spawnDetached(io, environ, gpa, loop, args, .{
                .directory = directory,
                .environment = environment,
            });
            if (remaining.len == 0) break;
        }
        if (done) |callback| Completion.later(gpa, loop, callback, context, true);
    }

    /// Free the result with `freeArgv`.
    pub fn launchArgsFor(self: *const App, allocator: std.mem.Allocator, uris: *[]const []const u8) ![][]u8 {
        const args = try self.argvFor(allocator, uris);
        if (!self.terminal) return args;
        errdefer freeArgv(allocator, args);
        const wrapped = try allocator.alloc([]u8, args.len + 2);
        errdefer allocator.free(wrapped);
        wrapped[0] = try allocator.dupe(u8, "ghostty");
        errdefer allocator.free(wrapped[0]);
        wrapped[1] = try allocator.dupe(u8, "-e");
        @memcpy(wrapped[2..], args);
        allocator.free(args);
        return wrapped;
    }
};

pub fn freeArgv(allocator: std.mem.Allocator, argv: []const []u8) void {
    for (argv) |word| allocator.free(word);
    allocator.free(argv);
}

const LaunchOptions = struct {
    uris: []const []const u8 = &.{},
    request: ?*?*@import("desktop-dbus-loop.zig").Request = null,
};

pub const Done = *const fn (?*anyopaque, bool) void;

const Completion = struct {
    allocator: std.mem.Allocator,
    done: Done,
    context: ?*anyopaque,
    ok: bool,

    fn later(gpa: std.mem.Allocator, loop: *mainloop.MainLoop, done: Done, context: ?*anyopaque, ok: bool) void {
        const self = gpa.create(Completion) catch return done(context, ok);
        self.* = .{ .allocator = gpa, .done = done, .context = context, .ok = ok };
        _ = loop.idle(self, deliver);
    }

    fn deliver(self: *Completion) bool {
        const done = self.done;
        const context = self.context;
        const ok = self.ok;
        self.allocator.destroy(self);
        done(context, ok);
        return false;
    }

    fn replied(self: *Completion, reply: @import("dbus").Reply) void {
        const done = self.done;
        const context = self.context;
        self.allocator.destroy(self);
        done(context, reply == .ok);
    }

    fn ignored(_: ?*anyopaque, reply: @import("dbus").Reply) void {
        if (reply != .ok) std.log.warn("D-Bus activation failed: {s}", .{reply.failed.text});
    }
};

fn busName(id: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, id, ".desktop")) return null;
    const name = id[0 .. id.len - ".desktop".len];
    if (name.len == 0 or name.len > 255 or std.mem.indexOfScalar(u8, name, '.') == null) return null;
    var elements = std.mem.splitScalar(u8, name, '.');
    while (elements.next()) |element| {
        if (element.len == 0 or std.ascii.isDigit(element[0])) return null;
        for (element) |byte| if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return null;
    }
    return name;
}

fn activate(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, name: []const u8, options: LaunchOptions, done: ?Done, context: ?*anyopaque) !void {
    const dbus = @import("dbus");
    const object = try gpa.alloc(u8, name.len + 1);
    defer gpa.free(object);
    object[0] = '/';
    for (name, object[1..]) |byte, *out| out.* = switch (byte) {
        '.' => '/',
        '-' => '_',
        else => byte,
    };
    const platform_data: dbus.Properties = .{ .entries = &.{} };
    const target: dbus.Connection.Call = .{ .destination = name, .path = object, .interface = "org.freedesktop.Application", .member = if (options.uris.len > 0) "Open" else "Activate" };
    var handler: dbus.ReplyHandler = &Completion.ignored;
    var state: ?*anyopaque = null;
    if (done) |callback| {
        const completion = try gpa.create(Completion);
        completion.* = .{ .allocator = gpa, .done = callback, .context = context, .ok = false };
        handler = mainloop.erase(Completion.replied);
        state = completion;
    }
    const dbus_loop = @import("desktop-dbus-loop.zig");
    const req = if (options.uris.len > 0)
        dbus_loop.request(gpa, io, environ, loop, .session, target, .{ options.uris, platform_data }, 25000, handler, state)
    else
        dbus_loop.request(gpa, io, environ, loop, .session, target, .{platform_data}, 25000, handler, state);
    if (options.request) |slot| slot.* = req;
}

fn iconName(value: []const u8) []const u8 {
    if (std.fs.path.isAbsolute(value)) return value;
    for ([_][]const u8{ ".png", ".xpm", ".svg", ".svgz" }) |suffix| if (std.mem.endsWith(u8, value, suffix)) {
        return value[0 .. value.len - suffix.len];
    };
    return value;
}

fn languageNames(environ: *const std.process.Environ.Map, allocator: std.mem.Allocator) ![]const []const u8 {
    var value: []const u8 = "C";
    for ([_][]const u8{ "LANGUAGE", "LC_ALL", "LC_MESSAGES", "LANG" }) |name| if (environ.get(name)) |found| if (found.len > 0) {
        value = found;
        break;
    };
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var locales = std.mem.splitScalar(u8, value, ':');
    while (locales.next()) |locale| if (locale.len > 0) try appendVariants(allocator, &names, locale);
    try names.ensureUnusedCapacity(allocator, 1);
    names.appendAssumeCapacity(try allocator.dupe(u8, "C"));
    return names.toOwnedSlice(allocator);
}

fn appendVariants(allocator: std.mem.Allocator, names: *std.ArrayList([]const u8), locale: []const u8) !void {
    const at = std.mem.indexOfScalar(u8, locale, '@');
    const modifier = if (at) |index| locale[index..] else "";
    const base = locale[0 .. at orelse locale.len];
    const dot = std.mem.indexOfScalar(u8, base, '.');
    const codeset = if (dot) |index| base[index..] else "";
    const before_codeset = base[0 .. dot orelse base.len];
    const underscore = std.mem.indexOfScalar(u8, before_codeset, '_');
    const territory = if (underscore) |index| before_codeset[index..] else "";
    const language = before_codeset[0 .. underscore orelse before_codeset.len];
    const present: u3 = @as(u3, @intFromBool(codeset.len > 0)) | @as(u3, @intFromBool(territory.len > 0)) << 1 | @as(u3, @intFromBool(modifier.len > 0)) << 2;
    var mask: u4 = 8;
    while (mask > 0) {
        mask -= 1;
        const parts: u3 = @intCast(mask);
        if (parts & ~present != 0) continue;
        try names.ensureUnusedCapacity(allocator, 1);
        names.appendAssumeCapacity(try std.mem.concat(allocator, u8, &.{
            language,
            if (parts & 2 != 0) territory else "",
            if (parts & 1 != 0) codeset else "",
            if (parts & 4 != 0) modifier else "",
        }));
    }
}

/// Groups and keys point into the parsed bytes. `string` and `list` return
/// copies the caller frees with `allocator.free` and `freeList`.
const KeyFile = struct {
    allocator: std.mem.Allocator,
    first_group: ?[]const u8 = null,
    entries: std.ArrayList(Entry) = .empty,
    /// The bytes the entries point into, when this key file owns them.
    data: []const u8 = &.{},

    pub fn deinit(self: *KeyFile) void {
        self.entries.deinit(self.allocator);
        self.allocator.free(self.data);
    }

    pub fn freeList(self: *const KeyFile, items: []const []const u8) void {
        for (items) |item| self.allocator.free(item);
        self.allocator.free(items);
    }

    const Entry = struct { group: []const u8, key: []const u8, value: []const u8 };

    pub fn parse(allocator: std.mem.Allocator, data: []const u8) !KeyFile {
        if (!std.unicode.utf8ValidateSlice(data)) return error.InvalidKeyFile;
        var self: KeyFile = .{ .allocator = allocator };
        errdefer self.entries.deinit(allocator);
        var group: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, data, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trimStart(u8, std.mem.trimEnd(u8, raw_line, "\r"), " \t");
            if (line.len == 0 or line[0] == '#') continue;
            if (line[0] == '[') {
                const close = std.mem.indexOfScalar(u8, line, ']') orelse return error.InvalidKeyFile;
                if (std.mem.trimEnd(u8, line[close + 1 ..], " \t").len != 0) return error.InvalidKeyFile;
                group = line[1..close];
                if (self.first_group == null) self.first_group = group;
                continue;
            }
            const equals = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidKeyFile;
            const current = group orelse return error.InvalidKeyFile;
            const key = std.mem.trimEnd(u8, line[0..equals], " \t");
            if (key.len == 0) return error.InvalidKeyFile;
            const value = std.mem.trimStart(u8, line[equals + 1 ..], " \t");
            for (self.entries.items) |*entry| {
                if (std.mem.eql(u8, entry.group, current) and std.mem.eql(u8, entry.key, key)) {
                    entry.value = value;
                    break;
                }
            } else try self.entries.append(allocator, .{ .group = current, .key = key, .value = value });
        }
        return self;
    }

    fn raw(self: *const KeyFile, group: []const u8, key: []const u8) ?[]const u8 {
        for (self.entries.items) |entry| if (std.mem.eql(u8, entry.group, group) and std.mem.eql(u8, entry.key, key)) return entry.value;
        return null;
    }

    pub fn string(self: *const KeyFile, group: []const u8, key: []const u8) ?[]const u8 {
        return self.unescape(self.raw(group, key) orelse return null) catch null;
    }

    fn localeString(self: *const KeyFile, group: []const u8, key: []const u8, languages: []const []const u8) ?[]const u8 {
        var name: [256]u8 = undefined;
        for (languages) |language| {
            const localized = std.fmt.bufPrint(&name, "{s}[{s}]", .{ key, language }) catch continue;
            if (self.string(group, localized)) |value| return value;
        }
        return self.string(group, key);
    }

    pub fn boolean(self: *const KeyFile, group: []const u8, key: []const u8) bool {
        const value = std.mem.trimEnd(u8, self.raw(group, key) orelse return false, " \t");
        return std.mem.eql(u8, value, "true") or std.mem.eql(u8, value, "1");
    }

    pub fn list(self: *const KeyFile, group: []const u8, key: []const u8) ?[]const []const u8 {
        const value = self.raw(group, key) orelse return null;
        var items: std.ArrayList([]const u8) = .empty;
        defer {
            for (items.items) |item| self.allocator.free(item);
            items.deinit(self.allocator);
        }
        var start: usize = 0;
        var i: usize = 0;
        while (i < value.len) : (i += 1) {
            if (value[i] == '\\' and i + 1 < value.len) {
                i += 1;
                continue;
            }
            if (value[i] != ';') continue;
            self.appendUnescaped(&items, value[start..i]) catch return null;
            start = i + 1;
        }
        if (start < value.len) self.appendUnescaped(&items, value[start..]) catch return null;
        return items.toOwnedSlice(self.allocator) catch null;
    }

    fn appendUnescaped(self: *const KeyFile, items: *std.ArrayList([]const u8), value: []const u8) !void {
        try items.ensureUnusedCapacity(self.allocator, 1);
        items.appendAssumeCapacity(try self.unescape(value));
    }

    fn unescape(self: *const KeyFile, value: []const u8) ![]const u8 {
        var out = try self.allocator.alloc(u8, value.len);
        errdefer self.allocator.free(out);
        var len: usize = 0;
        var i: usize = 0;
        while (i < value.len) : (i += 1) {
            var byte = value[i];
            if (byte == '\\' and i + 1 < value.len) {
                i += 1;
                byte = switch (value[i]) {
                    's' => ' ',
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    '\\' => '\\',
                    ';' => ';',
                    else => return error.InvalidEscape,
                };
            }
            out[len] = byte;
            len += 1;
        }
        return self.allocator.realloc(out, len);
    }
};

/// Free the result with `freeArgv`.
fn shellParse(allocator: std.mem.Allocator, command: []const u8) ![][]u8 {
    var words: std.ArrayList([]u8) = .empty;
    defer {
        for (words.items) |parsed| allocator.free(parsed);
        words.deinit(allocator);
    }
    var word: std.ArrayList(u8) = .empty;
    defer word.deinit(allocator);
    var in_word = false;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const byte = command[i];
        switch (byte) {
            ' ', '\t', '\n' => {
                if (in_word) {
                    try finishWord(allocator, &words, &word);
                    in_word = false;
                }
            },
            '#' => if (in_word) try word.append(allocator, byte) else {
                while (i < command.len and command[i] != '\n') i += 1;
            },
            '\\' => {
                in_word = true;
                if (i + 1 >= command.len) return error.InvalidCommand;
                i += 1;
                if (command[i] != '\n') try word.append(allocator, command[i]);
            },
            '\'' => {
                in_word = true;
                const close = std.mem.indexOfScalarPos(u8, command, i + 1, '\'') orelse return error.InvalidCommand;
                try word.appendSlice(allocator, command[i + 1 .. close]);
                i = close;
            },
            '"' => {
                in_word = true;
                i += 1;
                while (true) : (i += 1) {
                    if (i >= command.len) return error.InvalidCommand;
                    switch (command[i]) {
                        '"' => break,
                        '\\' => if (i + 1 < command.len and std.mem.indexOfScalar(u8, "$`\"\\\n", command[i + 1]) != null) {
                            i += 1;
                            if (command[i] != '\n') try word.append(allocator, command[i]);
                        } else try word.append(allocator, '\\'),
                        else => |value| try word.append(allocator, value),
                    }
                }
            },
            else => {
                in_word = true;
                try word.append(allocator, byte);
            },
        }
    }
    if (in_word) try finishWord(allocator, &words, &word);
    if (words.items.len == 0) return error.EmptyCommand;
    return words.toOwnedSlice(allocator);
}

fn finishWord(allocator: std.mem.Allocator, words: *std.ArrayList([]u8), word: *std.ArrayList(u8)) !void {
    try words.ensureUnusedCapacity(allocator, 1);
    words.appendAssumeCapacity(try word.toOwnedSlice(allocator));
}

pub fn shellQuote(allocator: std.mem.Allocator, out: *std.ArrayList(u8), value: []const u8) !void {
    try out.append(allocator, '\'');
    for (value) |byte| if (byte == '\'') try out.appendSlice(allocator, "'\\''") else try out.append(allocator, byte);
    try out.append(allocator, '\'');
}

const DetachedOptions = struct {
    directory: ?[]const u8 = null,
    environment: []const []const u8 = &.{},
};

const SpawnError = error{ FileNotFound, AccessDenied, SpawnFailed, EmptyCommand, OutOfMemory };

fn reapDetached(ptr: *anyopaque) bool {
    const pid: linux.pid_t = @intCast(@intFromPtr(ptr));
    var status: i32 = 0;
    const rc = linux.wait4(pid, &status, linux.W.NOHANG, null);
    return (linux.errno(rc) == .SUCCESS and rc == 0) or linux.errno(rc) == .INTR;
}

fn spawnDetached(io: std.Io, environ: *const std.process.Environ.Map, gpa: std.mem.Allocator, loop: ?*mainloop.MainLoop, args: []const []const u8, options: DetachedOptions) SpawnError!void {
    if (args.len == 0) return error.EmptyCommand;
    var extra_env: ?std.process.Environ.Map = null;
    defer if (extra_env) |*m| m.deinit();
    if (options.environment.len > 0) {
        extra_env = try environ.clone(gpa);
        for (options.environment) |entry| {
            const eq = std.mem.indexOfScalar(u8, entry, '=') orelse return error.SpawnFailed;
            try extra_env.?.put(entry[0..eq], entry[eq + 1 ..]);
        }
    }
    const child = std.process.spawn(io, .{
        .argv = args,
        .environ_map = if (extra_env) |*m| m else environ,
        .cwd = if (options.directory) |dir| .{ .path = dir } else .inherit,
        .pgid = 0,
    }) catch |err| return switch (err) {
        error.FileNotFound, error.NotDir => error.FileNotFound,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.OutOfMemory => error.OutOfMemory,
        else => error.SpawnFailed,
    };
    if (loop) |l| if (child.id) |pid| {
        _ = l.timeout(500, @as(*anyopaque, @ptrFromInt(@as(usize, @intCast(pid)))), reapDetached);
    };
}

test "command lines split and quote like GLib" {
    const allocator = std.testing.allocator;
    const words = try shellParse(allocator, "env 'a b' \"c \\\"d\\\" \\x\" e\\ f #comment\n g");
    defer freeArgv(allocator, words);
    const expected = [_][]const u8{ "env", "a b", "c \"d\" \\x", "e f", "g" };
    try std.testing.expectEqual(expected.len, words.len);
    for (expected, words) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expectError(error.InvalidCommand, shellParse(allocator, "'unterminated"));
    try std.testing.expectError(error.EmptyCommand, shellParse(allocator, "  # only a comment"));
    var quoted: std.ArrayList(u8) = .empty;
    defer quoted.deinit(allocator);
    try shellQuote(allocator, &quoted, "it's");
    try std.testing.expectEqualStrings("'it'\\''s'", quoted.items);
}

test "detached programs report exec failures" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const allocator = std.testing.allocator;
    try spawnDetached(std.testing.io, &environ, allocator, null, &.{ "true", "argument" }, .{});
    try std.testing.expectError(error.FileNotFound, spawnDetached(std.testing.io, &environ, allocator, null, &.{"/nonexistent/program"}, .{}));
    try std.testing.expectError(error.FileNotFound, spawnDetached(std.testing.io, &environ, allocator, null, &.{"desktop-missing-program"}, .{}));
    try std.testing.expectError(error.FileNotFound, spawnDetached(std.testing.io, &environ, allocator, null, &.{"true"}, .{ .directory = "/nonexistent/directory" }));
}

/// Free the result with `freeStrings`.
fn applicationDirectories(environ: *const std.process.Environ.Map, allocator: std.mem.Allocator, dirs: *const paths.Dirs) ![]const []const u8 {
    var directories: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (directories.items) |directory| allocator.free(directory);
        directories.deinit(allocator);
    }
    try paths.appendDataDirs(allocator, &directories, environ, dirs, "applications");
    try directories.ensureUnusedCapacity(allocator, 4);
    directories.appendAssumeCapacity(try allocator.dupe(u8, "/nix/var/nix/profiles/system/sw/share/applications"));
    const state = environ.get("XDG_STATE_HOME") orelse "";
    directories.appendAssumeCapacity(if (state.len > 0)
        try std.fmt.allocPrint(allocator, "{s}/nix/profiles/profile/share/applications", .{state})
    else
        try std.fmt.allocPrint(allocator, "{s}/.local/state/nix/profiles/profile/share/applications", .{dirs.home}));
    directories.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "/nix/var/nix/profiles/per-user/{s}/profile/share/applications", .{dirs.user_name}));
    directories.appendAssumeCapacity(try std.fmt.allocPrint(allocator, "/etc/profiles/per-user/{s}/share/applications", .{dirs.user_name}));
    return directories.toOwnedSlice(allocator);
}

fn freeStrings(allocator: std.mem.Allocator, strings: []const []const u8) void {
    for (strings) |string| allocator.free(string);
    allocator.free(strings);
}

pub fn all(gpa: std.mem.Allocator, resources: *Resources) ![]*App {
    const directories = try applicationDirectories(resources.environ, gpa, resources.dirs());
    defer freeStrings(gpa, directories);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer {
        var ids = seen.keyIterator();
        while (ids.next()) |id| gpa.free(id.*);
        seen.deinit(gpa);
    }
    var apps: std.ArrayList(*App) = .empty;
    errdefer {
        for (apps.items) |app| app.unref();
        apps.deinit(gpa);
    }
    for (directories) |directory| try collect(gpa, resources.io, resources.environ, directory, "", &seen, &apps);
    return apps.toOwnedSlice(gpa);
}

fn collect(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, directory: []const u8, prefix: []const u8, seen: *std.StringHashMapUnmanaged(void), apps: *std.ArrayList(*App)) !void {
    const entries = paths.list(gpa, io, directory) catch return;
    defer paths.freeList(gpa, entries);
    for (entries) |entry| {
        const full = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ directory, entry.name });
        defer gpa.free(full);
        const kind = if (entry.resolved) entry.kind else paths.kind(io, full);
        if (kind == .directory) {
            const nested = try std.fmt.allocPrint(gpa, "{s}{s}-", .{ prefix, entry.name });
            defer gpa.free(nested);
            try collect(gpa, io, environ, full, nested, seen, apps);
            continue;
        }
        if (kind != .file or !std.mem.endsWith(u8, entry.name, ".desktop")) continue;
        const id = try std.fmt.allocPrint(gpa, "{s}{s}", .{ prefix, entry.name });
        const slot = seen.getOrPut(gpa, id) catch |err| {
            gpa.free(id);
            return err;
        };
        if (slot.found_existing) {
            gpa.free(id);
            continue;
        }
        const data = paths.readFile(gpa, io, full, 1 << 20) catch continue;
        defer gpa.free(data);
        const app = try App.parse(gpa, io, environ, data, id, full) orelse continue;
        if (app.hidden) {
            app.unref();
            continue;
        }
        apps.append(gpa, app) catch |err| {
            app.unref();
            return err;
        };
    }
}

pub fn lookup(environ: *const std.process.Environ.Map, gpa: std.mem.Allocator, resources: *Resources, id: []const u8) ?*App {
    if (!std.mem.endsWith(u8, id, ".desktop") or std.mem.indexOfScalar(u8, id, '/') != null) return null;
    const io = resources.io;
    const directories = applicationDirectories(environ, gpa, resources.dirs()) catch return null;
    defer freeStrings(gpa, directories);
    const relative = gpa.dupe(u8, id) catch return null;
    defer gpa.free(relative);
    for (directories) |directory| {
        const dashes = std.mem.count(u8, id, "-");
        if (dashes > 12) continue;
        var choice: u32 = 0;
        while (choice < @as(u32, 1) << @intCast(dashes)) : (choice += 1) {
            var bit: u5 = 0;
            for (relative, id) |*byte, original| {
                byte.* = original;
                if (original != '-') continue;
                if (choice & (@as(u32, 1) << bit) != 0) byte.* = '/';
                bit += 1;
            }
            const full = std.fmt.allocPrint(gpa, "{s}/{s}", .{ directory, relative }) catch return null;
            defer gpa.free(full);
            if (paths.kind(io, full) != .file) continue;
            const data = paths.readFile(gpa, io, full, 1 << 20) catch continue;
            defer gpa.free(data);
            const app = (App.parse(gpa, io, environ, data, id, full) catch return null) orelse return null;
            if (app.hidden) {
                app.unref();
                return null;
            }
            return app;
        }
    }
    return null;
}

const AssociationDir = struct {
    lists: []KeyFile,
    applications: ?[]const u8,
    cache: ?KeyFile = null,

    fn deinit(self: *AssociationDir, allocator: std.mem.Allocator) void {
        for (self.lists) |*file| file.deinit();
        allocator.free(self.lists);
        if (self.cache) |*file| file.deinit();
    }
};

const Associations = struct {
    dirs: []AssociationDir,
    application_dirs: []const []const u8,

    fn deinit(self: *Associations, allocator: std.mem.Allocator) void {
        for (self.dirs) |*dir| dir.deinit(allocator);
        allocator.free(self.dirs);
        freeStrings(allocator, self.application_dirs);
    }
};

/// Free the result with `Associations.deinit`.
fn associationDirs(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, dirs: *const paths.Dirs) !Associations {
    var desktops: std.ArrayList([]const u8) = .empty;
    defer {
        for (desktops.items) |desktop| allocator.free(desktop);
        desktops.deinit(allocator);
    }
    var current = std.mem.splitScalar(u8, environ.get("XDG_CURRENT_DESKTOP") orelse "", ':');
    while (current.next()) |desktop| if (desktop.len > 0) {
        try desktops.ensureUnusedCapacity(allocator, 1);
        desktops.appendAssumeCapacity(try std.ascii.allocLowerString(allocator, desktop));
    };
    const application_dirs = try applicationDirectories(environ, allocator, dirs);
    errdefer freeStrings(allocator, application_dirs);
    var bases: std.ArrayList(struct { path: []const u8, applications: bool }) = .empty;
    defer bases.deinit(allocator);
    try bases.append(allocator, .{ .path = dirs.config, .applications = false });
    const config = environ.get("XDG_CONFIG_DIRS") orelse "";
    var config_dirs = std.mem.splitScalar(u8, if (config.len > 0) config else "/etc/xdg", ':');
    while (config_dirs.next()) |dir| if (dir.len > 0) try bases.append(allocator, .{ .path = std.mem.trimEnd(u8, dir, "/"), .applications = false });
    for (application_dirs) |dir| try bases.append(allocator, .{ .path = dir, .applications = true });
    var result: std.ArrayList(AssociationDir) = .empty;
    errdefer {
        for (result.items) |*dir| dir.deinit(allocator);
        result.deinit(allocator);
    }
    try result.ensureTotalCapacity(allocator, bases.items.len);
    for (bases.items) |base| {
        var lists: std.ArrayList(KeyFile) = .empty;
        errdefer {
            for (lists.items) |*file| file.deinit();
            lists.deinit(allocator);
        }
        for (desktops.items) |desktop| try appendKeyFile(allocator, io, &lists, "{s}/{s}-mimeapps.list", .{ base.path, desktop });
        try appendKeyFile(allocator, io, &lists, "{s}/mimeapps.list", .{base.path});
        var cache: ?KeyFile = null;
        if (base.applications) {
            const path = try std.fmt.allocPrint(allocator, "{s}/mimeinfo.cache", .{base.path});
            defer allocator.free(path);
            cache = readKeyFile(allocator, io, path);
        }
        result.appendAssumeCapacity(.{
            .lists = try lists.toOwnedSlice(allocator),
            .applications = if (base.applications) base.path else null,
            .cache = cache,
        });
    }
    return .{ .dirs = try result.toOwnedSlice(allocator), .application_dirs = application_dirs };
}

fn appendKeyFile(allocator: std.mem.Allocator, io: std.Io, lists: *std.ArrayList(KeyFile), comptime format: []const u8, args: anytype) !void {
    const path = try std.fmt.allocPrint(allocator, format, args);
    defer allocator.free(path);
    var file = readKeyFile(allocator, io, path) orelse return;
    errdefer file.deinit();
    try lists.append(allocator, file);
}

/// The key file owns the bytes it was read from; release it with `KeyFile.deinit`.
fn readKeyFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?KeyFile {
    const data = paths.readFile(allocator, io, path, 4 << 20) catch return null;
    var file = KeyFile.parse(allocator, data) catch {
        allocator.free(data);
        return null;
    };
    file.data = data;
    return file;
}

/// Free the result with `KeyFile.freeList`.
fn associated(file: *const KeyFile, group: []const u8, mime: []const u8, db: ?*const @import("desktop-mime.zig").Database) []const []const u8 {
    for (file.entries.items) |entry| {
        if (!std.mem.eql(u8, entry.group, group)) continue;
        const key = if (db) |value| value.unalias(entry.key) else entry.key;
        if (std.mem.eql(u8, key, mime)) return file.list(group, entry.key) orelse &.{};
    }
    return &.{};
}

fn contains(list: []const []const u8, value: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, value)) return true;
    return false;
}

fn masked(dirs: []const AssociationDir, dir: usize, apps: []const *App, id: []const u8) bool {
    const app = for (apps) |candidate| {
        if (std.mem.eql(u8, candidate.id, id)) break candidate;
    } else return false;
    for (dirs[0..dir]) |earlier| {
        const directory = earlier.applications orelse continue;
        if (inDirectory(app, directory)) return true;
    }
    return false;
}

fn inDirectory(app: *const App, directory: []const u8) bool {
    const filename = app.filename orelse return false;
    return std.mem.startsWith(u8, filename, directory) and filename.len > directory.len and filename[directory.len] == '/';
}

fn declares(app: *const App, mime: []const u8, db: ?*const @import("desktop-mime.zig").Database) bool {
    for (app.mime_types) |value| {
        const declared = if (db) |database| database.unalias(value) else value;
        if (std.mem.eql(u8, declared, mime)) return true;
    }
    return false;
}

fn defaultFor(gpa: std.mem.Allocator, resources: *Resources, content_type: []const u8) ?*App {
    const apps = allFor(gpa, resources, content_type) catch return null;
    defer {
        for (apps) |app| app.unref();
        gpa.free(apps);
    }
    return if (apps.len > 0) apps[0].ref() else null;
}

/// Desktop file IDs with owned copies, in insertion order.
const Ids = struct {
    items: std.ArrayList([]const u8) = .empty,

    fn deinit(self: *Ids, allocator: std.mem.Allocator) void {
        for (self.items.items) |id| allocator.free(id);
        self.items.deinit(allocator);
    }
    fn has(self: *const Ids, id: []const u8) bool {
        return contains(self.items.items, id);
    }
    fn add(self: *Ids, allocator: std.mem.Allocator, id: []const u8) !void {
        try self.items.ensureUnusedCapacity(allocator, 1);
        self.items.appendAssumeCapacity(try allocator.dupe(u8, id));
    }
};

fn allFor(gpa: std.mem.Allocator, resources: *Resources, content_type: []const u8) ![]*App {
    const db = resources.mimeDatabase();
    const ancestry: ?[]const []const u8 = if (db) |value| try value.ancestry(gpa, content_type) else null;
    defer if (ancestry) |owned| gpa.free(owned);
    const types = ancestry orelse &.{content_type};
    var associations = try associationDirs(gpa, resources.io, resources.environ, resources.dirs());
    defer associations.deinit(gpa);
    const dirs = associations.dirs;
    const apps = try all(gpa, resources);
    defer {
        for (apps) |app| app.unref();
        gpa.free(apps);
    }
    var blocklist: Ids = .{};
    defer blocklist.deinit(gpa);
    var results: Ids = .{};
    defer results.deinit(gpa);
    for (types) |mime| {
        for (dirs) |dir| for (dir.lists) |*file| {
            const defaults = associated(file, "Default Applications", mime, db);
            defer file.freeList(defaults);
            for (defaults) |id| if (!results.has(id)) try results.add(gpa, id);
        };
        for (dirs, 0..) |dir, index| {
            for (dir.lists) |*file| {
                const added = associated(file, "Added Associations", mime, db);
                defer file.freeList(added);
                for (added) |id| {
                    if (!masked(dirs, index, apps, id) and !blocklist.has(id) and !results.has(id)) try results.add(gpa, id);
                }
                const removed = associated(file, "Removed Associations", mime, db);
                defer file.freeList(removed);
                for (removed) |id| {
                    if (!masked(dirs, index, apps, id) and !blocklist.has(id) and !results.has(id)) try blocklist.add(gpa, id);
                }
            }
            if (dir.cache) |*cache| {
                const cached = associated(cache, "MIME Cache", mime, db);
                defer cache.freeList(cached);
                for (cached) |id| {
                    if (!masked(dirs, index, apps, id) and !blocklist.has(id) and !results.has(id)) try results.add(gpa, id);
                }
            } else if (dir.applications) |directory| {
                for (apps) |app| {
                    if (!inDirectory(app, directory) or !declares(app, mime, db)) continue;
                    if (!blocklist.has(app.id) and !results.has(app.id)) try results.add(gpa, app.id);
                }
            }
        }
    }
    var found: std.ArrayList(*App) = .empty;
    errdefer {
        for (found.items) |app| app.unref();
        found.deinit(gpa);
    }
    for (results.items.items) |id| for (apps) |app| if (std.mem.eql(u8, app.id, id)) {
        try found.append(gpa, app.ref());
        break;
    };
    return found.toOwnedSlice(gpa);
}

pub fn defaultForScheme(gpa: std.mem.Allocator, resources: *Resources, scheme: []const u8) ?*App {
    const prefix = "x-scheme-handler/";
    const mime = std.fmt.allocPrint(gpa, prefix ++ "{s}", .{scheme}) catch return null;
    defer gpa.free(mime);
    for (mime[prefix.len..]) |*byte| byte.* = std.ascii.toLower(byte.*);
    return defaultFor(gpa, resources, mime);
}

fn uriScheme(uri: []const u8) ?[]const u8 {
    if (uri.len == 0 or !std.ascii.isAlphabetic(uri[0])) return null;
    for (uri, 0..) |byte, i| {
        if (byte == ':') return if (i > 0) uri[0..i] else null;
        if (!(std.ascii.isAlphanumeric(byte) or byte == '+' or byte == '-' or byte == '.')) return null;
    }
    return null;
}

pub fn launchDefaultForUri(environ: *const std.process.Environ.Map, gpa: std.mem.Allocator, resources: *Resources, loop: *mainloop.MainLoop, uri: []const u8, options: LaunchOptions, done: ?Done, context: ?*anyopaque) !void {
    const io = resources.io;
    const scheme = uriScheme(uri) orelse return error.InvalidUri;
    const app = defaultForScheme(gpa, resources, scheme) orelse blk: {
        if (!std.ascii.eqlIgnoreCase(scheme, "file")) return error.NoHandler;
        const path = paths.pathFromUri(gpa, uri) orelse return error.InvalidUri;
        defer gpa.free(path);
        const db = resources.mimeDatabase() orelse return error.NoHandler;
        break :blk defaultFor(gpa, resources, db.forFile(io, path)) orelse return error.NoHandler;
    };
    defer app.unref();
    var launch_options = options;
    const list = [_][]const u8{uri};
    launch_options.uris = &list;
    try app.launch(gpa, io, environ, loop, launch_options, done, context);
}

test "key files and locales" {
    const allocator = std.testing.allocator;
    var file = try KeyFile.parse(allocator,
        \\# comment
        \\[Desktop Entry]
        \\Name = Files
        \\Name[de]=Dateien
        \\Name[de_DE@euro]=Dateien (Euro)
        \\Comment=a\sb\\c\nd
        \\OnlyShowIn=GNOME;KDE\;x;
        \\Terminal=true
        \\Name=Files Again
        \\[Other]
        \\Name=Ignored
    );
    defer file.deinit();
    const name = file.string("Desktop Entry", "Name").?;
    defer allocator.free(name);
    try std.testing.expectEqualStrings("Files Again", name);
    const comment = file.string("Desktop Entry", "Comment").?;
    defer allocator.free(comment);
    try std.testing.expectEqualStrings("a b\\c\nd", comment);
    try std.testing.expect(file.boolean("Desktop Entry", "Terminal"));
    const show = file.list("Desktop Entry", "OnlyShowIn").?;
    defer file.freeList(show);
    try std.testing.expectEqual(@as(usize, 2), show.len);
    try std.testing.expectEqualStrings("KDE;x", show[1]);
    var languages: std.ArrayList([]const u8) = .empty;
    defer {
        for (languages.items) |language| allocator.free(language);
        languages.deinit(allocator);
    }
    try appendVariants(allocator, &languages, "de_DE.UTF-8@euro");
    try std.testing.expectEqualStrings("de_DE.UTF-8@euro", languages.items[0]);
    try std.testing.expectEqualStrings("de_DE@euro", languages.items[1]);
    try std.testing.expectEqualStrings("de", languages.items[languages.items.len - 1]);
    const localized = file.localeString("Desktop Entry", "Name", languages.items).?;
    defer allocator.free(localized);
    try std.testing.expectEqualStrings("Dateien (Euro)", localized);
    try std.testing.expectError(error.InvalidKeyFile, KeyFile.parse(allocator, "[Desktop Entry]\nno equals\n"));
}

test "Exec field codes expand like GIO" {
    var environ = try std.testing.environ.createMap(std.testing.allocator);
    defer environ.deinit();
    const app = (try App.parse(std.testing.allocator, std.testing.io, &environ,
        \\[Desktop Entry]
        \\Type=Application
        \\Name=It's Mine
        \\Icon=mine.png
        \\Exec=sh -c "echo %%" %F %u %i %c %k --flag=%d
    , "mine.desktop", "/tmp/mine dir/mine.desktop")).?;
    defer app.unref();
    try std.testing.expectEqualStrings("mine", app.icon.?);
    try std.testing.expectEqualStrings("mine.png", app.icon_value.?);
    var none: []const []const u8 = &.{};
    const args = try app.argvFor(std.testing.allocator, &none);
    defer freeArgv(std.testing.allocator, args);
    const expected = [_][]const u8{ "sh", "-c", "echo %", "--icon", "mine", "It's Mine", "/tmp/mine dir/mine.desktop", "--flag=" };
    try std.testing.expectEqual(expected.len, args.len);
    for (expected, args) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "URIs expand into field codes like GIO" {
    const allocator = std.testing.allocator;
    const cases = [_]struct { exec: []const u8, uris: []const []const u8, expected: []const []const []const u8 }{
        .{ .exec = "viewer %f", .uris = &.{ "file:///tmp/a%20b", "file:///tmp/c" }, .expected = &.{ &.{ "viewer", "/tmp/a b" }, &.{ "viewer", "/tmp/c" } } },
        .{ .exec = "viewer %F", .uris = &.{ "file:///tmp/a", "https://x/y", "file:///tmp/c" }, .expected = &.{&.{ "viewer", "/tmp/a", "/tmp/c" }} },
        .{ .exec = "browser %u", .uris = &.{"https://example.com/?q=1&r=2"}, .expected = &.{&.{ "browser", "https://example.com/?q=1&r=2" }} },
        .{ .exec = "browser --new %U", .uris = &.{ "https://a", "mailto:b" }, .expected = &.{&.{ "browser", "--new", "https://a", "mailto:b" }} },
        .{ .exec = "plain", .uris = &.{"file:///tmp/x"}, .expected = &.{&.{ "plain", "/tmp/x" }} },
    };
    for (cases) |case| {
        const app: App = .{ .allocator = std.testing.allocator, .exec = case.exec, .name = "Case" };
        var remaining = case.uris;
        for (case.expected) |expected| {
            const args = try app.argvFor(allocator, &remaining);
            defer freeArgv(allocator, args);
            try std.testing.expectEqual(expected.len, args.len);
            for (expected, args) |want, got| try std.testing.expectEqualStrings(want, got);
        }
        try std.testing.expectEqual(@as(usize, 0), remaining.len);
    }
    try std.testing.expectEqualStrings("https", uriScheme("https://x").?);
    try std.testing.expect(uriScheme("/tmp/x") == null);
    try std.testing.expect(uriScheme("1abc:x") == null);
}
