//! Installed applications from XDG desktop entries, in Zig, with the semantics
//! the desktop previously took from GIO's GDesktopAppInfo: the application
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

pub const App = struct {
    refs: u32 = 1,
    arena: std.heap.ArenaAllocator,
    /// The desktop file ID, such as "org.gnome.Nautilus.desktop"; empty for commands.
    id: []const u8 = "",
    filename: ?[]const u8 = null,
    name: []const u8 = "Unnamed",
    /// X-GNOME-FullName when present, otherwise the name.
    display_name: []const u8 = "Unnamed",
    /// The raw Icon value.
    icon_value: ?[]const u8 = null,
    /// The icon to load: an absolute path, or a theme name without an image suffix.
    icon: ?[]const u8 = null,
    exec: ?[]const u8 = null,
    path: ?[]const u8 = null,
    terminal: bool = false,
    no_display: bool = false,
    hidden: bool = false,
    dbus_activatable: bool = false,
    only_show_in: ?[]const []const u8 = null,
    not_show_in: ?[]const []const u8 = null,
    startup_wm_class: ?[]const u8 = null,
    /// The MimeType list, as written.
    mime_types: []const []const u8 = &.{},

    pub fn ref(self: *App) *App {
        self.refs += 1;
        return self;
    }

    pub fn unref(self: *App) void {
        self.refs -= 1;
        if (self.refs == 0) {
            var arena = self.arena;
            arena.deinit();
        }
    }

    /// Parses a desktop entry; null when GIO would not consider it an application.
    /// Parses a desktop entry; `io` checks that its programs exist.
    pub fn parse(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, data: []const u8, id: []const u8, filename: ?[]const u8) !?*App {
        var arena = std.heap.ArenaAllocator.init(gpa);
        const self = build(&arena, io, environ, data, id, filename) catch |err| {
            arena.deinit();
            return if (err == error.NotApplication) null else err;
        };
        self.arena = arena;
        return self;
    }

    fn build(arena: *std.heap.ArenaAllocator, io: std.Io, environ: *const std.process.Environ.Map, data: []const u8, id: []const u8, filename: ?[]const u8) !*App {
        const allocator = arena.allocator();
        const file = KeyFile.parse(allocator, data) catch return error.NotApplication;
        if (file.first_group == null or !std.mem.eql(u8, file.first_group.?, "Desktop Entry")) return error.NotApplication;
        const group = "Desktop Entry";
        const kind = file.string(group, "Type") orelse return error.NotApplication;
        if (!std.mem.eql(u8, kind, "Application")) return error.NotApplication;
        if (file.string(group, "TryExec")) |try_exec| if (try_exec.len > 0) {
            if (paths.findProgram(allocator, io, environ, try_exec) == null) return error.NotApplication;
        };
        const exec = file.string(group, "Exec");
        if (exec) |command| if (command.len > 0) {
            const words = shellParse(allocator, command) catch return error.NotApplication;
            if (paths.findProgram(allocator, io, environ, words[0]) == null) return error.NotApplication;
        };
        const languages = languageNames(environ, allocator) catch &.{};
        const self = try allocator.create(App);
        self.* = .{ .arena = undefined };
        self.id = try allocator.dupe(u8, id);
        self.filename = if (filename) |value| try allocator.dupe(u8, value) else null;
        if (file.localeString(group, "Name", languages)) |value| self.name = value;
        self.display_name = file.localeString(group, "X-GNOME-FullName", languages) orelse self.name;
        self.icon_value = file.string(group, "Icon");
        if (file.localeString(group, "Icon", languages)) |value| self.icon = iconName(value);
        self.exec = exec;
        self.path = file.string(group, "Path");
        self.terminal = file.boolean(group, "Terminal");
        self.no_display = file.boolean(group, "NoDisplay");
        self.hidden = file.boolean(group, "Hidden");
        self.dbus_activatable = file.boolean(group, "DBusActivatable");
        self.only_show_in = file.list(group, "OnlyShowIn");
        self.not_show_in = file.list(group, "NotShowIn");
        self.startup_wm_class = file.string(group, "StartupWMClass");
        self.mime_types = file.list(group, "MimeType") orelse &.{};
        return self;
    }

    /// An application that runs `command`, like g_app_info_create_from_commandline.
    pub fn fromCommandLine(gpa: std.mem.Allocator, command: []const u8, name: []const u8) !*App {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const allocator = arena.allocator();
        const self = try allocator.create(App);
        self.* = .{ .arena = undefined, .exec = try allocator.dupe(u8, command), .name = try allocator.dupe(u8, name) };
        self.display_name = self.name;
        self.arena = arena;
        return self;
    }

    /// Whether menus list the application, honouring XDG_CURRENT_DESKTOP.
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

    /// Whether the command accepts URIs (%u or %U) rather than only local files.
    pub fn supportsUris(self: *const App) bool {
        const command = self.exec orelse return false;
        return std.mem.indexOf(u8, command, "%u") != null or std.mem.indexOf(u8, command, "%U") != null;
    }

    /// The command with field codes expanded and no files, split into arguments.
    pub fn argv(self: *const App, allocator: std.mem.Allocator) ![][]u8 {
        var none: []const []const u8 = &.{};
        return self.argvFor(allocator, &none);
    }

    /// The command for the next of `uris`, consuming those it uses, as GIO's
    /// expand_application_parameters: %u and %f take one, %U and %F take all,
    /// and a command without them gets one file appended. %f gives local paths
    /// and skips URIs without one.
    pub fn argvFor(self: *const App, allocator: std.mem.Allocator, uris: *[]const []const u8) ![][]u8 {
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
        // GIO appends a file argument when no field code took one.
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
            // Deprecated and unknown codes expand to nothing.
            else => {},
        }
    }

    fn expandUri(allocator: std.mem.Allocator, out: *std.ArrayList(u8), code: u8, uri: []const u8) !void {
        if (code == 'u' or code == 'U') return shellQuote(allocator, out, uri);
        // %f and %F want paths; a plain path is already one.
        if (std.fs.path.isAbsolute(uri)) return shellQuote(allocator, out, uri);
        const path = paths.pathFromUri(allocator, uri) orelse return;
        try shellQuote(allocator, out, path);
    }

    /// Starts the application with `options`: D-Bus activation or Open when the
    /// entry asks for it, otherwise its command once per URI group, in a
    /// terminal when Terminal is set. Errors that are known at once are
    /// returned; otherwise `done`, when given, later receives the outcome on
    /// the main loop.
    pub fn launch(self: *const App, gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, options: LaunchOptions, done: ?Done, context: ?*anyopaque) !void {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const allocator = arena.allocator();
        if (self.dbus_activatable) if (busName(self.id)) |name| return activate(gpa, io, environ, loop, name, options, done, context);
        const directory = if (self.path) |value| (if (value.len > 0) value else null) else null;
        var environment: std.ArrayList([]const u8) = .empty;
        if (options.activation_token) |token| {
            try environment.append(allocator, try std.fmt.allocPrint(allocator, "XDG_ACTIVATION_TOKEN={s}", .{token}));
            try environment.append(allocator, try std.fmt.allocPrint(allocator, "DESKTOP_STARTUP_ID={s}", .{token}));
        }
        if (self.filename) |filename| try environment.append(allocator, try std.fmt.allocPrint(allocator, "GIO_LAUNCHED_DESKTOP_FILE={s}", .{filename}));
        var remaining = options.uris;
        while (true) {
            try spawnDetached(io, environ, allocator, loop, try self.launchArgsFor(allocator, &remaining), .{
                .directory = directory,
                .environment = environment.items,
            });
            if (remaining.len == 0) break;
        }
        if (done) |callback| Completion.later(gpa, loop, callback, context, true);
    }

    /// The arguments `launch` executes without URIs.
    pub fn launchArgs(self: *const App, allocator: std.mem.Allocator) ![][]u8 {
        var none: []const []const u8 = &.{};
        return self.launchArgsFor(allocator, &none);
    }

    fn launchArgsFor(self: *const App, allocator: std.mem.Allocator, uris: *[]const []const u8) ![][]u8 {
        const args = try self.argvFor(allocator, uris);
        if (!self.terminal) return args;
        // GIO's terminal list does not consistently include Ghostty.
        const wrapped = try allocator.alloc([]u8, args.len + 2);
        wrapped[0] = try allocator.dupe(u8, "ghostty");
        wrapped[1] = try allocator.dupe(u8, "-e");
        @memcpy(wrapped[2..], args);
        return wrapped;
    }
};

