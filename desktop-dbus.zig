//! A native D-Bus client: bus addresses, SASL EXTERNAL, marshalling and asynchronous calls.
//!
//! Values are encoded from Zig types chosen at compile time: integers, bool,
//! f64, strings ([]const u8), `ObjectPath`, `Signature`, `Bytes`, slices
//! (arrays), structs and tuples (structures), `Dict` and the dynamic `Value`
//! (variants). The runtime has no GLib dependency; callers drive it from any
//! event loop through `getFd`, `readAndDispatch` and `expire`.
const std = @import("std");
const oom = @import("desktop-loop").oom;
const xml_scan = @import("xml");
const mainloop = @import("desktop-loop");
const linux = std.os.linux;
const cmsg = std.Io.net.cmsg;
const cmsg_align = std.Io.net.cmsg_align;
const max_fds = 64;

pub const Bus = enum { session, system };
pub const ObjectPath = struct { value: []const u8 };
const Signature = struct { value: []const u8 };
pub const Bytes = struct { value: []const u8 };
pub const Fd = struct { value: i32 };

pub fn Dict(comptime K: type, comptime V: type) type {
    return struct {
        entries: []const Entry,
        pub const Entry = struct { key: K, value: V };
        pub const dbus_dict = true;
    };
}

pub const Properties = Dict([]const u8, Value);

pub fn cloneProperties(allocator: std.mem.Allocator, properties: Properties) !Properties {
    const entries = try allocator.alloc(Properties.Entry, properties.entries.len);
    var done: usize = 0;
    errdefer {
        for (entries[0..done]) |entry| {
            allocator.free(entry.key);
            entry.value.deinit(allocator);
        }
        allocator.free(entries);
    }
    for (entries, properties.entries) |*out, entry| {
        const key = try allocator.dupe(u8, entry.key);
        errdefer allocator.free(key);
        out.* = .{ .key = key, .value = try entry.value.clone(allocator) };
        done += 1;
    }
    return .{ .entries = entries };
}

pub fn freeProperties(allocator: std.mem.Allocator, properties: Properties) void {
    for (properties.entries) |entry| {
        allocator.free(entry.key);
        entry.value.deinit(allocator);
    }
    allocator.free(properties.entries);
}

/// Frees what `Message.read`, `Message.values` and property getters allocate:
/// slices, dictionaries and the nodes of `Value` trees. Strings and byte arrays
/// borrow the message bytes and are left alone.
pub fn free(allocator: std.mem.Allocator, value: anytype) void {
    const T = @TypeOf(value);
    if (T == Value) return switch (value) {
        .array => |array| free(allocator, array.items),
        .structure => |fields| free(allocator, fields),
        .dict_entry => |entry| {
            free(allocator, entry[0]);
            free(allocator, entry[1]);
            allocator.destroy(entry);
        },
        .variant => |inner| {
            free(allocator, inner.*);
            allocator.destroy(inner);
        },
        else => {},
    };
    if (T == []const u8 or T == ObjectPath or T == Signature or T == Bytes or T == Fd) return;
    switch (@typeInfo(T)) {
        .pointer => {
            for (value) |item| free(allocator, item);
            allocator.free(value);
        },
        .@"struct" => |info| if (@hasDecl(T, "dbus_dict")) {
            for (value.entries) |entry| {
                free(allocator, entry.key);
                free(allocator, entry.value);
            }
            allocator.free(value.entries);
        } else inline for (info.field_names) |name| free(allocator, @field(value, name)),
        else => {},
    }
}

pub const Value = union(enum) {
    byte: u8,
    boolean: bool,
    int16: i16,
    uint16: u16,
    int32: i32,
    uint32: u32,
    int64: i64,
    uint64: u64,
    double: f64,
    string: []const u8,
    object_path: []const u8,
    signature: []const u8,
    fd: i32,
    bytes: []const u8,
    array: struct { element: []const u8, items: []const Value },
    structure: []const Value,
    dict_entry: *const [2]Value,
    variant: *const Value,

    pub fn signatureInto(self: Value, buffer: []u8) ![]const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        try self.writeSignature(&writer);
        return writer.buffered();
    }
    fn writeSignature(self: Value, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .byte => try writer.writeByte('y'),
            .boolean => try writer.writeByte('b'),
            .int16 => try writer.writeByte('n'),
            .uint16 => try writer.writeByte('q'),
            .int32 => try writer.writeByte('i'),
            .uint32 => try writer.writeByte('u'),
            .int64 => try writer.writeByte('x'),
            .uint64 => try writer.writeByte('t'),
            .double => try writer.writeByte('d'),
            .string => try writer.writeByte('s'),
            .object_path => try writer.writeByte('o'),
            .signature => try writer.writeByte('g'),
            .fd => try writer.writeByte('h'),
            .bytes => try writer.writeAll("ay"),
            .array => |array| {
                try writer.writeByte('a');
                try writer.writeAll(array.element);
            },
            .structure => |fields| {
                try writer.writeByte('(');
                for (fields) |field| try field.writeSignature(writer);
                try writer.writeByte(')');
            },
            .dict_entry => |entry| {
                try writer.writeByte('{');
                try entry[0].writeSignature(writer);
                try entry[1].writeSignature(writer);
                try writer.writeByte('}');
            },
            .variant => try writer.writeByte('v'),
        }
    }

    pub fn clone(self: Value, allocator: std.mem.Allocator) std.mem.Allocator.Error!Value {
        return switch (self) {
            .string => |v| .{ .string = try allocator.dupe(u8, v) },
            .object_path => |v| .{ .object_path = try allocator.dupe(u8, v) },
            .signature => |v| .{ .signature = try allocator.dupe(u8, v) },
            .bytes => |v| .{ .bytes = try allocator.dupe(u8, v) },
            .array => |array| blk: {
                const element = try allocator.dupe(u8, array.element);
                errdefer allocator.free(element);
                break :blk .{ .array = .{ .element = element, .items = try cloneList(allocator, array.items) } };
            },
            .structure => |fields| .{ .structure = try cloneList(allocator, fields) },
            .dict_entry => |entry| blk: {
                const copy = try allocator.create([2]Value);
                errdefer allocator.destroy(copy);
                const key = try entry[0].clone(allocator);
                errdefer key.deinit(allocator);
                copy.* = .{ key, try entry[1].clone(allocator) };
                break :blk .{ .dict_entry = copy };
            },
            .variant => |inner| blk: {
                const copy = try allocator.create(Value);
                errdefer allocator.destroy(copy);
                copy.* = try inner.clone(allocator);
                break :blk .{ .variant = copy };
            },
            else => self,
        };
    }

    fn cloneList(allocator: std.mem.Allocator, values: []const Value) ![]const Value {
        const items = try allocator.alloc(Value, values.len);
        var done: usize = 0;
        errdefer {
            for (items[0..done]) |item| item.deinit(allocator);
            allocator.free(items);
        }
        for (items, values) |*out, item| {
            out.* = try item.clone(allocator);
            done += 1;
        }
        return items;
    }

    pub fn deinit(self: Value, allocator: std.mem.Allocator) void {
        switch (self) {
            .string, .object_path, .signature, .bytes => |v| allocator.free(v),
            .array => |array| {
                for (array.items) |item| item.deinit(allocator);
                allocator.free(array.items);
                allocator.free(array.element);
            },
            .structure => |fields| {
                for (fields) |item| item.deinit(allocator);
                allocator.free(fields);
            },
            .dict_entry => |entry| {
                entry[0].deinit(allocator);
                entry[1].deinit(allocator);
                allocator.destroy(entry);
            },
            .variant => |inner| {
                inner.deinit(allocator);
                allocator.destroy(inner);
            },
            else => {},
        }
    }

    pub fn lookup(self: Value, key: []const u8) ?Value {
        const array = switch (self) {
            .array => |value| value,
            .variant => |inner| return inner.lookup(key),
            else => return null,
        };
        for (array.items) |item| switch (item) {
            .dict_entry => |entry| switch (entry[0]) {
                .string => |name| if (std.mem.eql(u8, name, key)) return switch (entry[1]) {
                    .variant => |inner| inner.*,
                    else => entry[1],
                },
                else => {},
            },
            else => {},
        };
        return null;
    }

    pub fn lookupIndex(self: Value, index: usize) ?Value {
        return switch (self) {
            .variant => |inner| inner.lookupIndex(index),
            .structure => |members| if (index < members.len) members[index] else null,
            else => null,
        };
    }
};

fn isString(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .one => switch (@typeInfo(p.child)) {
                .array => |array| array.child == u8,
                else => false,
            },
            .many, .c => p.child == u8 and p.sentinel() != null,
        },
        else => false,
    };
}

fn signatureOf(comptime T: type) []const u8 {
    return comptime computeSignature(T);
}
fn computeSignature(comptime T: type) []const u8 {
    if (T == bool) return "b";
    if (T == u8) return "y";
    if (T == i16) return "n";
    if (T == u16) return "q";
    if (T == i32) return "i";
    if (T == u32) return "u";
    if (T == i64) return "x";
    if (T == u64) return "t";
    if (T == f64) return "d";
    if (T == ObjectPath) return "o";
    if (T == Signature) return "g";
    if (T == Bytes) return "ay";
    if (T == Fd) return "h";
    if (T == Value) return "v";
    if (isString(T)) return "s";
    switch (@typeInfo(T)) {
        .pointer => |p| if (p.size == .slice) return "a" ++ computeSignature(p.child),
        .@"struct" => |info| {
            if (@hasDecl(T, "dbus_dict")) {
                const entry = @typeInfo(T.Entry).@"struct".field_types;
                return "a{" ++ computeSignature(entry[0]) ++ computeSignature(entry[1]) ++ "}";
            }
            var result: []const u8 = "(";
            for (info.field_types) |field| result = result ++ computeSignature(field);
            return result ++ ")";
        },
        else => {},
    }
    @compileError("no D-Bus signature for " ++ @typeName(T));
}

fn bodySignature(comptime Args: type) []const u8 {
    return comptime blk: {
        var result: []const u8 = "";
        for (@typeInfo(Args).@"struct".field_types) |field| result = result ++ computeSignature(field);
        break :blk result;
    };
}

fn alignment(code: u8) usize {
    return switch (code) {
        'y', 'g', 'v' => 1,
        'n', 'q' => 2,
        'b', 'i', 'u', 's', 'o', 'a', 'h' => 4,
        'x', 't', 'd', '(', '{' => 8,
        else => 1,
    };
}

