//! Generate typed Zig Wayland client bindings for desktop-wire.zig from protocol XML.
//!
//! Each interface becomes a struct holding a `wire.Proxy` with one method per
//! request, an `Event` union in opcode order and `listen` for typed handlers.
//! With `--server`, emit typed bindings for the native server runtime, desktop-wire-server.zig.
const std = @import("std");
const xml_scan = @import("xml");

const Arg = struct {
    name: []const u8,
    kind: []const u8,
    interface: ?[]const u8 = null,
    allow_null: bool = false,
};

const Message = struct {
    name: []const u8,
    since: []const u8 = "1",
    destructor: bool = false,
    args: []const Arg = &.{},
};

const EnumEntry = struct {
    name: []const u8,
    value: []const u8,
};

const Enum = struct {
    name: []const u8,
    entries: []const EnumEntry = &.{},
};

const Interface = struct {
    name: []const u8,
    version: []const u8,
    requests: []const Message = &.{},
    events: []const Message = &.{},
    enums: []const Enum = &.{},
};

const keywords = [_][]const u8{
    "error",    "type",        "fn",          "const",          "var",      "return",    "align",
    "and",      "or",          "struct",      "enum",           "union",    "test",      "export",
    "extern",   "async",       "await",       "resume",         "suspend",  "break",     "continue",
    "defer",    "if",          "else",        "for",            "while",    "switch",    "true",
    "false",    "null",        "undefined",   "pub",            "try",      "catch",     "orelse",
    "inline",   "comptime",    "opaque",      "packed",         "noalias",  "anytype",   "anyframe",
    "callconv", "linksection", "threadlocal", "usingnamespace", "volatile", "allowzero", "asm",
    "errdefer", "unreachable", "nosuspend",
};

/// Formats `name` followed by `suffix` as a Zig identifier, quoting it when needed.
const Ident = struct {
    name: []const u8,
    suffix: []const u8 = "",

    fn quoted(self: Ident) bool {
        const first = if (self.name.len > 0) self.name[0] else if (self.suffix.len > 0) self.suffix[0] else return true;
        if (!(std.ascii.isAlphabetic(first) or first == '_')) return true;
        for (keywords) |kw| {
            if (kw.len == self.name.len + self.suffix.len and std.mem.startsWith(u8, kw, self.name) and std.mem.endsWith(u8, kw, self.suffix)) return true;
        }
        return false;
    }

    pub fn format(self: Ident, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.quoted()) return w.print("@\"{s}{s}\"", .{ self.name, self.suffix });
        return w.print("{s}{s}", .{ self.name, self.suffix });
    }
};

fn ident(name: []const u8) Ident {
    return .{ .name = name };
}

/// Formats a snake_case name as CamelCase.
const Camel = struct {
    name: []const u8,

    pub fn format(self: Camel, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var parts = std.mem.splitScalar(u8, self.name, '_');
        while (parts.next()) |part| {
            if (part.len == 0) continue;
            try w.writeByte(std.ascii.toUpper(part[0]));
            try w.writeAll(part[1..]);
        }
    }

    fn eql(self: Camel, other: []const u8) bool {
        var pos: usize = 0;
        var parts = std.mem.splitScalar(u8, self.name, '_');
        while (parts.next()) |part| {
            if (part.len == 0) continue;
            if (pos + part.len > other.len or other[pos] != std.ascii.toUpper(part[0]) or !std.mem.eql(u8, other[pos + 1 .. pos + part.len], part[1..])) return false;
            pos += part.len;
        }
        return pos == other.len;
    }
};

fn camel(name: []const u8) Camel {
    return .{ .name = name };
}

/// A Zig type name, optionally wrapped in `?`.
const TypeName = struct {
    name: []const u8,
    optional: bool = false,

    pub fn format(self: TypeName, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.optional) try w.writeByte('?');
        try w.writeAll(self.name);
    }
};

/// `&Target.interface` for a generated interface, `null` otherwise.
const NewInterface = struct {
    target: ?[]const u8,

    pub fn format(self: NewInterface, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.target) |target| return w.print("&{s}.interface", .{target});
        try w.writeAll("null");
    }
};