pub const LaunchOptions = struct {
    uris: []const []const u8 = &.{},
    /// An xdg-activation token for the started application.
    activation_token: ?[]const u8 = null,
    /// Optional slot filled with the pending D-Bus activation request, if any.
    request: ?*?*@import("desktop-dbus-loop.zig").Request = null,
};

pub const Done = *const fn (?*anyopaque, bool) void;

/// Delivers a launch outcome on the main loop.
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

    fn replied(data: ?*anyopaque, reply: @import("dbus").Reply) void {
        const self: *Completion = @ptrCast(@alignCast(data));
        const done = self.done;
        const context = self.context;
        self.allocator.destroy(self);
        done(context, reply == .ok);
    }

    fn ignored(_: ?*anyopaque, reply: @import("dbus").Reply) void {
        if (reply != .ok) std.log.warn("D-Bus activation failed: {s}", .{reply.failed.text});
    }
};

/// A desktop file ID without ".desktop", when it is a valid D-Bus name.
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

/// org.freedesktop.Application Activate, or Open with URIs, on the
/// application's well-known name, without waiting for the reply.
fn activate(gpa: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, name: []const u8, options: LaunchOptions, done: ?Done, context: ?*anyopaque) !void {
    const dbus = @import("dbus");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const object = try allocator.alloc(u8, name.len + 1);
    object[0] = '/';
    for (name, object[1..]) |byte, *out| out.* = switch (byte) {
        '.' => '/',
        '-' => '_',
        else => byte,
    };
    var entries: std.ArrayList(dbus.Dict([]const u8, dbus.Value).Entry) = .empty;
    if (options.activation_token) |token| {
        try entries.append(allocator, .{ .key = "activation-token", .value = .{ .string = token } });
        try entries.append(allocator, .{ .key = "desktop-startup-id", .value = .{ .string = token } });
    }
    const platform_data: dbus.Dict([]const u8, dbus.Value) = .{ .entries = entries.items };
    const target: dbus.Connection.Call = .{ .destination = name, .path = object, .interface = "org.freedesktop.Application", .member = if (options.uris.len > 0) "Open" else "Activate" };
    var handler: dbus.ReplyHandler = &Completion.ignored;
    var state: ?*anyopaque = null;
    if (done) |callback| {
        const completion = try gpa.create(Completion);
        completion.* = .{ .allocator = gpa, .done = callback, .context = context, .ok = false };
        handler = &Completion.replied;
        state = completion;
    }
    const dbus_loop = @import("desktop-dbus-loop.zig");
    const req = if (options.uris.len > 0)
        dbus_loop.request(gpa, io, environ, loop, .session, target, .{ options.uris, platform_data }, 25000, handler, state)
    else
        dbus_loop.request(gpa, io, environ, loop, .session, target, .{platform_data}, 25000, handler, state);
    if (options.request) |slot| slot.* = req;
}