pub const Writer = struct {
    bytes: std.ArrayList(u8) = .empty,
    allocator: std.mem.Allocator,
    fds: std.ArrayList(i32) = .empty,

    pub fn deinit(self: *Writer) void {
        std.crypto.secureZero(u8, self.bytes.allocatedSlice());
        self.bytes.deinit(self.allocator);
        self.fds.deinit(self.allocator);
    }
    fn pad(self: *Writer, to: usize) !void {
        const target = std.mem.alignForward(usize, self.bytes.items.len, to);
        try self.bytes.appendNTimes(self.allocator, 0, target - self.bytes.items.len);
    }
    fn int(self: *Writer, comptime T: type, value: T) !void {
        try self.pad(@sizeOf(T));
        var raw: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &raw, value, .little);
        try self.bytes.appendSlice(self.allocator, &raw);
    }
    fn string(self: *Writer, value: []const u8) !void {
        if (std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidMessage;
        try self.int(u32, @intCast(value.len));
        try self.bytes.appendSlice(self.allocator, value);
        try self.bytes.append(self.allocator, 0);
    }
    fn signature(self: *Writer, value: []const u8) !void {
        if (value.len > 255) return error.InvalidMessage;
        try self.bytes.append(self.allocator, @intCast(value.len));
        try self.bytes.appendSlice(self.allocator, value);
        try self.bytes.append(self.allocator, 0);
    }
    fn array(self: *Writer, element_align: usize, context: anytype, comptime body: fn (@TypeOf(context), *Writer) anyerror!void) !void {
        try self.pad(4);
        const length_at = self.bytes.items.len;
        try self.int(u32, 0);
        try self.pad(element_align);
        const start = self.bytes.items.len;
        try body(context, self);
        const length = self.bytes.items.len - start;
        if (length > 64 * 1024 * 1024) return error.InvalidMessage;
        std.mem.writeInt(u32, self.bytes.items[length_at..][0..4], @intCast(length), .little);
    }

    pub fn put(self: *Writer, value: anytype) anyerror!void {
        const T = @TypeOf(value);
        if (T == bool) return self.int(u32, @intFromBool(value));
        if (T == u8) return self.bytes.append(self.allocator, value);
        if (T == i16 or T == u16 or T == i32 or T == u32 or T == i64 or T == u64) return self.int(T, value);
        if (T == f64) return self.int(u64, @bitCast(value));
        if (T == ObjectPath) {
            if (!isObjectPath(value.value)) return error.InvalidMessage;
            return self.string(value.value);
        }
        if (T == Signature) return self.signature(value.value);
        if (T == Fd) {
            try self.int(u32, @intCast(self.fds.items.len));
            return self.fds.append(self.allocator, value.value);
        }
        if (T == Value) return self.putValue(.{ .variant = &value });
        if (T == Bytes) return self.array(1, value.value, struct {
            fn body(bytes: []const u8, w: *Writer) anyerror!void {
                try w.bytes.appendSlice(w.allocator, bytes);
            }
        }.body);
        if (comptime isString(T)) return self.string(switch (@typeInfo(T).pointer.size) {
            .slice, .one => value,
            .many, .c => std.mem.span(value),
        });
        switch (@typeInfo(T)) {
            .pointer => |p| if (p.size == .slice) return self.array(alignment(signatureOf(p.child)[0]), value, struct {
                fn body(items: T, w: *Writer) anyerror!void {
                    for (items) |item| try w.put(item);
                }
            }.body),
            .@"struct" => |info| {
                if (@hasDecl(T, "dbus_dict")) return self.array(8, value.entries, struct {
                    fn body(entries: []const T.Entry, w: *Writer) anyerror!void {
                        for (entries) |entry| {
                            try w.pad(8);
                            try w.put(entry.key);
                            try w.put(entry.value);
                        }
                    }
                }.body);
                try self.pad(8);
                inline for (info.field_names) |name| try self.put(@field(value, name));
                return;
            },
            else => {},
        }
        @compileError("cannot encode " ++ @typeName(T));
    }
    fn putValue(self: *Writer, value: Value) anyerror!void {
        switch (value) {
            .byte => |v| try self.put(v),
            .boolean => |v| try self.put(v),
            .int16 => |v| try self.put(v),
            .uint16 => |v| try self.put(v),
            .int32 => |v| try self.put(v),
            .uint32 => |v| try self.put(v),
            .int64 => |v| try self.put(v),
            .uint64 => |v| try self.put(v),
            .double => |v| try self.put(v),
            .string => |v| try self.string(v),
            .object_path => |v| try self.put(ObjectPath{ .value = v }),
            .signature => |v| try self.signature(v),
            .fd => |v| try self.put(Fd{ .value = v }),
            .bytes => |v| try self.put(Bytes{ .value = v }),
            .array => |list| try self.array(alignment(if (list.element.len > 0) list.element[0] else 'y'), list.items, struct {
                fn body(items: []const Value, w: *Writer) anyerror!void {
                    for (items) |item| try w.putValue(item);
                }
            }.body),
            .structure => |fields| {
                try self.pad(8);
                for (fields) |field| try self.putValue(field);
            },
            .dict_entry => |entry| {
                try self.pad(8);
                try self.putValue(entry[0]);
                try self.putValue(entry[1]);
            },
            .variant => |inner| {
                var buffer: [256]u8 = undefined;
                try self.signature(try inner.signatureInto(&buffer));
                try self.putValue(inner.*);
            },
        }
    }
};

pub const Reader = struct {
    bytes: []const u8,
    position: usize = 0,
    allocator: std.mem.Allocator,
    fds: []const i32 = &.{},
    depth: u32 = 0,

    fn skipPadding(self: *Reader, to: usize) !void {
        const target = std.mem.alignForward(usize, self.position, to);
        if (target > self.bytes.len) return error.InvalidMessage;
        for (self.bytes[self.position..target]) |byte| if (byte != 0) return error.InvalidMessage;
        self.position = target;
    }
    fn int(self: *Reader, comptime T: type) !T {
        try self.skipPadding(@sizeOf(T));
        if (self.position + @sizeOf(T) > self.bytes.len) return error.InvalidMessage;
        defer self.position += @sizeOf(T);
        return std.mem.readInt(T, self.bytes[self.position..][0..@sizeOf(T)], .little);
    }
    fn string(self: *Reader) ![]const u8 {
        const len = try self.int(u32);
        if (self.position + len + 1 > self.bytes.len or self.bytes[self.position + len] != 0) return error.InvalidMessage;
        defer self.position += len + 1;
        const text = self.bytes[self.position..][0..len];
        if (std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.InvalidMessage;
        return text;
    }
    fn signature(self: *Reader) ![]const u8 {
        if (self.position >= self.bytes.len) return error.InvalidMessage;
        const len = self.bytes[self.position];
        if (self.position + 1 + len + 1 > self.bytes.len or self.bytes[self.position + 1 + len] != 0) return error.InvalidMessage;
        defer self.position += 1 + len + 1;
        return self.bytes[self.position + 1 ..][0..len];
    }
    fn arrayStart(self: *Reader, element_align: usize) !usize {
        const length = try self.int(u32);
        if (length > 64 * 1024 * 1024) return error.InvalidMessage;
        try self.skipPadding(element_align);
        const end = self.position + length;
        if (end > self.bytes.len) return error.InvalidMessage;
        return end;
    }

    pub fn get(self: *Reader, comptime T: type) anyerror!T {
        if (T == bool) {
            const raw = try self.int(u32);
            if (raw > 1) return error.InvalidMessage;
            return raw == 1;
        }
        if (T == u8) {
            if (self.position >= self.bytes.len) return error.InvalidMessage;
            defer self.position += 1;
            return self.bytes[self.position];
        }
        if (T == i16 or T == u16 or T == i32 or T == u32 or T == i64 or T == u64) return self.int(T);
        if (T == f64) return @bitCast(try self.int(u64));
        if (T == []const u8) return self.string();
        if (T == ObjectPath) return .{ .value = try self.string() };
        if (T == Signature) return .{ .value = try self.signature() };
        if (T == Fd) {
            const index = try self.int(u32);
            if (index >= self.fds.len) return error.InvalidMessage;
            return .{ .value = self.fds[index] };
        }
        if (T == Bytes) {
            const end = try self.arrayStart(1);
            defer self.position = end;
            return .{ .value = self.bytes[self.position..end] };
        }
        if (T == Value) {
            const code = try self.signature();
            return self.value(code);
        }
        switch (@typeInfo(T)) {
            .pointer => |p| if (p.size == .slice) {
                const end = try self.arrayStart(alignment(signatureOf(p.child)[0]));
                var items: std.ArrayList(p.child) = .empty;
                errdefer {
                    for (items.items) |item| free(self.allocator, item);
                    items.deinit(self.allocator);
                }
                while (self.position < end) {
                    try items.ensureUnusedCapacity(self.allocator, 1);
                    items.appendAssumeCapacity(try self.get(p.child));
                }
                if (self.position != end) return error.InvalidMessage;
                return items.toOwnedSlice(self.allocator);
            },
            .@"struct" => |info| {
                if (@hasDecl(T, "dbus_dict")) {
                    const fields = @typeInfo(T.Entry).@"struct".field_types;
                    const end = try self.arrayStart(8);
                    var entries: std.ArrayList(T.Entry) = .empty;
                    errdefer {
                        for (entries.items) |entry| {
                            free(self.allocator, entry.key);
                            free(self.allocator, entry.value);
                        }
                        entries.deinit(self.allocator);
                    }
                    while (self.position < end) {
                        try self.skipPadding(8);
                        try entries.ensureUnusedCapacity(self.allocator, 1);
                        const key = try self.get(fields[0]);
                        errdefer free(self.allocator, key);
                        entries.appendAssumeCapacity(.{ .key = key, .value = try self.get(fields[1]) });
                    }
                    if (self.position != end) return error.InvalidMessage;
                    return .{ .entries = try entries.toOwnedSlice(self.allocator) };
                }
                try self.skipPadding(8);
                var result: T = undefined;
                var done: usize = 0;
                errdefer inline for (info.field_names, 0..) |name, index| {
                    if (index < done) free(self.allocator, @field(result, name));
                };
                inline for (info.field_names, info.field_types) |name, Field| {
                    @field(result, name) = try self.get(Field);
                    done += 1;
                }
                return result;
            },
            else => {},
        }
        @compileError("cannot decode " ++ @typeName(T));
    }

    fn value(self: *Reader, code: []const u8) anyerror!Value {
        self.depth += 1;
        defer self.depth -= 1;
        if (self.depth > 64) return error.InvalidMessage;
        if (try completeType(code, 0) != code.len) return error.InvalidMessage;
        return switch (code[0]) {
            'y' => .{ .byte = try self.get(u8) },
            'b' => .{ .boolean = try self.get(bool) },
            'n' => .{ .int16 = try self.get(i16) },
            'q' => .{ .uint16 = try self.get(u16) },
            'i' => .{ .int32 = try self.get(i32) },
            'u' => .{ .uint32 = try self.get(u32) },
            'x' => .{ .int64 = try self.get(i64) },
            't' => .{ .uint64 = try self.get(u64) },
            'd' => .{ .double = try self.get(f64) },
            's' => .{ .string = try self.string() },
            'o' => .{ .object_path = try self.string() },
            'g' => .{ .signature = try self.signature() },
            'h' => .{ .fd = (try self.get(Fd)).value },
            'v' => blk: {
                const inner = try self.allocator.create(Value);
                errdefer self.allocator.destroy(inner);
                inner.* = try self.get(Value);
                break :blk .{ .variant = inner };
            },
            'a' => blk: {
                if (code.len == 2 and code[1] == 'y') break :blk .{ .bytes = (try self.get(Bytes)).value };
                const element = code[1..];
                const end = try self.arrayStart(alignment(element[0]));
                var items: std.ArrayList(Value) = .empty;
                errdefer {
                    for (items.items) |item| free(self.allocator, item);
                    items.deinit(self.allocator);
                }
                while (self.position < end) {
                    try items.ensureUnusedCapacity(self.allocator, 1);
                    items.appendAssumeCapacity(try self.value(element));
                }
                if (self.position != end) return error.InvalidMessage;
                break :blk .{ .array = .{ .element = element, .items = try items.toOwnedSlice(self.allocator) } };
            },
            '(' => blk: {
                try self.skipPadding(8);
                var fields: std.ArrayList(Value) = .empty;
                errdefer {
                    for (fields.items) |field| free(self.allocator, field);
                    fields.deinit(self.allocator);
                }
                var at: usize = 1;
                while (code[at] != ')') {
                    const next = try completeType(code, at);
                    try fields.ensureUnusedCapacity(self.allocator, 1);
                    fields.appendAssumeCapacity(try self.value(code[at..next]));
                    at = next;
                }
                break :blk .{ .structure = try fields.toOwnedSlice(self.allocator) };
            },
            '{' => blk: {
                try self.skipPadding(8);
                const key_end = try completeType(code, 1);
                const value_end = try completeType(code, key_end);
                const entry = try self.allocator.create([2]Value);
                errdefer self.allocator.destroy(entry);
                entry[0] = try self.value(code[1..key_end]);
                errdefer free(self.allocator, entry[0]);
                entry[1] = try self.value(code[key_end..value_end]);
                break :blk .{ .dict_entry = entry };
            },
            else => error.InvalidMessage,
        };
    }
};

fn isObjectPath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    if (path.len == 1) return true;
    if (path[path.len - 1] == '/') return false;
    var previous: u8 = '/';
    for (path[1..]) |ch| {
        if (ch == '/') {
            if (previous == '/') return false;
        } else if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
        previous = ch;
    }
    return true;
}

