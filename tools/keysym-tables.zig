//! Generate keysym name and Unicode tables for desktop-xkb.zig from
//! xkbcommon-keysyms.h: the names xkbcommon accepts and writes in keymaps.
//! It is read as data; nothing from xkbcommon is linked.
//! Usage: keysym-tables OUTPUT xkbcommon-keysyms.h
const std = @import("std");

const Name = struct { name: []const u8, keysym: u32 };
const Pair = struct { keysym: u32, cp: u32 };

fn lessName(_: void, x: Name, y: Name) bool {
    return std.mem.lessThan(u8, x.name, y.name);
}
fn lessPair(_: void, x: Pair, y: Pair) bool {
    return x.keysym < y.keysym;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(allocator);
    defer allocator.free(args);
    if (args.len != 3) return error.Usage;
    const cwd = std.Io.Dir.cwd();
    var names: std.ArrayList(Name) = .empty;
    defer names.deinit(allocator);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    var unicode: std.ArrayList(Pair) = .empty;
    defer unicode.deinit(allocator);
    var mapped: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer mapped.deinit(allocator);
    const text = try cwd.readFileAlloc(io, args[2], allocator, .limited(4 << 20));
    defer allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "#define")) continue;
        var fields = std.mem.tokenizeAny(u8, line["#define".len..], " \t");
        const macro = fields.next() orelse continue;
        const value = fields.next() orelse continue;
        if (!std.mem.startsWith(u8, macro, "XKB_KEY_") or !std.mem.startsWith(u8, value, "0x")) continue;
        const keysym = std.fmt.parseInt(u32, value[2..], 16) catch continue;
        const name = macro["XKB_KEY_".len..];
        if (!(try seen.getOrPut(allocator, name)).found_existing) try names.append(allocator, .{ .name = name, .keysym = keysym });
        const marker = std.mem.indexOf(u8, line, "U+") orelse continue;
        var end = marker + 2;
        while (end < line.len and std.ascii.isHex(line[end])) end += 1;
        var cp = std.fmt.parseInt(u32, line[marker + 2 .. end], 16) catch continue;
        if (keysym == 0xabc) cp = 0x27e8;
        if (keysym == 0xabe) cp = 0x27e9;
        if ((keysym >= 0x20 and keysym <= 0x7e) or (keysym >= 0xa0 and keysym <= 0xff) or keysym >= 0x01000000) continue;
        if (!(try mapped.getOrPut(allocator, keysym)).found_existing) try unicode.append(allocator, .{ .keysym = keysym, .cp = cp });
    }
    std.mem.sort(Name, names.items, {}, lessName);
    std.mem.sort(Pair, unicode.items, {}, lessPair);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "// Generated from xkbcommon-keysyms.h by tools/keysym-tables.zig. Do not edit.\n");
    try out.appendSlice(allocator, "pub const Name = struct { name: []const u8, keysym: u32 };\n");
    try out.appendSlice(allocator, "pub const Pair = struct { keysym: u32, cp: u21 };\n");
    try out.appendSlice(allocator, "/// Sorted by name.\npub const names = [_]Name{\n");
    for (names.items) |entry| try out.print(allocator, "    .{{ .name = \"{s}\", .keysym = 0x{x} }},\n", .{ entry.name, entry.keysym });
    try out.appendSlice(allocator, "};\n/// Legacy keysyms and their characters, sorted by keysym.\npub const unicode = [_]Pair{\n");
    for (unicode.items) |entry| try out.print(allocator, "    .{{ .keysym = 0x{x}, .cp = 0x{x} }},\n", .{ entry.keysym, entry.cp });
    try out.appendSlice(allocator, "};\n");
    try cwd.writeFile(io, .{ .sub_path = args[1], .data = out.items });
}