/// GThemedIcon names drop image suffixes; absolute paths are files.
fn iconName(value: []const u8) []const u8 {
    if (std.fs.path.isAbsolute(value)) return value;
    for ([_][]const u8{ ".png", ".xpm", ".svg", ".svgz" }) |suffix| if (std.mem.endsWith(u8, value, suffix)) {
        return value[0 .. value.len - suffix.len];
    };
    return value;
}

/// The languages to try for localized keys, as g_get_language_names: each
/// locale from $LANGUAGE, $LC_ALL, $LC_MESSAGES or $LANG with its variants
/// from most to least specific, then "C".
pub fn languageNames(environ: *const std.process.Environ.Map, allocator: std.mem.Allocator) ![]const []const u8 {
    var value: []const u8 = "C";
    for ([_][]const u8{ "LANGUAGE", "LC_ALL", "LC_MESSAGES", "LANG" }) |name| if (environ.get(name)) |found| if (found.len > 0) {
        value = found;
        break;
    };
    var names: std.ArrayList([]const u8) = .empty;
    var locales = std.mem.splitScalar(u8, value, ':');
    while (locales.next()) |locale| if (locale.len > 0) try appendVariants(allocator, &names, locale);
    try names.append(allocator, "C");
    return names.toOwnedSlice(allocator);
}

/// language[_territory][.codeset][@modifier], most specific first.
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
        try names.append(allocator, try std.mem.concat(allocator, u8, &.{
            language,
            if (parts & 2 != 0) territory else "",
            if (parts & 1 != 0) codeset else "",
            if (parts & 4 != 0) modifier else "",
        }));
    }
}