fn kindChar(kind: []const u8) !u8 {
    if (std.mem.eql(u8, kind, "int")) return 'i';
    if (std.mem.eql(u8, kind, "uint")) return 'u';
    if (std.mem.eql(u8, kind, "fixed")) return 'f';
    if (std.mem.eql(u8, kind, "string")) return 's';
    if (std.mem.eql(u8, kind, "object")) return 'o';
    if (std.mem.eql(u8, kind, "new_id")) return 'n';
    if (std.mem.eql(u8, kind, "array")) return 'a';
    if (std.mem.eql(u8, kind, "fd")) return 'h';
    return error.UnknownArgType;
}

fn emitSignature(gpa: std.mem.Allocator, out: *std.ArrayList(u8), message: Message) !void {
    for (message.args) |arg| {
        if (std.mem.eql(u8, arg.kind, "new_id") and arg.interface == null) {
            try out.appendSlice(gpa, "sun");
            continue;
        }
        if (arg.allow_null) try out.append(gpa, '?');
        try out.append(gpa, try kindChar(arg.kind));
    }
}

/// `untyped` names the object type for interfaces outside the generated set.
fn argType(arg: Arg, known: *const std.StringHashMapUnmanaged(void), untyped: []const u8) !TypeName {
    if (std.mem.eql(u8, arg.kind, "int")) return .{ .name = "i32" };
    if (std.mem.eql(u8, arg.kind, "uint")) return .{ .name = "u32" };
    if (std.mem.eql(u8, arg.kind, "fixed")) return .{ .name = "f64" };
    if (std.mem.eql(u8, arg.kind, "string")) return .{ .name = "[]const u8", .optional = arg.allow_null };
    if (std.mem.eql(u8, arg.kind, "array")) return .{ .name = "[]const u8" };
    if (std.mem.eql(u8, arg.kind, "fd")) return .{ .name = "wire.Fd" };
    if (std.mem.eql(u8, arg.kind, "object") or std.mem.eql(u8, arg.kind, "new_id")) {
        const base = if (arg.interface) |target| (if (known.contains(target)) target else untyped) else untyped;
        return .{ .name = base, .optional = arg.allow_null };
    }
    return error.UnknownArgType;
}

fn requestType(arg: Arg, known: *const std.StringHashMapUnmanaged(void)) !TypeName {
    if (std.mem.eql(u8, arg.kind, "string")) return .{ .name = "[]const u8", .optional = arg.allow_null };
    if (std.mem.eql(u8, arg.kind, "array")) return .{ .name = "[]const u8" };
    if (std.mem.eql(u8, arg.kind, "fd")) return .{ .name = "i32" };
    return argType(arg, known, "wire.Proxy");
}

fn emitMessages(gpa: std.mem.Allocator, out: *std.ArrayList(u8), list: []const Message, known: *const std.StringHashMapUnmanaged(void)) !void {
    for (list, 0..) |message, idx| {
        if (idx > 0) try out.appendSlice(gpa, ", ");
        var new_id: ?[]const u8 = null;
        for (message.args) |arg| {
            if (std.mem.eql(u8, arg.kind, "new_id")) {
                if (arg.interface) |target| if (known.contains(target)) {
                    new_id = target;
                };
            }
        }
        try out.print(gpa, ".{{ .name = \"{s}\", .signature = \"", .{message.name});
        try emitSignature(gpa, out, message);
        try out.print(gpa, "\", .since = {s}, .destructor = {s}", .{ message.since, if (message.destructor) "true" else "false" });
        if (new_id) |target| {
            try out.print(gpa, ", .new_id = struct {{ fn get() *const wire.Interface {{ return &{s}.interface; }} }}.get", .{target});
        }
        try out.appendSlice(gpa, " }");
    }
}

fn freeMessages(gpa: std.mem.Allocator, messages: []const Message) void {
    for (messages) |message| gpa.free(message.args);
    gpa.free(messages);
}

fn freeEnums(gpa: std.mem.Allocator, enums: []const Enum) void {
    for (enums) |e| gpa.free(e.entries);
    gpa.free(enums);
}

fn freeInterface(gpa: std.mem.Allocator, iface: Interface) void {
    freeMessages(gpa, iface.requests);
    freeMessages(gpa, iface.events);
    freeEnums(gpa, iface.enums);
}