test "object paths follow the D-Bus rules" {
    for ([_][]const u8{ "/", "/a", "/ca/desrt/dconf/Writer/user", "/a_b/C9" }) |valid| try std.testing.expect(isObjectPath(valid));
    for ([_][]const u8{ "", "a", "/a/", "//a", "/a//b", "/desktop-zig", "/a.b" }) |invalid| try std.testing.expect(!isObjectPath(invalid));
}

fn completeType(code: []const u8, start: usize) !usize {
    if (start >= code.len) return error.InvalidMessage;
    switch (code[start]) {
        'y', 'b', 'n', 'q', 'i', 'u', 'x', 't', 'd', 's', 'o', 'g', 'h', 'v' => return start + 1,
        'a' => return completeType(code, start + 1),
        '(' => {
            var at = start + 1;
            while (at < code.len and code[at] != ')') at = try completeType(code, at);
            if (at >= code.len or at == start + 1) return error.InvalidMessage;
            return at + 1;
        },
        '{' => {
            const key = try completeType(code, start + 1);
            const item = try completeType(code, key);
            if (item >= code.len or code[item] != '}') return error.InvalidMessage;
            return item + 1;
        },
        else => return error.InvalidMessage,
    }
}

pub const Kind = enum(u8) { method_call = 1, method_return = 2, @"error" = 3, signal = 4, _ };
const no_reply_expected: u8 = 0x1;

pub const Message = struct {
    kind: Kind,
    flags: u8 = 0,
    serial: u32 = 0,
    path: ?[]const u8 = null,
    interface: ?[]const u8 = null,
    member: ?[]const u8 = null,
    error_name: ?[]const u8 = null,
    reply_serial: ?u32 = null,
    destination: ?[]const u8 = null,
    sender: ?[]const u8 = null,
    signature: []const u8 = "",
    body: []const u8 = "",
    fds: []const i32 = &.{},
    allocator: std.mem.Allocator,

    /// The result borrows the message's strings; release it with `free`.
    pub fn read(self: *const Message, comptime T: type) !T {
        if (!std.mem.eql(u8, self.signature, bodySignature(T))) return error.UnexpectedSignature;
        var reader: Reader = .{ .bytes = self.body, .allocator = self.allocator, .fds = self.fds };
        const result = try reader.get(T);
        errdefer free(self.allocator, result);
        if (reader.position != self.body.len) return error.InvalidMessage;
        return result;
    }
    /// The result borrows the message's strings; release it with `free`.
    pub fn values(self: *const Message) ![]const Value {
        var reader: Reader = .{ .bytes = self.body, .allocator = self.allocator, .fds = self.fds };
        var result: std.ArrayList(Value) = .empty;
        errdefer {
            for (result.items) |item| free(self.allocator, item);
            result.deinit(self.allocator);
        }
        var at: usize = 0;
        while (at < self.signature.len) {
            const next = try completeType(self.signature, at);
            try result.ensureUnusedCapacity(self.allocator, 1);
            result.appendAssumeCapacity(try reader.value(self.signature[at..next]));
            at = next;
        }
        if (reader.position != self.body.len) return error.InvalidMessage;
        return result.toOwnedSlice(self.allocator);
    }
    pub fn errorText(self: *const Message) []const u8 {
        if (!std.mem.startsWith(u8, self.signature, "s")) return "";
        var reader: Reader = .{ .bytes = self.body, .allocator = self.allocator };
        return reader.string() catch "";
    }
};

pub fn encode(allocator: std.mem.Allocator, header: Message, args: anytype) !Writer {
    var body: Writer = .{ .allocator = allocator };
    defer body.deinit();
    inline for (@typeInfo(@TypeOf(args)).@"struct".field_names) |name| try body.put(@field(args, name));
    const signature = comptime bodySignature(@TypeOf(args));
    var message: Writer = .{ .allocator = allocator };
    errdefer message.deinit();
    try message.bytes.appendSlice(allocator, &.{ 'l', @backingInt(header.kind), header.flags, 1 });
    try message.int(u32, @intCast(body.bytes.items.len));
    try message.int(u32, header.serial);
    const Field = struct { code: u8, value: Value };
    var fields: [9]Field = undefined;
    var count: usize = 0;
    if (header.path) |v| {
        if (!isObjectPath(v)) return error.InvalidMessage;
        addField(&fields, &count, 1, .{ .object_path = v });
    }
    if (header.interface) |v| addField(&fields, &count, 2, .{ .string = v });
    if (header.member) |v| addField(&fields, &count, 3, .{ .string = v });
    if (header.error_name) |v| addField(&fields, &count, 4, .{ .string = v });
    if (header.reply_serial) |v| addField(&fields, &count, 5, .{ .uint32 = v });
    if (header.destination) |v| addField(&fields, &count, 6, .{ .string = v });
    if (signature.len > 0) addField(&fields, &count, 8, .{ .signature = signature });
    if (body.fds.items.len > 0) addField(&fields, &count, 9, .{ .uint32 = @intCast(body.fds.items.len) });
    try message.array(8, fields[0..count], struct {
        fn write(items: []const Field, w: *Writer) anyerror!void {
            for (items) |field| {
                try w.pad(8);
                try w.bytes.append(w.allocator, field.code);
                try w.putValue(.{ .variant = &field.value });
            }
        }
    }.write);
    try message.pad(8);
    try message.bytes.appendSlice(allocator, body.bytes.items);
    try message.fds.appendSlice(allocator, body.fds.items);
    return message;
}
fn addField(fields: anytype, count: *usize, code: u8, value: Value) void {
    fields[count.*] = .{ .code = code, .value = value };
    count.* += 1;
}

pub fn parse(allocator: std.mem.Allocator, bytes: []const u8, fds: ?[]const i32) !Message {
    if (bytes.len < 16 or bytes[0] != 'l' or bytes[3] != 1) return error.InvalidMessage;
    var reader: Reader = .{ .bytes = bytes, .position = 4, .allocator = allocator };
    const body_length = try reader.int(u32);
    var message: Message = .{ .kind = @fromBackingInt(@intCast(bytes[1])), .flags = bytes[2], .serial = try reader.int(u32), .allocator = allocator };
    const end = try reader.arrayStart(8);
    var unix_fds: u32 = 0;
    while (reader.position < end) {
        try reader.skipPadding(8);
        const code = try reader.get(u8);
        const field = try reader.get(Value);
        defer free(allocator, field);
        switch (code) {
            1 => message.path = switch (field) {
                .object_path => |v| v,
                else => return error.InvalidMessage,
            },
            2, 3, 4, 6, 7 => {
                const text = switch (field) {
                    .string => |v| v,
                    else => return error.InvalidMessage,
                };
                switch (code) {
                    2 => message.interface = text,
                    3 => message.member = text,
                    4 => message.error_name = text,
                    6 => message.destination = text,
                    else => message.sender = text,
                }
            },
            5 => message.reply_serial = switch (field) {
                .uint32 => |v| v,
                else => return error.InvalidMessage,
            },
            8 => message.signature = switch (field) {
                .signature => |v| v,
                else => return error.InvalidMessage,
            },
            9 => unix_fds = switch (field) {
                .uint32 => |v| v,
                else => return error.InvalidMessage,
            },
            else => {},
        }
    }
    try reader.skipPadding(8);
    if (reader.position + body_length != bytes.len) return error.InvalidMessage;
    message.body = bytes[reader.position..];
    if (fds) |available| {
        if (unix_fds > available.len) return error.InvalidMessage;
        message.fds = available[0..unix_fds];
    }
    return message;
}

fn messageLength(bytes: []const u8) !?usize {
    if (bytes.len < 16) return null;
    if (bytes[0] != 'l') return error.InvalidMessage;
    const body: usize = std.mem.readInt(u32, bytes[4..8], .little);
    const fields: usize = std.mem.readInt(u32, bytes[12..16], .little);
    if (body > 128 * 1024 * 1024 or fields > 64 * 1024 * 1024) return error.InvalidMessage;
    return std.mem.alignForward(usize, 16 + fields, 8) + body;
}

pub const Reply = union(enum) {
    ok: *const Message,
    failed: struct { name: []const u8, text: []const u8 },
};
pub const ReplyHandler = *const fn (context: ?*anyopaque, reply: Reply) void;
const MessageHandler = *const fn (context: ?*anyopaque, message: *const Message) void;

const Pending = struct { serial: u32, deadline: i64, handler: ReplyHandler, context: ?*anyopaque };
const Subscription = struct { id: u32, handler: MessageHandler, context: ?*anyopaque, sender: ?[]u8, interface: ?[]u8, member: ?[]u8, path: ?[]u8, arg0: ?[]u8 = null, rule: []u8 };