/// The parts of GKeyFile the desktop entry specification needs. Values are
/// decoded into the allocator given to `parse`, normally an arena.
pub const KeyFile = struct {
    allocator: std.mem.Allocator,
    first_group: ?[]const u8 = null,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct { group: []const u8, key: []const u8, value: []const u8 };

    pub fn parse(allocator: std.mem.Allocator, data: []const u8) !KeyFile {
        if (!std.unicode.utf8ValidateSlice(data)) return error.InvalidKeyFile;
        var self: KeyFile = .{ .allocator = allocator };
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
            // A later duplicate replaces the earlier value.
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

    /// The value for the first matching language, as g_key_file_get_locale_string.
    pub fn localeString(self: *const KeyFile, group: []const u8, key: []const u8, languages: []const []const u8) ?[]const u8 {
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

    /// A semicolon-separated list; an escaped "\;" stays in its element.
    pub fn list(self: *const KeyFile, group: []const u8, key: []const u8) ?[]const []const u8 {
        const value = self.raw(group, key) orelse return null;
        var items: std.ArrayList([]const u8) = .empty;
        var start: usize = 0;
        var i: usize = 0;
        while (i < value.len) : (i += 1) {
            if (value[i] == '\\' and i + 1 < value.len) {
                i += 1;
                continue;
            }
            if (value[i] != ';') continue;
            items.append(self.allocator, self.unescape(value[start..i]) catch return null) catch return null;
            start = i + 1;
        }
        if (start < value.len) items.append(self.allocator, self.unescape(value[start..]) catch return null) catch return null;
        return items.toOwnedSlice(self.allocator) catch null;
    }

    /// GKeyFile escapes: \s \n \t \r \\ and, inside lists, \;.
    fn unescape(self: *const KeyFile, value: []const u8) ![]const u8 {
        var out = try self.allocator.alloc(u8, value.len);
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
        return out[0..len];
    }
};

/// Splits a command line as g_shell_parse_argv: blanks separate words, single
/// quotes are literal, double quotes allow \ before $ ` " \ and newline, a
/// backslash outside quotes escapes the next byte, and # starts a comment at
/// the beginning of a word. Nothing is expanded.
pub fn shellParse(allocator: std.mem.Allocator, command: []const u8) ![][]u8 {
    var words: std.ArrayList([]u8) = .empty;
    var word: std.ArrayList(u8) = .empty;
    var in_word = false;
    var i: usize = 0;
    while (i < command.len) : (i += 1) {
        const byte = command[i];
        switch (byte) {
            ' ', '\t', '\n' => {
                if (in_word) {
                    try words.append(allocator, try word.toOwnedSlice(allocator));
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
                // A backslash-newline pair joins lines.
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
    if (in_word) try words.append(allocator, try word.toOwnedSlice(allocator));
    if (words.items.len == 0) return error.EmptyCommand;
    return words.toOwnedSlice(allocator);
}

/// Appends `value` single-quoted for a shell, as g_shell_quote.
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

/// Starts `args` in its own process group. When `loop` is given, a non-allocating
/// timer reaps the child once it exits so long-running sessions leave no zombies.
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
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const words = try shellParse(allocator, "env 'a b' \"c \\\"d\\\" \\x\" e\\ f #comment\n g");
    const expected = [_][]const u8{ "env", "a b", "c \"d\" \\x", "e f", "g" };
    try std.testing.expectEqual(expected.len, words.len);
    for (expected, words) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expectError(error.InvalidCommand, shellParse(allocator, "'unterminated"));
    try std.testing.expectError(error.EmptyCommand, shellParse(allocator, "  # only a comment"));
    var quoted: std.ArrayList(u8) = .empty;
    try shellQuote(allocator, &quoted, "it's");
    try std.testing.expectEqualStrings("'it'\\''s'", quoted.items);
}

test "detached programs report exec failures" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const allocator = std.testing.allocator;
    try spawnDetached(std.testing.io, environ, allocator, null, &.{ "true", "argument" }, .{});
    try std.testing.expectError(error.FileNotFound, spawnDetached(std.testing.io, environ, allocator, null, &.{"/nonexistent/desktop-process-test"}, .{}));
    try std.testing.expectError(error.FileNotFound, spawnDetached(std.testing.io, environ, allocator, null, &.{"desktop-process-test-missing-program"}, .{}));
    try std.testing.expectError(error.FileNotFound, spawnDetached(std.testing.io, environ, allocator, null, &.{"true"}, .{ .directory = "/nonexistent/directory" }));
}

/// The directories searched for desktop files, highest priority first.
fn applicationDirectories(environ: *const std.process.Environ.Map, allocator: std.mem.Allocator, dirs: *const paths.Dirs) ![]const []const u8 {
    var directories: std.ArrayList([]const u8) = .empty;
    try directories.append(allocator, try std.fmt.allocPrint(allocator, "{s}/applications", .{dirs.data}));
    const system = environ.get("XDG_DATA_DIRS") orelse "";
    var system_dirs = std.mem.splitScalar(u8, if (system.len > 0) system else "/usr/local/share/:/usr/share/", ':');
    while (system_dirs.next()) |dir| if (dir.len > 0) {
        try directories.append(allocator, try std.fmt.allocPrint(allocator, "{s}/applications", .{std.mem.trimEnd(u8, dir, "/")}));
    };
    // Nixpkgs patches GIO to also search the Nix profiles, after the XDG directories.
    try directories.append(allocator, "/nix/var/nix/profiles/system/sw/share/applications");
    const state = environ.get("XDG_STATE_HOME") orelse "";
    if (state.len > 0)
        try directories.append(allocator, try std.fmt.allocPrint(allocator, "{s}/nix/profiles/profile/share/applications", .{state}))
    else
        try directories.append(allocator, try std.fmt.allocPrint(allocator, "{s}/.local/state/nix/profiles/profile/share/applications", .{dirs.home}));
    try directories.append(allocator, try std.fmt.allocPrint(allocator, "/nix/var/nix/profiles/per-user/{s}/profile/share/applications", .{dirs.user_name}));
    try directories.append(allocator, try std.fmt.allocPrint(allocator, "/etc/profiles/per-user/{s}/share/applications", .{dirs.user_name}));
    return directories.toOwnedSlice(allocator);
}

/// Every application, each ID once from the highest-priority directory; a
/// Hidden entry hides that ID entirely. The caller unrefs each application.
pub fn all(gpa: std.mem.Allocator, resources: *Resources) ![]*App {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var apps: std.ArrayList(*App) = .empty;
    errdefer {
        for (apps.items) |app| app.unref();
        apps.deinit(gpa);
    }
    for (try applicationDirectories(resources.environ, allocator, resources.dirs())) |directory| try collect(gpa, allocator, resources.io, resources.environ, directory, "", &seen, &apps);
    return apps.toOwnedSlice(gpa);
}

fn collect(gpa: std.mem.Allocator, allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, directory: []const u8, prefix: []const u8, seen: *std.StringHashMapUnmanaged(void), apps: *std.ArrayList(*App)) !void {
    const entries = paths.list(allocator, io, directory) catch return;
    for (entries) |entry| {
        const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ directory, entry.name });
        const kind = if (entry.resolved) entry.kind else paths.kind(io, full);
        if (kind == .directory) {
            try collect(gpa, allocator, io, environ, full, try std.fmt.allocPrint(allocator, "{s}{s}-", .{ prefix, entry.name }), seen, apps);
            continue;
        }
        if (kind != .file or !std.mem.endsWith(u8, entry.name, ".desktop")) continue;
        const id = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, entry.name });
        if (seen.contains(id)) continue;
        try seen.put(allocator, id, {});
        const data = paths.readFile(allocator, io, full, 1 << 20) catch continue;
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

/// The application with a desktop file ID such as "org.gnome.Nautilus.desktop".
pub fn lookup(environ: *const std.process.Environ.Map, gpa: std.mem.Allocator, resources: *Resources, id: []const u8) ?*App {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    if (!std.mem.endsWith(u8, id, ".desktop") or std.mem.indexOfScalar(u8, id, '/') != null) return null;
    const io = resources.io;
    const directories = applicationDirectories(environ, allocator, resources.dirs()) catch return null;
    for (directories) |directory| {
        // "a-b-c.desktop" may be a-b-c.desktop, a/b-c.desktop, a-b/c.desktop or a/b/c.desktop.
        const dashes = std.mem.count(u8, id, "-");
        if (dashes > 12) continue;
        var choice: u32 = 0;
        while (choice < @as(u32, 1) << @intCast(dashes)) : (choice += 1) {
            const relative = allocator.dupe(u8, id) catch return null;
            var bit: u5 = 0;
            for (relative) |*byte| if (byte.* == '-') {
                if (choice & (@as(u32, 1) << bit) != 0) byte.* = '/';
                bit += 1;
            };
            const full = std.fmt.allocPrint(allocator, "{s}/{s}", .{ directory, relative }) catch return null;
            if (paths.kind(io, full) != .file) continue;
            const data = paths.readFile(allocator, io, full, 1 << 20) catch continue;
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

/// A directory GIO consults for associations: its mimeapps.list files and,
/// for application directories, the mimeinfo.cache update-desktop-database
/// writes there.
const AssociationDir = struct {
    lists: []const KeyFile,
    applications: ?[]const u8,
    cache: ?KeyFile = null,
};

/// Configuration directories, then application directories, highest priority
/// first; each reads the lists for the current desktops, then mimeapps.list.
fn associationDirs(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, dirs: *const paths.Dirs) ![]const AssociationDir {
    var desktops: std.ArrayList([]const u8) = .empty;
    var current = std.mem.splitScalar(u8, environ.get("XDG_CURRENT_DESKTOP") orelse "", ':');
    while (current.next()) |desktop| if (desktop.len > 0) try desktops.append(allocator, try std.ascii.allocLowerString(allocator, desktop));
    var bases: std.ArrayList(struct { path: []const u8, applications: bool }) = .empty;
    try bases.append(allocator, .{ .path = dirs.config, .applications = false });
    const config = environ.get("XDG_CONFIG_DIRS") orelse "";
    var config_dirs = std.mem.splitScalar(u8, if (config.len > 0) config else "/etc/xdg", ':');
    while (config_dirs.next()) |dir| if (dir.len > 0) try bases.append(allocator, .{ .path = std.mem.trimEnd(u8, dir, "/"), .applications = false });
    for (try applicationDirectories(environ, allocator, dirs)) |dir| try bases.append(allocator, .{ .path = dir, .applications = true });
    var result: std.ArrayList(AssociationDir) = .empty;
    for (bases.items) |base| {
        var lists: std.ArrayList(KeyFile) = .empty;
        for (desktops.items) |desktop| if (readKeyFile(allocator, io, try std.fmt.allocPrint(allocator, "{s}/{s}-mimeapps.list", .{ base.path, desktop }))) |file| try lists.append(allocator, file);
        if (readKeyFile(allocator, io, try std.fmt.allocPrint(allocator, "{s}/mimeapps.list", .{base.path}))) |file| try lists.append(allocator, file);
        try result.append(allocator, .{
            .lists = lists.items,
            .applications = if (base.applications) base.path else null,
            .cache = if (base.applications) readKeyFile(allocator, io, try std.fmt.allocPrint(allocator, "{s}/mimeinfo.cache", .{base.path})) else null,
        });
    }
    return result.toOwnedSlice(allocator);
}

fn readKeyFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?KeyFile {
    const data = paths.readFile(allocator, io, path, 4 << 20) catch return null;
    return KeyFile.parse(allocator, data) catch null;
}

/// The IDs a group gives for `mime`, with keys unaliased as GIO does.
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

/// Whether an application directory before `dir` provides `id`, hiding it here.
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

/// Whether the application's desktop file was found under `directory`.
fn inDirectory(app: *const App, directory: []const u8) bool {
    const filename = app.filename orelse return false;
    return std.mem.startsWith(u8, filename, directory) and filename.len > directory.len and filename[directory.len] == '/';
}

/// Whether the application's MimeType key lists `mime`, compared unaliased.
fn declares(app: *const App, mime: []const u8, db: ?*const @import("desktop-mime.zig").Database) bool {
    for (app.mime_types) |value| {
        const declared = if (db) |database| database.unalias(value) else value;
        if (std.mem.eql(u8, declared, mime)) return true;
    }
    return false;
}

/// The application GIO's g_app_info_get_default_for_type picks: for the type
/// and then each ancestor, the defaults from every mimeapps.list, then added
/// associations and each directory's mimeinfo.cache, skipping removed ones.
pub fn defaultFor(gpa: std.mem.Allocator, resources: *Resources, content_type: []const u8, must_support_uris: bool) ?*App {
    const apps = allFor(gpa, resources, content_type) catch return null;
    defer {
        for (apps) |app| app.unref();
        gpa.free(apps);
    }
    for (apps) |app| if (!must_support_uris or app.supportsUris()) return app.ref();
    return null;
}

/// Every application for a type, best first, as g_app_info_get_all_for_type:
/// for the type and then each ancestor, the defaults from every mimeapps.list,
/// then added associations and each directory's mimeinfo.cache, skipping
/// removed ones. The caller unrefs each application and frees the slice.
pub fn allFor(gpa: std.mem.Allocator, resources: *Resources, content_type: []const u8) ![]*App {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const db = resources.mimeDatabase();
    const types: []const []const u8 = if (db) |value| try value.ancestry(allocator, content_type) else &.{content_type};
    const dirs = try associationDirs(allocator, resources.io, resources.environ, resources.dirs());
    const apps = try all(gpa, resources);
    defer {
        for (apps) |app| app.unref();
        gpa.free(apps);
    }
    var blocklist: std.ArrayList([]const u8) = .empty;
    var results: std.ArrayList([]const u8) = .empty;
    for (types) |mime| {
        for (dirs) |dir| for (dir.lists) |*file| {
            for (associated(file, "Default Applications", mime, db)) |id| if (!contains(results.items, id)) try results.append(allocator, id);
        };
        for (dirs, 0..) |dir, index| {
            for (dir.lists) |*file| {
                for (associated(file, "Added Associations", mime, db)) |id| {
                    if (!masked(dirs, index, apps, id) and !contains(blocklist.items, id) and !contains(results.items, id)) try results.append(allocator, id);
                }
                for (associated(file, "Removed Associations", mime, db)) |id| {
                    if (!masked(dirs, index, apps, id) and !contains(blocklist.items, id) and !contains(results.items, id)) try blocklist.append(allocator, id);
                }
            }
            if (dir.cache) |*cache| {
                for (associated(cache, "MIME Cache", mime, db)) |id| {
                    if (!masked(dirs, index, apps, id) and !contains(blocklist.items, id) and !contains(results.items, id)) try results.append(allocator, id);
                }
            } else if (dir.applications) |directory| {
                // Without a mimeinfo.cache, as in a Nix user profile, GIO reads
                // the MimeType of each desktop file the directory provides.
                for (apps) |app| {
                    if (!inDirectory(app, directory) or !declares(app, mime, db)) continue;
                    if (!contains(blocklist.items, app.id) and !contains(results.items, app.id)) try results.append(allocator, app.id);
                }
            }
        }
    }
    var found: std.ArrayList(*App) = .empty;
    errdefer {
        for (found.items) |app| app.unref();
        found.deinit(gpa);
    }
    for (results.items) |id| for (apps) |app| if (std.mem.eql(u8, app.id, id)) {
        try found.append(gpa, app.ref());
        break;
    };
    return found.toOwnedSlice(gpa);
}

/// The handler for "x-scheme-handler/<scheme>".
pub fn defaultForScheme(gpa: std.mem.Allocator, resources: *Resources, scheme: []const u8) ?*App {
    const prefix = "x-scheme-handler/";
    const mime = std.fmt.allocPrint(gpa, prefix ++ "{s}", .{scheme}) catch return null;
    defer gpa.free(mime);
    for (mime[prefix.len..]) |*byte| byte.* = std.ascii.toLower(byte.*);
    return defaultFor(gpa, resources, mime, false);
}

/// A URI's scheme as RFC 3986 defines it, or null.
pub fn uriScheme(uri: []const u8) ?[]const u8 {
    if (uri.len == 0 or !std.ascii.isAlphabetic(uri[0])) return null;
    for (uri, 0..) |byte, i| {
        if (byte == ':') return if (i > 0) uri[0..i] else null;
        if (!(std.ascii.isAlphanumeric(byte) or byte == '+' or byte == '-' or byte == '.')) return null;
    }
    return null;
}

/// Opens a URI with its default handler, as g_app_info_launch_default_for_uri:
/// the scheme's handler, or for a local file the handler of its content type.
pub fn launchDefaultForUri(environ: *const std.process.Environ.Map, gpa: std.mem.Allocator, resources: *Resources, loop: *mainloop.MainLoop, uri: []const u8, options: LaunchOptions, done: ?Done, context: ?*anyopaque) !void {
    const io = resources.io;
    const scheme = uriScheme(uri) orelse return error.InvalidUri;
    const app = defaultForScheme(gpa, resources, scheme) orelse blk: {
        if (!std.ascii.eqlIgnoreCase(scheme, "file")) return error.NoHandler;
        const path = paths.pathFromUri(gpa, uri) orelse return error.InvalidUri;
        defer gpa.free(path);
        const db = resources.mimeDatabase() orelse return error.NoHandler;
        break :blk defaultFor(gpa, resources, db.forFile(io, path), false) orelse return error.NoHandler;
    };
    defer app.unref();
    var launch_options = options;
    const list = [_][]const u8{uri};
    launch_options.uris = &list;
    try app.launch(gpa, io, environ, loop, launch_options, done, context);
}

test "key files and locales" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const file = try KeyFile.parse(allocator,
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
    try std.testing.expectEqualStrings("Files Again", file.string("Desktop Entry", "Name").?);
    try std.testing.expectEqualStrings("a b\\c\nd", file.string("Desktop Entry", "Comment").?);
    try std.testing.expect(file.boolean("Desktop Entry", "Terminal"));
    const show = file.list("Desktop Entry", "OnlyShowIn").?;
    try std.testing.expectEqual(@as(usize, 2), show.len);
    try std.testing.expectEqualStrings("KDE;x", show[1]);
    var languages: std.ArrayList([]const u8) = .empty;
    try appendVariants(allocator, &languages, "de_DE.UTF-8@euro");
    try std.testing.expectEqualStrings("de_DE.UTF-8@euro", languages.items[0]);
    try std.testing.expectEqualStrings("de_DE@euro", languages.items[1]);
    try std.testing.expectEqualStrings("de", languages.items[languages.items.len - 1]);
    try std.testing.expectEqualStrings("Dateien (Euro)", file.localeString("Desktop Entry", "Name", languages.items).?);
    try std.testing.expectError(error.InvalidKeyFile, KeyFile.parse(allocator, "[Desktop Entry]\nno equals\n"));
}

test "Exec field codes expand like GIO" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    const app = (try App.parse(std.testing.allocator, std.testing.io, environ,
        \\[Desktop Entry]
        \\Type=Application
        \\Name=It's Mine
        \\Icon=mine.png
        \\Exec=sh -c "echo %%" %F %u %i %c %k --flag=%d
    , "mine.desktop", "/tmp/mine dir/mine.desktop")).?;
    defer app.unref();
    try std.testing.expectEqualStrings("mine", app.icon.?);
    try std.testing.expectEqualStrings("mine.png", app.icon_value.?);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const args = try app.argv(arena.allocator());
    const expected = [_][]const u8{ "sh", "-c", "echo %", "--icon", "mine", "It's Mine", "/tmp/mine dir/mine.desktop", "--flag=" };
    try std.testing.expectEqual(expected.len, args.len);
    for (expected, args) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "URIs expand into field codes like GIO" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const cases = [_]struct { exec: []const u8, uris: []const []const u8, expected: []const []const []const u8 }{
        .{ .exec = "viewer %f", .uris = &.{ "file:///tmp/a%20b", "file:///tmp/c" }, .expected = &.{ &.{ "viewer", "/tmp/a b" }, &.{ "viewer", "/tmp/c" } } },
        .{ .exec = "viewer %F", .uris = &.{ "file:///tmp/a", "https://x/y", "file:///tmp/c" }, .expected = &.{&.{ "viewer", "/tmp/a", "/tmp/c" }} },
        .{ .exec = "browser %u", .uris = &.{"https://example.com/?q=1&r=2"}, .expected = &.{&.{ "browser", "https://example.com/?q=1&r=2" }} },
        .{ .exec = "browser --new %U", .uris = &.{ "https://a", "mailto:b" }, .expected = &.{&.{ "browser", "--new", "https://a", "mailto:b" }} },
        .{ .exec = "plain", .uris = &.{"file:///tmp/x"}, .expected = &.{&.{ "plain", "/tmp/x" }} },
    };
    for (cases) |case| {
        // The programs need not exist, so the command line is used directly.
        const app = try App.fromCommandLine(std.testing.allocator, case.exec, "Case");
        defer app.unref();
        var remaining = case.uris;
        for (case.expected) |expected| {
            const args = try app.argvFor(allocator, &remaining);
            try std.testing.expectEqual(expected.len, args.len);
            for (expected, args) |want, got| try std.testing.expectEqualStrings(want, got);
        }
        try std.testing.expectEqual(@as(usize, 0), remaining.len);
    }
    try std.testing.expectEqualStrings("https", uriScheme("https://x").?);
    try std.testing.expect(uriScheme("/tmp/x") == null);
    try std.testing.expect(uriScheme("1abc:x") == null);
}