/// Appends the interfaces in `xml`; their names and values borrow from `xml`.
fn parseXml(gpa: std.mem.Allocator, xml: []const u8, interfaces: *std.ArrayList(Interface)) !void {
    var current_iface: ?Interface = null;
    var requests: std.ArrayList(Message) = .empty;
    defer requests.deinit(gpa);
    errdefer for (requests.items) |message| gpa.free(message.args);
    var events: std.ArrayList(Message) = .empty;
    defer events.deinit(gpa);
    errdefer for (events.items) |message| gpa.free(message.args);
    var enums: std.ArrayList(Enum) = .empty;
    defer enums.deinit(gpa);
    errdefer for (enums.items) |e| gpa.free(e.entries);
    var current_msg: ?Message = null;
    var current_msg_is_event = false;
    var args: std.ArrayList(Arg) = .empty;
    defer args.deinit(gpa);
    var current_enum: ?Enum = null;
    var entries: std.ArrayList(EnumEntry) = .empty;
    defer entries.deinit(gpa);

    var scanner: xml_scan.Scanner = .{ .xml = xml };
    while (try scanner.next()) |tag| {
        if (std.mem.eql(u8, tag.name, "interface")) {
            if (tag.closing) {
                var iface = current_iface orelse return error.InvalidXml;
                try interfaces.ensureUnusedCapacity(gpa, 1);
                iface.requests = try requests.toOwnedSlice(gpa);
                errdefer freeMessages(gpa, iface.requests);
                iface.events = try events.toOwnedSlice(gpa);
                errdefer freeMessages(gpa, iface.events);
                iface.enums = try enums.toOwnedSlice(gpa);
                interfaces.appendAssumeCapacity(iface);
                current_iface = null;
            } else if (!tag.self_closing) {
                current_iface = .{
                    .name = tag.attribute("name") orelse return error.InvalidXml,
                    .version = tag.attribute("version") orelse return error.InvalidXml,
                };
            }
        } else if (current_iface != null and (std.mem.eql(u8, tag.name, "request") or std.mem.eql(u8, tag.name, "event"))) {
            if (!tag.closing) {
                current_msg_is_event = std.mem.eql(u8, tag.name, "event");
                current_msg = .{
                    .name = tag.attribute("name") orelse return error.InvalidXml,
                    .since = tag.attribute("since") orelse "1",
                    .destructor = if (tag.attribute("type")) |t| std.mem.eql(u8, t, "destructor") else false,
                };
                args.clearRetainingCapacity();
            }
            if (tag.closing or tag.self_closing) {
                var msg = current_msg orelse return error.InvalidXml;
                msg.args = try args.toOwnedSlice(gpa);
                errdefer gpa.free(msg.args);
                if (current_msg_is_event) try events.append(gpa, msg) else try requests.append(gpa, msg);
                current_msg = null;
            }
        } else if (current_msg != null and std.mem.eql(u8, tag.name, "arg") and !tag.closing) {
            try args.append(gpa, .{
                .name = tag.attribute("name") orelse return error.InvalidXml,
                .kind = tag.attribute("type") orelse return error.InvalidXml,
                .interface = tag.attribute("interface"),
                .allow_null = if (tag.attribute("allow-null")) |v| std.mem.eql(u8, v, "true") else false,
            });
        } else if (current_iface != null and std.mem.eql(u8, tag.name, "enum")) {
            if (!tag.closing) {
                current_enum = .{ .name = tag.attribute("name") orelse return error.InvalidXml };
                entries.clearRetainingCapacity();
            }
            if (tag.closing or tag.self_closing) {
                var e = current_enum orelse return error.InvalidXml;
                e.entries = try entries.toOwnedSlice(gpa);
                errdefer gpa.free(e.entries);
                try enums.append(gpa, e);
                current_enum = null;
            }
        } else if (current_enum != null and std.mem.eql(u8, tag.name, "entry") and !tag.closing) {
            try entries.append(gpa, .{
                .name = tag.attribute("name") orelse return error.InvalidXml,
                .value = tag.attribute("value") orelse return error.InvalidXml,
            });
        }
    }
}