/// The connection releases the returned value with `free(allocator, value)`.
const PropertyGetter = *const fn (context: ?*anyopaque, path: []const u8, interface: []const u8, property: []const u8, allocator: std.mem.Allocator) ?Value;
const PropertySetter = *const fn (context: ?*anyopaque, path: []const u8, interface: []const u8, property: []const u8, value: Value) ?Failure;
pub const Failure = struct { name: []const u8, text: []const u8 };
const Export = struct {
    id: u32,
    path: []u8,
    interface: []u8,
    handler: ?MessageHandler,
    context: ?*anyopaque,
    info: ?*const InterfaceInfo = null,
    get: ?PropertyGetter = null,
    set: ?PropertySetter = null,
};
const NameWatch = struct {
    connection: *Connection,
    name: []u8,
    rule: []u8,
    owner: ?[]u8 = null,
    refs: u32 = 1,
    serial: u32 = 0,

    fn setOwner(self: *NameWatch, value: []const u8) void {
        const allocator = self.connection.allocator;
        if (self.owner) |old| allocator.free(old);
        self.owner = if (value.len == 0) null else allocator.dupe(u8, value) catch |err| oom(err);
    }
};

fn isWellKnown(name: []const u8) bool {
    return name.len > 0 and name[0] != ':' and !std.mem.eql(u8, name, bus_name);
}

const bus_name = "org.freedesktop.DBus";
const bus_path = "/org/freedesktop/DBus";

