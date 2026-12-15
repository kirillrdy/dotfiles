//! The element scanner behind D-Bus introspection data and Wayland protocol files.
const std = @import("std");

pub const Tag = struct {
    name: []const u8,
    attributes: []const u8,
    start: usize,
    closing: bool,
    self_closing: bool,

    pub fn attribute(self: Tag, key: []const u8) ?[]const u8 {
        var rest = self.attributes;
        while (true) {
            rest = std.mem.trimStart(u8, rest, " \t\r\n");
            const eq = std.mem.indexOfScalar(u8, rest, '=') orelse return null;
            const name = std.mem.trim(u8, rest[0..eq], " \t\r\n");
            const after = std.mem.trimStart(u8, rest[eq + 1 ..], " \t\r\n");
            if (after.len == 0 or (after[0] != '"' and after[0] != '\'')) return null;
            const close = std.mem.indexOfScalarPos(u8, after, 1, after[0]) orelse return null;
            if (std.mem.eql(u8, name, key)) return after[1..close];
            rest = after[close + 1 ..];
        }
    }
};

pub const Scanner = struct {
    xml: []const u8,
    position: usize = 0,

    pub fn next(self: *Scanner) error{InvalidXml}!?Tag {
        const xml = self.xml;
        while (std.mem.indexOfScalarPos(u8, xml, self.position, '<')) |start| {
            const terminator = if (std.mem.startsWith(u8, xml[start..], "<!--")) "-->" else if (std.mem.startsWith(u8, xml[start..], "<![CDATA[")) "]]>" else ">";
            const end = std.mem.indexOfPos(u8, xml, start, terminator) orelse return error.InvalidXml;
            self.position = end + terminator.len;
            if (xml[start + 1] == '?' or xml[start + 1] == '!') continue;
            const closing = xml[start + 1] == '/';
            var tag = std.mem.trim(u8, xml[start + 1 + @intFromBool(closing) .. end], " \t\r\n");
            const self_closing = tag.len > 0 and tag[tag.len - 1] == '/';
            if (self_closing) tag = std.mem.trimEnd(u8, tag[0 .. tag.len - 1], " \t\r\n");
            const name_end = std.mem.indexOfAny(u8, tag, " \t\r\n") orelse tag.len;
            return .{ .name = tag[0..name_end], .attributes = tag[name_end..], .start = start, .closing = closing, .self_closing = self_closing };
        }
        return null;
    }
};