fn emitHeader(gpa: std.mem.Allocator, out: *std.ArrayList(u8), iface: Interface, known: *const std.StringHashMapUnmanaged(void), field: []const u8) !void {
    try out.print(gpa, "pub const {s} = struct {{\n    {s},\n    const Self = @This();\n", .{ iface.name, field });
    try out.print(gpa, "    pub const interface: wire.Interface = .{{ .name = \"{s}\", .version = {s}, .requests = &.{{ ", .{ iface.name, iface.version });
    try emitMessages(gpa, out, iface.requests, known);
    try out.appendSlice(gpa, " }, .events = &.{ ");
    try emitMessages(gpa, out, iface.events, known);
    try out.appendSlice(gpa, " } };\n");
}

fn emitEnums(gpa: std.mem.Allocator, out: *std.ArrayList(u8), iface: Interface) !void {
    for (iface.enums) |e| {
        try out.print(gpa, "    pub const {f} = struct {{\n", .{camel(e.name)});
        for (e.entries) |entry| try out.print(gpa, "        pub const {f}: u32 = {s};\n", .{ ident(entry.name), entry.value });
        try out.appendSlice(gpa, "    };\n");
    }
}

/// Whether a client request argument named `name` would shadow a member of the generated struct.
fn clientTaken(iface: Interface, name: []const u8) bool {
    for ([_][]const u8{ "Self", "Event", "interface", "listen", "version", "destroy", "proxy", "wire" }) |reserved| {
        if (std.mem.eql(u8, name, reserved)) return true;
    }
    for (iface.requests) |req| if (std.mem.eql(u8, name, req.name)) return true;
    for (iface.enums) |e| if (camel(e.name).eql(name)) return true;
    return false;
}