pub const Connection = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    fd: i32,
    unique_name: []u8 = &.{},
    serial: u32 = 0,
    out: std.ArrayList(u8) = .empty,
    out_fds: std.ArrayList(i32) = .empty,
    in: std.ArrayList(u8) = .empty,
    in_fds: std.ArrayList(i32) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    subscriptions: std.ArrayList(Subscription) = .empty,
    exports: std.ArrayList(Export) = .empty,
    names: std.ArrayList(*NameWatch) = .empty,
    next_id: u32 = 0,
    closed: bool = false,
    dispatching: bool = false,
    source: ?*Source = null,

    pub const Call = struct {
        destination: ?[]const u8 = null,
        path: []const u8,
        interface: ?[]const u8 = null,
        member: []const u8,
        no_auto_start: bool = false,
    };

    pub fn open(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, bus: Bus) !*Connection {
        const variable: []const u8 = if (bus == .session) "DBUS_SESSION_BUS_ADDRESS" else "DBUS_SYSTEM_BUS_ADDRESS";
        const address = environ.get(variable) orelse if (bus == .system) "unix:path=/run/dbus/system_bus_socket" else return error.ConnectionFailed;
        const self = try openAddress(allocator, io, address);
        errdefer self.close();
        const hello = try self.callBlocking(.{ .destination = bus_name, .path = bus_path, .interface = bus_name, .member = "Hello" }, .{}, 25000);
        defer hello.deinit();
        const name = try hello.message().read(struct { []const u8 });
        self.unique_name = try allocator.dupe(u8, name[0]);
        return self;
    }

    fn openAddress(allocator: std.mem.Allocator, io: std.Io, address: []const u8) !*Connection {
        var entries = std.mem.splitScalar(u8, address, ';');
        while (entries.next()) |entry| {
            const fd = connectEntry(io, entry) catch continue;
            const self = allocator.create(Connection) catch {
                std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, io);
                return error.OutOfMemory;
            };
            self.* = .{ .allocator = allocator, .io = io, .fd = fd };
            self.authenticate() catch |err| {
                self.close();
                return err;
            };
            return self;
        }
        return error.ConnectionFailed;
    }

    pub fn close(self: *Connection) void {
        std.debug.assert(!self.dispatching);
        self.closed = true;
        while (self.pending.pop()) |item| item.handler(item.context, .{ .failed = .{ .name = "org.freedesktop.DBus.Error.Disconnected", .text = "Connection closed" } });
        for (self.subscriptions.items) |item| self.freeSubscription(item);
        self.subscriptions.deinit(self.allocator);
        for (self.names.items) |watch| self.freeWatch(watch);
        self.names.deinit(self.allocator);
        for (self.exports.items) |item| {
            self.allocator.free(item.path);
            self.allocator.free(item.interface);
        }
        self.exports.deinit(self.allocator);
        for (self.in_fds.items) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.io);
        for (self.out_fds.items) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.io);
        std.crypto.secureZero(u8, self.in.allocatedSlice());
        std.crypto.secureZero(u8, self.out.allocatedSlice());
        self.pending.deinit(self.allocator);
        self.in.deinit(self.allocator);
        self.in_fds.deinit(self.allocator);
        self.out.deinit(self.allocator);
        self.out_fds.deinit(self.allocator);
        self.allocator.free(self.unique_name);
        std.Io.File.close(.{ .handle = self.fd, .flags = .{ .nonblocking = false } }, self.io);
        self.allocator.destroy(self);
    }

    fn authenticate(self: *Connection) !void {
        var line: [128]u8 = undefined;
        var digits: [16]u8 = undefined;
        const uid = std.fmt.bufPrint(&digits, "{d}", .{linux.getuid()}) catch unreachable;
        var hex: [32]u8 = undefined;
        for (uid, 0..) |digit, i| _ = std.fmt.bufPrint(hex[i * 2 ..][0..2], "{x:0>2}", .{digit}) catch unreachable;
        const auth = std.fmt.bufPrint(&line, "\x00AUTH EXTERNAL {s}\r\n", .{hex[0 .. uid.len * 2]}) catch unreachable;
        try self.writeRaw(auth);
        if (!std.mem.startsWith(u8, try self.readLine(&line), "OK ")) return error.AuthenticationFailed;
        try self.writeRaw("NEGOTIATE_UNIX_FD\r\n");
        _ = try self.readLine(&line);
        try self.writeRaw("BEGIN\r\n");
    }
    fn writeRaw(self: *Connection, bytes: []const u8) !void {
        try std.Io.File.writeStreamingAll(.{ .handle = self.fd, .flags = .{ .nonblocking = false } }, self.io, bytes);
    }
    fn readLine(self: *Connection, buffer: []u8) ![]const u8 {
        const io = self.io;
        var len: usize = 0;
        while (len < buffer.len) {
            var buffers = [_][]u8{buffer[len..][0..1]};
            len += try std.Io.File.readStreaming(.{ .handle = self.fd, .flags = .{ .nonblocking = false } }, io, &buffers);
            if (len >= 2 and buffer[len - 2] == '\r' and buffer[len - 1] == '\n') return buffer[0 .. len - 2];
        }
        return error.AuthenticationFailed;
    }

    pub fn getFd(self: *const Connection) i32 {
        return self.fd;
    }

    fn nextSerial(self: *Connection) u32 {
        self.serial +%= 1;
        if (self.serial == 0) self.serial = 1;
        return self.serial;
    }
    fn queue(self: *Connection, header: Message, args: anytype) !void {
        if (self.closed) return error.ConnectionClosed;
        var message = try encode(self.allocator, header, args);
        defer message.deinit();
        try self.out.appendSlice(self.allocator, message.bytes.items);
        for (message.fds.items) |fd| {
            const copy_rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0);
            if (linux.errno(copy_rc) != .SUCCESS) return error.IoFailed;
            const copy: linux.fd_t = @intCast(copy_rc);
            try self.out_fds.append(self.allocator, copy);
        }
    }
    fn callHeader(serial: u32, flags: u8, target: Call) Message {
        return .{ .kind = .method_call, .flags = flags | (if (target.no_auto_start) @as(u8, 0x2) else 0), .serial = serial, .destination = target.destination, .path = target.path, .interface = target.interface, .member = target.member, .allocator = undefined };
    }

    pub fn call(self: *Connection, target: Call, args: anytype, timeout_ms: u32, handler: ReplyHandler, context: ?*anyopaque) !u32 {
        const serial = self.nextSerial();
        try self.queue(callHeader(serial, 0, target), args);
        try self.pending.append(self.allocator, .{ .serial = serial, .deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + timeout_ms, .handler = handler, .context = context });
        self.flush() catch {};
        if (self.source) |source| if (!source.dying) source.arm();
        return serial;
    }
    pub fn send(self: *Connection, target: Call, args: anytype) !void {
        try self.queue(callHeader(self.nextSerial(), no_reply_expected, target), args);
        try self.flush();
    }
    pub fn cancel(self: *Connection, serial: u32) void {
        for (self.pending.items, 0..) |item, i| if (item.serial == serial) {
            _ = self.pending.orderedRemove(i);
            return;
        };
    }
    pub fn emit(self: *Connection, path: []const u8, interface: []const u8, member: []const u8, args: anytype) !void {
        return self.emitTo(null, path, interface, member, args);
    }
    pub fn emitTo(self: *Connection, destination: ?[]const u8, path: []const u8, interface: []const u8, member: []const u8, args: anytype) !void {
        try self.queue(.{ .kind = .signal, .serial = self.nextSerial(), .destination = destination, .path = path, .interface = interface, .member = member, .allocator = undefined }, args);
        try self.flush();
    }
    pub fn reply(self: *Connection, to: *const Message, args: anytype) !void {
        if (to.flags & no_reply_expected != 0) return;
        try self.queue(.{ .kind = .method_return, .serial = self.nextSerial(), .reply_serial = to.serial, .destination = to.sender, .allocator = undefined }, args);
        try self.flush();
    }
    pub fn replyError(self: *Connection, to: *const Message, name: []const u8, text: []const u8) !void {
        if (to.flags & no_reply_expected != 0) return;
        try self.queue(.{ .kind = .@"error", .serial = self.nextSerial(), .reply_serial = to.serial, .destination = to.sender, .error_name = name, .allocator = undefined }, .{text});
        try self.flush();
    }

    pub fn subscribe(self: *Connection, sender: ?[]const u8, interface: ?[]const u8, member: ?[]const u8, path: ?[]const u8, handler: MessageHandler, context: ?*anyopaque) !u32 {
        return self.subscribeArg0(sender, interface, member, path, null, handler, context);
    }
    pub fn subscribeArg0(self: *Connection, sender: ?[]const u8, interface: ?[]const u8, member: ?[]const u8, path: ?[]const u8, arg0: ?[]const u8, handler: MessageHandler, context: ?*anyopaque) !u32 {
        var rule: std.Io.Writer.Allocating = .init(self.allocator);
        defer rule.deinit();
        try rule.writer.writeAll("type='signal'");
        inline for (.{ .{ "sender", sender }, .{ "interface", interface }, .{ "member", member }, .{ "path", path }, .{ "arg0", arg0 } }) |pair| {
            if (pair[1]) |value| try rule.writer.print(",{s}='{s}'", .{ pair[0], value });
        }
        self.next_id += 1;
        var item: Subscription = .{ .id = self.next_id, .handler = handler, .context = context, .sender = null, .interface = null, .member = null, .path = null, .rule = &.{} };
        errdefer self.freeSubscription(item);
        if (sender) |v| item.sender = try self.allocator.dupe(u8, v);
        if (interface) |v| item.interface = try self.allocator.dupe(u8, v);
        if (member) |v| item.member = try self.allocator.dupe(u8, v);
        if (path) |v| item.path = try self.allocator.dupe(u8, v);
        if (arg0) |v| item.arg0 = try self.allocator.dupe(u8, v);
        item.rule = try rule.toOwnedSlice();
        if (sender) |name| if (isWellKnown(name)) try self.watchName(name);
        errdefer if (sender) |name| if (isWellKnown(name)) self.unwatchName(name);
        try self.subscriptions.append(self.allocator, item);
        if (self.unique_name.len > 0) try self.send(.{ .destination = bus_name, .path = bus_path, .interface = bus_name, .member = "AddMatch" }, .{item.rule});
        return item.id;
    }
    pub fn unsubscribe(self: *Connection, id: u32) void {
        for (self.subscriptions.items, 0..) |item, i| if (item.id == id) {
            if (self.unique_name.len > 0) self.send(.{ .destination = bus_name, .path = bus_path, .interface = bus_name, .member = "RemoveMatch" }, .{item.rule}) catch {};
            if (item.sender) |name| if (isWellKnown(name)) self.unwatchName(name);
            self.freeSubscription(item);
            _ = self.subscriptions.orderedRemove(i);
            return;
        };
    }
    fn freeSubscription(self: *Connection, item: Subscription) void {
        inline for (.{ item.sender, item.interface, item.member, item.path, item.arg0 }) |value| if (value) |owned| self.allocator.free(owned);
        self.allocator.free(item.rule);
    }

    fn watchName(self: *Connection, name: []const u8) !void {
        for (self.names.items) |watch| if (std.mem.eql(u8, watch.name, name)) {
            watch.refs += 1;
            return;
        };
        const watch = try self.allocator.create(NameWatch);
        errdefer self.allocator.destroy(watch);
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        const rule = try std.fmt.allocPrint(self.allocator, "type='signal',sender='" ++ bus_name ++ "',interface='" ++ bus_name ++ "',member='NameOwnerChanged',path='" ++ bus_path ++ "',arg0='{s}'", .{name});
        errdefer self.allocator.free(rule);
        watch.* = .{ .connection = self, .name = owned, .rule = rule };
        try self.names.append(self.allocator, watch);
        if (self.unique_name.len == 0) return;
        self.send(.{ .destination = bus_name, .path = bus_path, .interface = bus_name, .member = "AddMatch" }, .{rule}) catch {};
        watch.serial = self.call(.{ .destination = bus_name, .path = bus_path, .interface = bus_name, .member = "GetNameOwner" }, .{name}, 25000, mainloop.erase(ownerReply), watch) catch 0;
    }
    fn unwatchName(self: *Connection, name: []const u8) void {
        for (self.names.items, 0..) |watch, i| if (std.mem.eql(u8, watch.name, name)) {
            watch.refs -= 1;
            if (watch.refs > 0) return;
            if (watch.serial != 0) self.cancel(watch.serial);
            if (self.unique_name.len > 0) self.send(.{ .destination = bus_name, .path = bus_path, .interface = bus_name, .member = "RemoveMatch" }, .{watch.rule}) catch {};
            _ = self.names.orderedRemove(i);
            self.freeWatch(watch);
            return;
        };
    }
    fn freeWatch(self: *Connection, watch: *NameWatch) void {
        if (watch.owner) |owner| self.allocator.free(owner);
        self.allocator.free(watch.name);
        self.allocator.free(watch.rule);
        self.allocator.destroy(watch);
    }
    fn ownerReply(watch: *NameWatch, result: Reply) void {
        watch.serial = 0;
        const message = switch (result) {
            .ok => |value| value,
            .failed => return,
        };
        const owner = message.read(struct { []const u8 }) catch return;
        watch.setOwner(owner[0]);
    }

    pub fn register(self: *Connection, path: []const u8, interface: []const u8, handler: MessageHandler, context: ?*anyopaque) !u32 {
        self.next_id += 1;
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const owned_interface = try self.allocator.dupe(u8, interface);
        errdefer self.allocator.free(owned_interface);
        try self.exports.append(self.allocator, .{ .id = self.next_id, .path = owned_path, .interface = owned_interface, .handler = handler, .context = context });
        return self.next_id;
    }
    pub fn exportObject(self: *Connection, path: []const u8, info: *const InterfaceInfo, handler: ?MessageHandler, get: ?PropertyGetter, context: ?*anyopaque) !u32 {
        return self.exportWritable(path, info, handler, get, null, context);
    }
    pub fn exportWritable(self: *Connection, path: []const u8, info: *const InterfaceInfo, handler: ?MessageHandler, get: ?PropertyGetter, set: ?PropertySetter, context: ?*anyopaque) !u32 {
        const id = try self.register(path, info.name, handler orelse &ignoreCall, context);
        const item = &self.exports.items[self.exports.items.len - 1];
        item.info = info;
        item.get = get;
        item.set = set;
        if (handler == null) item.handler = null;
        return id;
    }
    fn ignoreCall(_: ?*anyopaque, _: *const Message) void {}

    pub fn requestName(self: *Connection, name: []const u8, flags: u32) !u32 {
        const result = try self.callBlocking(.{ .destination = bus_name, .path = bus_path, .interface = bus_name, .member = "RequestName" }, .{ name, flags }, 25000);
        defer result.deinit();
        const code = try result.message().read(struct { u32 });
        return code[0];
    }
    fn findExport(self: *Connection, path: []const u8, interface: []const u8) ?*const Export {
        for (self.exports.items) |*item| {
            if (std.mem.eql(u8, item.path, path) and std.mem.eql(u8, item.interface, interface)) return item;
        }
        return null;
    }
    pub fn unregister(self: *Connection, id: u32) void {
        for (self.exports.items, 0..) |item, i| if (item.id == id) {
            self.allocator.free(item.path);
            self.allocator.free(item.interface);
            _ = self.exports.orderedRemove(i);
            return;
        };
    }

    pub fn flush(self: *Connection) !void {
        while (self.out.items.len > 0) {
            var control: [cmsg.space(max_fds * @sizeOf(i32))]u8 align(cmsg_align) = @splat(0);
            const fd_count = @min(self.out_fds.items.len, max_fds);
            const control_len = if (fd_count == 0) 0 else cmsg.space(fd_count * @sizeOf(i32));
            if (fd_count > 0) {
                const header: *align(cmsg_align) std.posix.cmsghdr = @ptrCast(&control);
                header.* = .{ .len = cmsg.len(fd_count * @sizeOf(i32)), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
                @memcpy(std.mem.bytesAsSlice(i32, cmsg.data(header)), self.out_fds.items[0..fd_count]);
            }
            var data = [_][]const u8{self.out.items};
            const sent = (try self.io.operate(.{ .net_write = .{ .socket_handle = self.fd, .data = &data, .control = control[0..control_len] } })).net_write catch |err| {
                self.closed = true;
                return err;
            };
            for (self.out_fds.items[0..fd_count]) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.io);
            std.mem.copyForwards(i32, self.out_fds.items[0 .. self.out_fds.items.len - fd_count], self.out_fds.items[fd_count..]);
            self.out_fds.items.len -= fd_count;
            const count: usize = @intCast(sent);
            std.mem.copyForwards(u8, self.out.items[0 .. self.out.items.len - count], self.out.items[count..]);
            self.out.items.len -= count;
        }
    }

    fn read(self: *Connection, timeout: std.Io.Timeout) !bool {
        if (self.closed) return error.ConnectionClosed;
        try self.in.ensureUnusedCapacity(self.allocator, 64 * 1024);
        try self.in_fds.ensureUnusedCapacity(self.allocator, max_fds);
        var data = [_][]u8{self.in.unusedCapacitySlice()};
        var control: [cmsg.space(max_fds * @sizeOf(i32))]u8 align(cmsg_align) = undefined;
        const operation = self.io.operateTimeout(.{ .net_read = .{ .socket_handle = self.fd, .data = &data, .control = &control } }, timeout) catch |err| return if (err == error.Timeout) false else err;
        const received = operation.net_read catch |err| {
            self.closed = true;
            return err;
        };
        var messages: cmsg.Iterator = .{ .control = control[0..received.control_len] };
        while (messages.next()) |message| if (message.header.level == linux.SOL.SOCKET and message.header.type == linux.SCM.RIGHTS) {
            self.in_fds.appendSliceAssumeCapacity(std.mem.bytesAsSlice(i32, message.data));
        };
        if (received.data_len == 0) {
            self.closed = true;
            return error.ConnectionClosed;
        }
        self.in.items.len += received.data_len;
        return true;
    }

    pub const Owned = struct {
        allocator: std.mem.Allocator,
        io: std.Io,
        bytes: []const u8,
        fds: []const i32,
        value: Message,
        pub fn message(self: *const Owned) *const Message {
            return &self.value;
        }
        pub fn deinit(self: *const Owned) void {
            for (self.value.fds) |fd| std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, self.io);
            self.allocator.free(self.bytes);
            self.allocator.free(self.fds);
        }
    };

    fn take(self: *Connection, offset: usize) !?Owned {
        const rest = self.in.items[offset..];
        const length = (try messageLength(rest)) orelse return null;
        if (rest.len < length) return null;
        const bytes = try self.allocator.dupe(u8, rest[0..length]);
        errdefer self.allocator.free(bytes);
        std.mem.copyForwards(u8, self.in.items[offset .. self.in.items.len - length], self.in.items[offset + length ..]);
        self.in.items.len -= length;
        const fds = try self.allocator.dupe(i32, self.in_fds.items);
        errdefer self.allocator.free(fds);
        const value = try parse(self.allocator, bytes, fds);
        const used = value.fds.len;
        std.mem.copyForwards(i32, self.in_fds.items[0 .. self.in_fds.items.len - used], self.in_fds.items[used..]);
        self.in_fds.items.len -= used;
        return .{ .allocator = self.allocator, .io = self.io, .bytes = bytes, .fds = fds, .value = value };
    }

    pub fn callBlocking(self: *Connection, target: Call, args: anytype, timeout_ms: u32) !Owned {
        const result = try self.callBlockingRaw(target, args, timeout_ms);
        if (result.value.kind == .@"error") {
            result.deinit();
            return error.CallFailed;
        }
        return result;
    }
    pub fn callBlockingRaw(self: *Connection, target: Call, args: anytype, timeout_ms: u32) !Owned {
        defer if (self.in.items.len > 0) if (self.source) |source| if (source.backlog == 0 and !source.dying) source.loop.later(&source.backlog, source, Source.drain);
        const serial = self.nextSerial();
        try self.queue(callHeader(serial, 0, target), args);
        try self.flush();
        const deadline: std.Io.Clock.Timestamp = .fromNow(self.io, .{ .raw = .fromMilliseconds(timeout_ms), .clock = .awake });
        var scanned: usize = 0;
        while (true) {
            while (true) {
                const rest = self.in.items[scanned..];
                const length = (try messageLength(rest)) orelse break;
                if (rest.len < length) break;
                const bytes = rest[0..length];
                var is_reply = false;
                if (bytes[1] == 2 or bytes[1] == 3) {
                    const message = try parse(self.allocator, bytes, null);
                    is_reply = message.reply_serial == serial;
                }
                if (is_reply) {
                    const owned = (try self.take(scanned)).?;
                    return owned;
                }
                scanned += length;
            }
            if (std.Io.Clock.awake.now(self.io).nanoseconds >= deadline.raw.nanoseconds) return error.Timeout;
            _ = try self.read(.{ .deadline = deadline });
        }
    }

    pub fn readAndDispatch(self: *Connection) !void {
        while (try self.read(.{ .duration = .{ .raw = .zero, .clock = .awake } })) {}
        try self.dispatchPending();
    }
    pub fn dispatchPending(self: *Connection) !void {
        if (self.dispatching) return;
        self.dispatching = true;
        defer self.dispatching = false;
        while (try self.take(0)) |owned| {
            defer owned.deinit();
            self.deliver(owned.message());
        }
        try self.flush();
    }

    fn deliver(self: *Connection, message: *const Message) void {
        switch (message.kind) {
            .method_return, .@"error" => {
                const serial = message.reply_serial orelse return;
                for (self.pending.items, 0..) |item, i| if (item.serial == serial) {
                    _ = self.pending.orderedRemove(i);
                    if (message.kind == .method_return) {
                        item.handler(item.context, .{ .ok = message });
                    } else item.handler(item.context, .{ .failed = .{ .name = message.error_name orelse "org.freedesktop.DBus.Error.Failed", .text = message.errorText() } });
                    if (self.source) |source| if (!source.dying) source.arm();
                    return;
                };
            },
            .signal => {
                if (matches(bus_name, message.sender) and matches(bus_name, message.interface) and matches("NameOwnerChanged", message.member)) {
                    if (message.read(struct { []const u8, []const u8, []const u8 })) |change| {
                        for (self.names.items) |watch| if (std.mem.eql(u8, watch.name, change[0])) watch.setOwner(change[2]);
                    } else |_| {}
                }
                var ids: [64]u32 = undefined;
                var count: usize = 0;
                var arg0_reader: Reader = .{ .bytes = message.body, .allocator = message.allocator };
                const arg0: ?[]const u8 = if (message.signature.len == 0 or (message.signature[0] != 's' and message.signature[0] != 'o')) null else arg0_reader.string() catch null;
                for (self.subscriptions.items) |item| {
                    if (count == ids.len) break;
                    var sender_ok = item.sender == null;
                    if (item.sender) |expected| if (message.sender) |actual| {
                        // A well-known name matches whichever unique name owns it.
                        const owner: ?[]const u8 = if (isWellKnown(expected)) for (self.names.items) |watch| {
                            if (std.mem.eql(u8, watch.name, expected)) break watch.owner;
                        } else null else expected;
                        sender_ok = owner != null and std.mem.eql(u8, owner.?, actual);
                    };
                    if (!sender_ok or !matches(item.interface, message.interface) or !matches(item.member, message.member) or !matches(item.path, message.path) or !matches(item.arg0, arg0)) continue;
                    ids[count] = item.id;
                    count += 1;
                }
                for (ids[0..count]) |id| for (self.subscriptions.items) |item| if (item.id == id) {
                    item.handler(item.context, message);
                    break;
                };
            },
            .method_call => self.routeCall(message) catch |err| switch (err) {
                error.OutOfMemory => self.replyError(message, "org.freedesktop.DBus.Error.NoMemory", "Out of memory") catch {},
                else => {},
            },
            _ => {},
        }
    }
    fn matches(filter: ?[]const u8, value: ?[]const u8) bool {
        const expected = filter orelse return true;
        return value != null and std.mem.eql(u8, expected, value.?);
    }
    fn routeCall(self: *Connection, message: *const Message) !void {
        const path = message.path orelse "";
        const member = message.member orelse "";
        const interface = message.interface;
        if (interface) |name| {
            if (std.mem.eql(u8, name, "org.freedesktop.DBus.Peer") and std.mem.eql(u8, member, "Ping")) return self.reply(message, .{});
            if (std.mem.eql(u8, name, "org.freedesktop.DBus.Introspectable") and std.mem.eql(u8, member, "Introspect")) return self.introspect(message, path);
            if (std.mem.eql(u8, name, "org.freedesktop.DBus.Properties")) return self.properties(message, path, member);
        }
        for (self.exports.items) |*item| {
            if (!std.mem.eql(u8, item.path, path)) continue;
            if (interface) |name| if (!std.mem.eql(u8, name, item.interface)) continue;
            if (item.info) |info| {
                const method = info.method(member) orelse {
                    if (interface == null) continue;
                    return self.replyErrorFormat(message, "org.freedesktop.DBus.Error.UnknownMethod", "No such method “{s}”", .{member});
                };
                if (!std.mem.eql(u8, message.signature, method.in)) return self.replyErrorFormat(message, "org.freedesktop.DBus.Error.InvalidArgs", "Type of message, “({s})”, does not match expected type “({s})”", .{ message.signature, method.in });
            }
            const handler = item.handler orelse return self.replyError(message, "org.freedesktop.DBus.Error.UnknownMethod", "No such method");
            handler(item.context, message);
            return;
        }
        return self.replyErrorFormat(message, "org.freedesktop.DBus.Error.UnknownMethod", "No such interface “{s}” on object at path {s}", .{ interface orelse "", path });
    }
    fn replyErrorFormat(self: *Connection, to: *const Message, name: []const u8, comptime format: []const u8, args: anytype) !void {
        var buffer: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, format, args) catch buffer[0..];
        return self.replyError(to, name, text);
    }

    fn properties(self: *Connection, message: *const Message, path: []const u8, member: []const u8) !void {
        const invalid = "org.freedesktop.DBus.Error.InvalidArgs";
        if (std.mem.eql(u8, member, "GetAll")) {
            const args = message.read(struct { []const u8 }) catch return self.replyError(message, invalid, "Expected (s)");
            const item = self.findExport(path, args[0]) orelse return self.replyErrorFormat(message, invalid, "No such interface “{s}”", .{args[0]});
            var entries: std.ArrayList(Dict([]const u8, Value).Entry) = .empty;
            defer {
                for (entries.items) |entry| free(self.allocator, entry.value);
                entries.deinit(self.allocator);
            }
            if (item.info) |info| if (item.get) |get| for (info.properties) |property| {
                if (!property.readable) continue;
                try entries.ensureUnusedCapacity(self.allocator, 1);
                const value = get(item.context, item.path, item.interface, property.name, self.allocator) orelse continue;
                entries.appendAssumeCapacity(.{ .key = property.name, .value = value });
            };
            return self.reply(message, .{Properties{ .entries = entries.items }});
        }
        if (std.mem.eql(u8, member, "Get")) {
            const args = message.read(struct { []const u8, []const u8 }) catch return self.replyError(message, invalid, "Expected (ss)");
            const item = self.findExport(path, args[0]) orelse return self.replyErrorFormat(message, invalid, "No such interface “{s}”", .{args[0]});
            const info = item.info orelse return self.replyErrorFormat(message, invalid, "No such property “{s}”", .{args[1]});
            const property = info.property(args[1]) orelse return self.replyErrorFormat(message, invalid, "No such property “{s}”", .{args[1]});
            if (!property.readable) return self.replyErrorFormat(message, invalid, "Property “{s}” is not readable", .{args[1]});
            const get = item.get orelse return self.replyError(message, "org.freedesktop.DBus.Error.Failed", "Property unavailable");
            const value = get(item.context, item.path, item.interface, property.name, self.allocator) orelse return self.replyError(message, "org.freedesktop.DBus.Error.Failed", "Property unavailable");
            defer free(self.allocator, value);
            return self.reply(message, .{value});
        }
        if (std.mem.eql(u8, member, "Set")) {
            const args = message.read(struct { []const u8, []const u8, Value }) catch return self.replyError(message, invalid, "Expected (ssv)");
            defer free(self.allocator, args);
            const item = self.findExport(path, args[0]) orelse return self.replyErrorFormat(message, invalid, "No such interface “{s}”", .{args[0]});
            const info = item.info orelse return self.replyErrorFormat(message, invalid, "No such property “{s}”", .{args[1]});
            const property = info.property(args[1]) orelse return self.replyErrorFormat(message, invalid, "No such property “{s}”", .{args[1]});
            const set = item.set orelse return self.replyError(message, "org.freedesktop.DBus.Error.PropertyReadOnly", "Properties are read-only");
            if (!property.writable) return self.replyErrorFormat(message, "org.freedesktop.DBus.Error.PropertyReadOnly", "Property “{s}” is not writable", .{args[1]});
            var buffer: [256]u8 = undefined;
            const signature = args[2].signatureInto(&buffer) catch "";
            if (!std.mem.eql(u8, signature, property.signature)) return self.replyErrorFormat(message, invalid, "Property “{s}” has type “{s}”", .{ property.name, property.signature });
            if (set(item.context, item.path, item.interface, property.name, args[2])) |failure| return self.replyError(message, failure.name, failure.text);
            return self.reply(message, .{});
        }
        return self.replyErrorFormat(message, "org.freedesktop.DBus.Error.UnknownMethod", "No such method “{s}”", .{member});
    }

    fn introspect(self: *Connection, message: *const Message, path: []const u8) !void {
        var xml: std.Io.Writer.Allocating = .init(self.allocator);
        defer xml.deinit();
        const w = &xml.writer;
        try w.writeAll(introspection_header);
        var found = false;
        for (self.exports.items) |item| {
            if (!std.mem.eql(u8, item.path, path)) continue;
            found = true;
            if (item.info) |info| {
                try w.print("  {s}\n", .{info.xml});
            } else try w.print("  <interface name=\"{s}\"/>\n", .{item.interface});
        }
        if (found) try w.writeAll(standard_interfaces);
        const prefix_len = if (std.mem.eql(u8, path, "/")) 1 else path.len + 1;
        var children: std.ArrayList([]const u8) = .empty;
        defer children.deinit(self.allocator);
        for (self.exports.items) |item| {
            if (item.path.len <= prefix_len or !std.mem.startsWith(u8, item.path, path)) continue;
            if (!std.mem.eql(u8, path, "/") and item.path[path.len] != '/') continue;
            const rest = item.path[prefix_len..];
            const child = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
            for (children.items) |seen| {
                if (std.mem.eql(u8, seen, child)) break;
            } else {
                try children.append(self.allocator, child);
                try w.print("  <node name=\"{s}\"/>\n", .{child});
            }
        }
        try w.writeAll("</node>\n");
        return self.reply(message, .{xml.written()});
    }

    pub fn expire(self: *Connection) ?i64 {
        const now = std.Io.Clock.awake.now(self.io).toMilliseconds();
        var index: usize = 0;
        while (index < self.pending.items.len) {
            const item = self.pending.items[index];
            if (item.deadline > now) {
                index += 1;
                continue;
            }
            _ = self.pending.orderedRemove(index);
            item.handler(item.context, .{ .failed = .{ .name = "org.freedesktop.DBus.Error.Timeout", .text = "Timeout was reached" } });
            index = 0;
        }
        return self.timeoutFrom(now);
    }

    fn timeoutFrom(self: *const Connection, now: i64) ?i64 {
        var earliest: ?i64 = null;
        for (self.pending.items) |item| earliest = if (earliest) |value| @min(value, item.deadline) else item.deadline;
        return if (earliest) |value| @max(0, value - now) else null;
    }

    pub fn disconnect(self: *Connection) void {
        self.closed = true;
        while (self.pending.pop()) |item| item.handler(item.context, .{ .failed = .{ .name = "org.freedesktop.DBus.Error.Disconnected", .text = "Connection closed" } });
    }
};

fn connectEntry(io: std.Io, entry: []const u8) !i32 {
    if (!std.mem.startsWith(u8, entry, "unix:")) return error.Unsupported;
    var path: [108]u8 = @splat(0);
    var path_len: usize = 0;
    var abstract = false;
    var pairs = std.mem.splitScalar(u8, entry["unix:".len..], ',');
    while (pairs.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = pair[0..eq];
        if (!std.mem.eql(u8, key, "path") and !std.mem.eql(u8, key, "abstract")) continue;
        abstract = std.mem.eql(u8, key, "abstract");
        const value: std.Uri.Component = .{ .percent_encoded = pair[eq + 1 ..] };
        path_len = (try std.mem.print(path[@intFromBool(abstract) .. path.len - 1], "{f}", .{std.fmt.alt(value, .formatRaw)})).len;
    }
    if (path_len == 0) return error.Unsupported;
    const endpoint = path[0 .. @intFromBool(abstract) + path_len];
    const address = try std.Io.net.UnixAddress.init(endpoint);
    const stream = try address.connect(io);
    return stream.socket.handle;
}

const introspection_header =
    \\<!DOCTYPE node PUBLIC "-//freedesktop//DTD D-BUS Object Introspection 1.0//EN"
    \\ "http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd">
    \\<node>
    \\