fn emitServer(gpa: std.mem.Allocator, out: *std.ArrayList(u8), interfaces: []const Interface, known: *const std.StringHashMapUnmanaged(void)) !void {
    try out.appendSlice(gpa, "// Generated from protocol XML by tools/wayland-zig.zig --server. Do not edit.\n");
    try out.appendSlice(gpa, "const wire = @import(\"wayland-server-wire\");\n");
    for (interfaces) |iface| {
        try emitHeader(gpa, out, iface, known, "resource: wire.Resource");
        try out.appendSlice(gpa, "    pub const Request = union(enum) {\n");
        for (iface.requests) |req| {
            try out.print(gpa, "        {f}: struct {{ ", .{ident(req.name)});
            var first = true;
            for (req.args) |arg| {
                if (std.mem.eql(u8, arg.kind, "new_id") and arg.interface == null) {
                    try out.print(gpa, "{s}{s}_interface: []const u8, {s}_version: u32, {f}: wire.Resource", .{ if (first) "" else ", ", arg.name, arg.name, ident(arg.name) });
                    first = false;
                    continue;
                }
                try out.print(gpa, "{s}{f}: {f}", .{ if (first) "" else ", ", ident(arg.name), try argType(arg, known, "wire.Resource") });
                first = false;
            }
            try out.appendSlice(gpa, " },\n");
        }
        try out.appendSlice(gpa, "    };\n");
        try emitEnums(gpa, out, iface);
        try out.appendSlice(gpa,
            \\    /// Routes requests to `handler` and destruction (by request, server or disconnect) to `destructor`.
            \\    pub fn setHandler(self: Self, comptime Data: type, context: *Data, comptime handler: ?fn (*Data, Self, Request) void, comptime destructor: ?fn (*Data, Self) void) void {
            \\        self.resource.setHandler(context, if (handler) |h| &wire.Dispatcher(Self, Data, h).dispatch else null, if (destructor) |d| &wire.Finalizer(Self, Data, d).destroy else null);
            \\    }
            \\    pub fn data(self: Self, comptime Data: type) ?*Data {
            \\        return @ptrCast(@alignCast(self.resource.userData()));
            \\    }
            \\    pub fn version(self: Self) u32 {
            \\        return self.resource.version();
            \\    }
            \\    pub fn client(self: Self) *wire.Client {
            \\        return self.resource.client;
            \\    }
            \\    pub fn alive(self: Self) bool {
            \\        return self.resource.alive();
            \\    }
            \\    /// Destroys the object server-side, as wl_resource_destroy.
            \\    pub fn destroyResource(self: Self) void {
            \\        self.resource.destroy();
            \\    }
            \\    pub fn postError(self: Self, code: u32, comptime format: []const u8, args: anytype) void {
            \\        self.resource.postError(code, format, args);
            \\    }
            \\
        );
        for (iface.events, 0..) |event, opcode| {
            var params: std.ArrayList(u8) = .empty;
            defer params.deinit(gpa);
            try params.appendSlice(gpa, "self: Self");
            var values: std.ArrayList(u8) = .empty;
            defer values.deinit(gpa);
            var returns: []const u8 = "void";
            var new_interface: NewInterface = .{ .target = null };
            for (event.args) |arg| {
                if (std.mem.eql(u8, arg.kind, "new_id")) {
                    const target = arg.interface orelse return error.UntypedServerNewId;
                    if (values.items.len > 0) try values.appendSlice(gpa, ", ");
                    try values.appendSlice(gpa, "wire.new_id");
                    returns = if (known.contains(target)) target else "wire.Resource";
                    new_interface = .{ .target = if (known.contains(target)) target else null };
                    continue;
                }
                const shadows = std.mem.eql(u8, arg.name, "self") or std.mem.eql(u8, arg.name, "data") or std.mem.eql(u8, arg.name, "client") or std.mem.eql(u8, arg.name, "version") or std.mem.eql(u8, arg.name, "interface");
                const aname: Ident = .{ .name = arg.name, .suffix = if (shadows) "_value" else "" };
                try params.print(gpa, ", {f}: {f}", .{ aname, try argType(arg, known, "wire.Resource") });
                if (values.items.len > 0) try values.appendSlice(gpa, ", ");
                try values.print(gpa, "{f}", .{aname});
            }
            try out.print(gpa, "    pub fn send{f}({s}) {s} {{\n", .{ camel(event.name), params.items, returns });
            const wrap: [2][]const u8 = if (std.mem.eql(u8, returns, "void"))
                .{ "        _ = ", ";\n" }
            else if (std.mem.eql(u8, returns, "wire.Resource"))
                .{ "        return ", ";\n" }
            else
                .{ "        return .{ .resource = ", " };\n" };
            try out.print(gpa, "{s}self.resource.send({d}, interface.events[{d}], {f}, .{{ {s} }}){s}", .{ wrap[0], opcode, opcode, new_interface, values.items, wrap[1] });
            try out.appendSlice(gpa, "    }\n");
        }
        try out.appendSlice(gpa, "};\n");
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const argv = try init.minimal.args.toSlice(gpa);
    defer gpa.free(argv);
    var args = argv;
    if (args.len < 3) return error.Usage;
    const server_mode = std.mem.eql(u8, args[1], "--server");
    if (server_mode) args = args[1..];
    if (args.len < 3) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    // Parsed interfaces borrow their strings from these buffers.
    var sources: std.ArrayList([]u8) = .empty;
    defer {
        for (sources.items) |source| gpa.free(source);
        sources.deinit(gpa);
    }
    var interfaces: std.ArrayList(Interface) = .empty;
    defer {
        for (interfaces.items) |iface| freeInterface(gpa, iface);
        interfaces.deinit(gpa);
    }
    for (args[2..]) |path| {
        try sources.ensureUnusedCapacity(gpa, 1);
        const xml = try cwd.readFileAlloc(io, path, gpa, .limited(16 << 20));
        sources.appendAssumeCapacity(xml);
        try parseXml(gpa, xml, &interfaces);
    }
    var known: std.StringHashMapUnmanaged(void) = .empty;
    defer known.deinit(gpa);
    for (interfaces.items) |iface| try known.put(gpa, iface.name, {});
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    if (server_mode) {
        try emitServer(gpa, &out, interfaces.items, &known);
        return cwd.writeFile(io, .{ .sub_path = args[1], .data = out.items });
    }

    try out.appendSlice(gpa, "// Generated from protocol XML by tools/wayland-zig.zig. Do not edit.\n");
    try out.appendSlice(gpa, "const wire = @import(\"wayland-wire\");\n");
    for (interfaces.items) |iface| {
        try emitHeader(gpa, &out, iface, &known, "proxy: wire.Proxy");
        try out.appendSlice(gpa, "    pub const Event = union(enum) {\n");
        for (iface.events) |event| {
            try out.print(gpa, "        {f}: struct {{ ", .{ident(event.name)});
            for (event.args, 0..) |arg, idx| {
                if (idx > 0) try out.appendSlice(gpa, ", ");
                try out.print(gpa, "{f}: {f}", .{ ident(arg.name), try argType(arg, &known, "wire.Proxy") });
            }
            try out.appendSlice(gpa, " },\n");
        }
        try out.appendSlice(gpa, "    };\n");
        try emitEnums(gpa, &out, iface);
        try out.appendSlice(gpa, "    pub fn listen(self: Self, comptime Data: type, data: *Data, comptime handler: fn (*Data, Self, Event) void) void {\n");
        try out.appendSlice(gpa, "        self.proxy.listen(Self, Data, data, handler);\n");
        try out.appendSlice(gpa, "    }\n");
        try out.appendSlice(gpa, "    pub fn version(self: Self) u32 {\n");
        try out.appendSlice(gpa, "        return self.proxy.version();\n");
        try out.appendSlice(gpa, "    }\n");
        var has_destroy = false;
        for (iface.requests, 0..) |req, opcode| {
            if (std.mem.eql(u8, req.name, "destroy")) has_destroy = true;
            var params: std.ArrayList(u8) = .empty;
            defer params.deinit(gpa);
            try params.appendSlice(gpa, "self: Self");
            var values: std.ArrayList(u8) = .empty;
            defer values.deinit(gpa);
            var returns: []const u8 = "void";
            var new_interface: NewInterface = .{ .target = null };
            var untyped = false;
            for (req.args) |arg| {
                if (std.mem.eql(u8, arg.kind, "new_id")) {
                    if (arg.interface) |target| {
                        if (values.items.len > 0) try values.appendSlice(gpa, ", ");
                        try values.appendSlice(gpa, "wire.new_id");
                        returns = if (known.contains(target)) target else "wire.Proxy";
                        new_interface = .{ .target = if (known.contains(target)) target else null };
                    } else {
                        untyped = true;
                        try params.appendSlice(gpa, ", comptime T: type, bind_version: u32");
                        if (values.items.len > 0) try values.appendSlice(gpa, ", ");
                        try values.appendSlice(gpa, "T.interface.name, bind_version, wire.new_id");
                        returns = "T";
                        new_interface = .{ .target = "T" };
                    }
                    continue;
                }
                const aname: Ident = .{ .name = arg.name, .suffix = if (clientTaken(iface, arg.name)) "_value" else "" };
                try params.print(gpa, ", {f}: {f}", .{ aname, try requestType(arg, &known) });
                if (values.items.len > 0) try values.appendSlice(gpa, ", ");
                try values.print(gpa, "{f}", .{aname});
            }
            const ver = if (untyped) "bind_version" else "null";
            try out.print(gpa, "    pub fn {f}({s}) {s} {{\n", .{ ident(req.name), params.items, returns });
            const wrap: [2][]const u8 = if (std.mem.eql(u8, returns, "void"))
                .{ "        _ = ", ";\n" }
            else if (std.mem.eql(u8, returns, "wire.Proxy"))
                .{ "        return ", ";\n" }
            else
                .{ "        return .{ .proxy = ", " };\n" };
            try out.print(gpa, "{s}self.proxy.send({d}, interface.requests[{d}], {f}, {s}, .{{ {s} }}){s}", .{ wrap[0], opcode, opcode, new_interface, ver, values.items, wrap[1] });
            try out.appendSlice(gpa, "    }\n");
        }
        if (!has_destroy) {
            try out.appendSlice(gpa, "    /// Forgets the object locally; the protocol has no destructor request.\n");
            try out.appendSlice(gpa, "    pub fn destroy(self: Self) void {\n");
            try out.appendSlice(gpa, "        self.proxy.forget();\n");
            try out.appendSlice(gpa, "    }\n");
        }
        try out.appendSlice(gpa, "};\n");
    }
    try cwd.writeFile(io, .{ .sub_path = args[1], .data = out.items });
}