;
const standard_interfaces =
    \\  <interface name="org.freedesktop.DBus.Properties">
    \\    <method name="Get"><arg type="s" name="interface_name" direction="in"/><arg type="s" name="property_name" direction="in"/><arg type="v" name="value" direction="out"/></method>
    \\    <method name="GetAll"><arg type="s" name="interface_name" direction="in"/><arg type="a{sv}" name="properties" direction="out"/></method>
    \\    <method name="Set"><arg type="s" name="interface_name" direction="in"/><arg type="s" name="property_name" direction="in"/><arg type="v" name="value" direction="in"/></method>
    \\    <signal name="PropertiesChanged"><arg type="s" name="interface_name"/><arg type="a{sv}" name="changed_properties"/><arg type="as" name="invalidated_properties"/></signal>
    \\  </interface>
    \\  <interface name="org.freedesktop.DBus.Introspectable">
    \\    <method name="Introspect"><arg type="s" name="xml_data" direction="out"/></method>
    \\  </interface>
    \\  <interface name="org.freedesktop.DBus.Peer">
    \\    <method name="Ping"/>
    \\  </interface>
    \\
;

pub const NameWatcher = struct {
    connection: *Connection,
    name: []u8,
    subscription: u32 = 0,
    serial: u32 = 0,
    owner: ?[]u8 = null,
    known: bool = false,
    dispatching: bool = false,
    dying: bool = false,
    appeared: *const fn (context: ?*anyopaque, owner: []const u8) void,
    vanished: *const fn (context: ?*anyopaque) void,
    context: ?*anyopaque,

    pub fn create(connection: *Connection, name: []const u8, appeared: *const fn (?*anyopaque, []const u8) void, vanished: *const fn (?*anyopaque) void, context: ?*anyopaque) !*NameWatcher {
        const allocator = connection.allocator;
        const self = try allocator.create(NameWatcher);
        errdefer allocator.destroy(self);
        const copy = try allocator.dupe(u8, name);
        errdefer allocator.free(copy);
        self.* = .{ .connection = connection, .name = copy, .appeared = appeared, .vanished = vanished, .context = context };
        self.subscription = try connection.subscribeArg0(bus_name, bus_name, "NameOwnerChanged", bus_path, name, mainloop.erase(changed), self);
        errdefer connection.unsubscribe(self.subscription);
        self.serial = try connection.call(.{ .destination = bus_name, .path = bus_path, .interface = bus_name, .member = "GetNameOwner" }, .{name}, 25000, mainloop.erase(replied), self);
        return self;
    }
    pub fn destroy(self: *NameWatcher) void {
        if (self.dying) return;
        self.dying = true;
        if (self.serial != 0) self.connection.cancel(self.serial);
        self.serial = 0;
        self.connection.unsubscribe(self.subscription);
        if (!self.dispatching) self.free();
    }
    fn free(self: *NameWatcher) void {
        const allocator = self.connection.allocator;
        if (self.owner) |owner| allocator.free(owner);
        allocator.free(self.name);
        allocator.destroy(self);
    }
    fn replied(self: *NameWatcher, reply: Reply) void {
        self.serial = 0;
        if (self.known) return;
        const owner: ?[]const u8 = switch (reply) {
            .ok => |message| if (message.read(struct { []const u8 })) |args| args[0] else |_| null,
            .failed => null,
        };
        self.dispatching = true;
        self.update(owner);
        self.finish();
    }
    fn changed(self: *NameWatcher, message: *const Message) void {
        const args = message.read(struct { []const u8, []const u8, []const u8 }) catch return;
        if (!std.mem.eql(u8, args[0], self.name)) return;
        self.dispatching = true;
        if (self.owner != null and args[2].len > 0) self.update(null);
        if (!self.dying) self.update(if (args[2].len > 0) args[2] else null);
        self.finish();
    }
    fn finish(self: *NameWatcher) void {
        self.dispatching = false;
        if (self.dying) self.free();
    }
    fn update(self: *NameWatcher, owner: ?[]const u8) void {
        const first = !self.known;
        self.known = true;
        const allocator = self.connection.allocator;
        if (owner) |value| {
            if (self.owner) |old| if (std.mem.eql(u8, old, value)) return;
            const copy = allocator.dupe(u8, value) catch |err| oom(err);
            if (self.owner) |old| allocator.free(old);
            self.owner = copy;
            self.appeared(self.context, copy);
        } else {
            const had = self.owner != null;
            if (self.owner) |old| allocator.free(old);
            self.owner = null;
            if (had or first) self.vanished(self.context);
        }
    }
};

const MethodInfo = struct { name: []const u8, in: []const u8, out: []const u8 };
const PropertyInfo = struct { name: []const u8, signature: []const u8, readable: bool, writable: bool };
pub const InterfaceInfo = struct {
    name: []const u8,
    xml: []const u8,
    methods: []const MethodInfo,
    properties: []const PropertyInfo,

    pub fn method(self: *const InterfaceInfo, name: []const u8) ?*const MethodInfo {
        for (self.methods) |*item| if (std.mem.eql(u8, item.name, name)) return item;
        return null;
    }
    pub fn property(self: *const InterfaceInfo, name: []const u8) ?*const PropertyInfo {
        for (self.properties) |*item| if (std.mem.eql(u8, item.name, name)) return item;
        return null;
    }
};

pub const Introspection = struct {
    allocator: std.mem.Allocator,
    interfaces: []const InterfaceInfo,

    pub fn parse(allocator: std.mem.Allocator, xml: []const u8) !Introspection {
        var interfaces: std.ArrayList(InterfaceInfo) = .empty;
        errdefer {
            for (interfaces.items) |item| freeInterface(allocator, item);
            interfaces.deinit(allocator);
        }
        var methods: std.ArrayList(MethodInfo) = .empty;
        errdefer {
            for (methods.items) |item| freeMethod(allocator, item);
            methods.deinit(allocator);
        }
        var properties: std.ArrayList(PropertyInfo) = .empty;
        errdefer properties.deinit(allocator);
        var in: std.ArrayList(u8) = .empty;
        defer in.deinit(allocator);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        var interface_name: ?[]const u8 = null;
        var interface_start: usize = 0;
        var method_name: ?[]const u8 = null;
        var scanner: xml_scan.Scanner = .{ .xml = xml };
        while (try scanner.next()) |tag| {
            if (std.mem.eql(u8, tag.name, "interface")) {
                if (tag.closing) {
                    const name = interface_name orelse return error.InvalidXml;
                    try interfaces.ensureUnusedCapacity(allocator, 1);
                    const owned_properties = try properties.toOwnedSlice(allocator);
                    errdefer allocator.free(owned_properties);
                    const owned_methods = try methods.toOwnedSlice(allocator);
                    interfaces.appendAssumeCapacity(.{ .name = name, .xml = xml[interface_start..scanner.position], .methods = owned_methods, .properties = owned_properties });
                    interface_name = null;
                } else {
                    interface_name = tag.attribute("name") orelse return error.InvalidXml;
                    interface_start = tag.start;
                    if (tag.self_closing) {
                        try interfaces.append(allocator, .{ .name = interface_name.?, .xml = xml[tag.start..scanner.position], .methods = &.{}, .properties = &.{} });
                        interface_name = null;
                    }
                }
            } else if (std.mem.eql(u8, tag.name, "method") and interface_name != null) {
                if (!tag.closing) {
                    method_name = tag.attribute("name") orelse return error.InvalidXml;
                    in.clearRetainingCapacity();
                    out.clearRetainingCapacity();
                }
                if (tag.closing or tag.self_closing) {
                    const name = method_name orelse return error.InvalidXml;
                    const in_signature = try allocator.dupe(u8, in.items);
                    errdefer allocator.free(in_signature);
                    const out_signature = try allocator.dupe(u8, out.items);
                    errdefer allocator.free(out_signature);
                    try methods.append(allocator, .{ .name = name, .in = in_signature, .out = out_signature });
                    method_name = null;
                }
            } else if (std.mem.eql(u8, tag.name, "arg") and method_name != null and !tag.closing) {
                const signature = tag.attribute("type") orelse return error.InvalidXml;
                const direction = tag.attribute("direction") orelse "in";
                try (if (std.mem.eql(u8, direction, "out")) &out else &in).appendSlice(allocator, signature);
            } else if (std.mem.eql(u8, tag.name, "property") and interface_name != null and !tag.closing) {
                const access = tag.attribute("access") orelse "read";
                try properties.append(allocator, .{
                    .name = tag.attribute("name") orelse return error.InvalidXml,
                    .signature = tag.attribute("type") orelse return error.InvalidXml,
                    .readable = std.mem.indexOf(u8, access, "read") != null,
                    .writable = std.mem.indexOf(u8, access, "write") != null,
                });
            }
        }
        if (interface_name != null or method_name != null) return error.InvalidXml;
        return .{ .allocator = allocator, .interfaces = try interfaces.toOwnedSlice(allocator) };
    }
    pub fn deinit(self: *Introspection) void {
        for (self.interfaces) |item| freeInterface(self.allocator, item);
        self.allocator.free(self.interfaces);
    }
    fn freeInterface(allocator: std.mem.Allocator, item: InterfaceInfo) void {
        for (item.methods) |method| freeMethod(allocator, method);
        allocator.free(item.methods);
        allocator.free(item.properties);
    }
    fn freeMethod(allocator: std.mem.Allocator, item: MethodInfo) void {
        allocator.free(item.in);
        allocator.free(item.out);
    }
    pub fn find(self: *const Introspection, name: []const u8) ?*const InterfaceInfo {
        for (self.interfaces) |*item| if (std.mem.eql(u8, item.name, name)) return item;
        return null;
    }
};

test "signatures follow D-Bus type codes for Zig types" {
    try std.testing.expectEqualStrings("s", signatureOf([]const u8));
    try std.testing.expectEqualStrings("as", signatureOf([]const []const u8));
    try std.testing.expectEqualStrings("(sub)", signatureOf(struct { []const u8, u32, bool }));
    try std.testing.expectEqualStrings("a{sv}", signatureOf(Dict([]const u8, Value)));
    try std.testing.expectEqualStrings("ay", signatureOf(Bytes));
    try std.testing.expectEqualStrings("susssasa{sv}i", bodySignature(struct { []const u8, u32, []const u8, []const u8, []const u8, []const []const u8, Dict([]const u8, Value), i32 }));
}

test "dynamic values decode any signature and look up dictionary keys" {
    const allocator = std.testing.allocator;
    const inner: Value = .{ .string = "dark" };
    const entry = [2]Value{ .{ .string = "color-scheme" }, .{ .variant = &inner } };
    const dict: Value = .{ .array = .{ .element = "{sv}", .items = &.{.{ .dict_entry = &entry }} } };
    var message = try encode(allocator, .{ .kind = .method_return, .serial = 1, .reply_serial = 3, .allocator = undefined }, .{ dict, @as(u64, 1 << 40), @as(f64, 2.5), ObjectPath{ .value = "/a/b" } });
    defer message.deinit();
    const parsed = try parse(allocator, message.bytes.items, &.{});
    const values = try parsed.read(struct { Value, u64, f64, ObjectPath });
    defer free(allocator, values);
    try std.testing.expectEqualStrings("dark", values[0].lookup("color-scheme").?.string);
    try std.testing.expect(values[0].lookup("missing") == null);
    try std.testing.expectEqual(@as(u64, 1 << 40), values[1]);
    try std.testing.expectEqual(@as(f64, 2.5), values[2]);
    try std.testing.expectEqualStrings("/a/b", values[3].value);
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("a{sv}", try values[0].signatureInto(&buffer));
    try std.testing.checkAllAllocationFailures(allocator, struct {
        fn decode(failing: std.mem.Allocator, bytes: []const u8) !void {
            const decoded = try parse(failing, bytes, &.{});
            free(failing, try decoded.read(struct { Value, u64, f64, ObjectPath }));
            free(failing, try decoded.values());
        }
    }.decode, .{message.bytes.items});
}

test "malformed messages are rejected" {
    const allocator = std.testing.allocator;
    var message = try encode(allocator, .{ .kind = .signal, .serial = 2, .path = "/p", .interface = "a.b", .member = "C", .allocator = undefined }, .{ "text", true });
    defer message.deinit();
    try std.testing.expectError(error.InvalidMessage, parse(allocator, message.bytes.items[0 .. message.bytes.items.len - 1], &.{}));
    const bytes = try allocator.dupe(u8, message.bytes.items);
    defer allocator.free(bytes);
    bytes[bytes.len - 4] = 2;
    try std.testing.expectError(error.InvalidMessage, (try parse(allocator, bytes, &.{})).read(struct { []const u8, bool }));
    bytes[bytes.len - 4] = 1;
    bytes[bytes.len - 8] = 'x';
    try std.testing.expectError(error.InvalidMessage, (try parse(allocator, bytes, &.{})).read(struct { []const u8, bool }));
    bytes[bytes.len - 8] = 0;
    try std.testing.expect((try (try parse(allocator, bytes, &.{})).read(struct { []const u8, bool }))[1]);
    try std.testing.expectError(error.UnexpectedSignature, (try parse(allocator, message.bytes.items, &.{})).read(struct { []const u8 }));
}

test "introspection XML yields methods, signatures and property access" {
    const xml =
        \\<!-- comment with <tags> -->
        \\<node>
        \\  <interface name="org.example.A">
        \\    <method name="Get"><arg type="s" direction="in"/><arg type="u" name="n"/><arg type="a{sv}" direction="out"/></method>
        \\    <method name="Ping"/>
        \\    <signal name="Changed"><arg type="o"/></signal>
        \\    <property name="Level" type="d" access="read"/>
        \\    <property name='Mode' type='s' access='readwrite'/>
        \\    <annotation name="org.freedesktop.DBus.Deprecated" value="false"/>
        \\  </interface>
        \\  <interface name="org.example.Empty"/>
        \\</node>
    ;
    var parsed = try Introspection.parse(std.testing.allocator, xml);
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.interfaces.len);
    const info = parsed.find("org.example.A").?;
    try std.testing.expectEqualStrings("su", info.method("Get").?.in);
    try std.testing.expectEqualStrings("a{sv}", info.method("Get").?.out);
    try std.testing.expectEqualStrings("", info.method("Ping").?.in);
    try std.testing.expect(info.method("Changed") == null);
    try std.testing.expect(info.property("Level").?.readable and !info.property("Level").?.writable);
    try std.testing.expect(info.property("Mode").?.writable);
    try std.testing.expect(std.mem.startsWith(u8, info.xml, "<interface name=\"org.example.A\">"));
    try std.testing.expect(std.mem.endsWith(u8, info.xml, "</interface>"));
    try std.testing.expectEqual(@as(usize, 0), parsed.find("org.example.Empty").?.methods.len);
    try std.testing.expectError(error.InvalidXml, Introspection.parse(std.testing.allocator, "<node><interface name=\"x\"><method name=\"m\"></interface></node>"));
    try std.testing.expectError(error.InvalidXml, Introspection.parse(std.testing.allocator, "<node><interface name=\"x\"><method name=\"m\"><arg type=\"s\"/></method><property name=\"p\" type=\"s\"/>"));
}

test "introspection parse frees everything when an allocation fails" {
    const xml =
        \\<node>
        \\  <interface name="a"><method name="M"><arg type="s"/><arg type="u" direction="out"/></method><property name="P" type="s"/></interface>
        \\  <interface name="b"><method name="N"/></interface>
        \\  <interface name="c"/>
        \\</node>
    ;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn parse(allocator: std.mem.Allocator, input: []const u8) !void {
            var parsed = try Introspection.parse(allocator, input);
            parsed.deinit();
        }
    }.parse, .{xml});
}

test "cloned properties own every value and free everything when an allocation fails" {
    const inner: Value = .{ .string = "inner" };
    const entry = [2]Value{ .{ .string = "key" }, .{ .variant = &inner } };
    const source: Properties = .{ .entries = &.{
        .{ .key = "path", .value = .{ .object_path = "/org/example" } },
        .{ .key = "bytes", .value = .{ .bytes = "a\x00" } },
        .{ .key = "list", .value = .{ .array = .{ .element = "(su)", .items = &.{ .{ .structure = &.{ .{ .string = "one" }, .{ .uint32 = 1 } } }, .{ .structure = &.{ .{ .string = "two" }, .{ .uint32 = 2 } } } } } } },
        .{ .key = "dict", .value = .{ .array = .{ .element = "{sv}", .items = &.{.{ .dict_entry = &entry }} } } },
        .{ .key = "number", .value = .{ .int64 = -3 } },
    } };
    const copy = try cloneProperties(std.testing.allocator, source);
    defer freeProperties(std.testing.allocator, copy);
    try std.testing.expectEqualDeep(source, copy);
    try std.testing.expect(copy.entries[0].key.ptr != source.entries[0].key.ptr);
    try std.testing.expectEqualStrings("inner", copy.entries[3].value.lookup("key").?.string);

    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(allocator: std.mem.Allocator, properties: Properties) !void {
            freeProperties(allocator, try cloneProperties(allocator, properties));
        }
    }.run, .{source});
}

pub const Source = struct {
    allocator: std.mem.Allocator,
    loop: *mainloop.MainLoop,
    connection: *Connection,
    watch: u32 = 0,
    timer: u32 = 0,
    backlog: u32 = 0,
    busy: u32 = 0,
    refs: u32 = 1,
    dying: bool = false,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, bus: Bus) !*Source {
        const connection = try Connection.open(allocator, io, environ, bus);
        errdefer connection.close();
        const self = try allocator.create(Source);
        self.* = .{ .allocator = allocator, .loop = loop, .connection = connection };
        connection.source = self;
        self.watch = loop.watch(connection.getFd(), self, readable);
        return self;
    }
    pub fn destroy(self: *Source) void {
        if (self.busy > 0) {
            self.dying = true;
            return;
        }
        self.finalize();
    }
    fn finalize(self: *Source) void {
        self.loop.cancel(&self.watch);
        self.loop.cancel(&self.timer);
        self.loop.cancel(&self.backlog);
        self.connection.source = null;
        self.connection.close();
        self.allocator.destroy(self);
    }
    fn readable(self: *Source, _: i32, condition: u32) bool {
        self.busy += 1;
        var keep = condition & (std.posix.POLL.ERR | std.posix.POLL.HUP) == 0;
        self.connection.readAndDispatch() catch {
            keep = false;
        };
        if (!keep) {
            self.watch = 0;
            self.connection.disconnect();
        }
        return self.leave() and keep;
    }
    fn drain(self: *Source) void {
        self.busy += 1;
        self.connection.dispatchPending() catch self.connection.disconnect();
        _ = self.leave();
    }
    fn leave(self: *Source) bool {
        self.busy -= 1;
        if (self.dying) {
            self.finalize();
            return false;
        }
        self.arm();
        return true;
    }
    fn arm(self: *Source) void {
        self.loop.cancel(&self.timer);
        const remaining = self.connection.timeoutFrom(std.Io.Clock.awake.now(self.connection.io).toMilliseconds()) orelse return;
        self.loop.after(&self.timer, @intCast(@min(remaining + 1, std.math.maxInt(u32))), self, expired);
    }
    fn expired(self: *Source) void {
        self.busy += 1;
        _ = self.connection.expire();
        _ = self.leave();
    }
};

fn sharedBusKey(comptime bus: Bus) []const u8 {
    return "desktop-dbus." ++ @tagName(bus);
}

pub fn acquire(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, bus: Bus) !*Source {
    switch (bus) {
        inline else => |known| {
            const key = comptime sharedBusKey(known);
            if (loop.getShared(Source, key)) |source| if (!source.connection.closed) {
                source.refs += 1;
                return source;
            };
            const source = try Source.open(allocator, io, environ, loop, bus);
            errdefer source.destroy();
            try loop.setShared(key, source);
            return source;
        },
    }
}

pub fn release(source: *Source) void {
    source.refs -= 1;
    if (source.refs > 0) return;
    inline for (comptime std.enums.values(Bus)) |bus| {
        const key = comptime sharedBusKey(bus);
        if (source.loop.getShared(Source, key) == source) source.loop.removeShared(key);
    }
    source.destroy();
}
