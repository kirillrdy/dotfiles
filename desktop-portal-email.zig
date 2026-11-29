//! Compose mail through the configured mailto handler, without a portal backend.
const std = @import("std");
const linux = std.os.linux;
const files = @import("desktop-paths.zig");

const portal_options = @import("desktop-portal-options.zig");
const Options = portal_options.Options(error.InvalidEmailOption);
const option = Options.get;
const dbus = @import("dbus");
// The HTML email input syntax used by the public portal, including single-label
// domains. Quoted mailboxes and display-name forms are not part of this syntax.
fn validAddress(address: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, address, '@') orelse return false;
    if (at == 0) return false;
    for (address[0..at]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", ch) == null) return false;
    }
    var labels = std.mem.splitScalar(u8, address[at + 1 ..], '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or !std.ascii.isAlphanumeric(label[0]) or !std.ascii.isAlphanumeric(label[label.len - 1])) return false;
        for (label) |ch| if (!std.ascii.isAlphanumeric(ch) and ch != '-') return false;
    }
    return true;
}
const Uri = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    fn append(self: *Uri, value: []const u8) !void {
        try self.bytes.appendSlice(self.allocator, value);
    }
    fn escaped(self: *Uri, value: []const u8, address: bool) !void {
        const hex = "0123456789ABCDEF";
        for (value) |ch| {
            if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~", ch) != null or (address and ch == '@')) {
                try self.bytes.append(self.allocator, ch);
            } else try self.append(&.{ '%', hex[ch >> 4], hex[ch & 15] });
        }
    }
    fn recipient(self: *Uri, address: []const u8) !void {
        if (!validAddress(address)) return error.InvalidEmailAddress;
        try self.escaped(address, true);
    }
    fn recipients(self: *Uri, values: dbus.Value, comma: bool) !void {
        for (values.array.items, 0..) |value, index| {
            if (comma or index > 0) try self.append(",");
            try self.recipient(value.string);
        }
    }
};

fn fileStat(fd: c_int) !linux.Statx {
    var result: linux.Statx = undefined;
    if (linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .INO = true }, &result) != 0 or !result.mask.TYPE or !result.mask.INO) return error.InvalidAttachment;
    return result;
}

/// `handle` is a descriptor number that must be one of the message's `descriptors`.
fn attachmentUri(allocator: std.mem.Allocator, descriptors: []const i32, handle: c_int) ![:0]const u8 {
    if (descriptors.len == 0) return error.MissingFileDescriptor;
    if (std.mem.indexOfScalar(i32, descriptors, handle) == null) return error.InvalidFileDescriptor;
    const fd_rc = linux.fcntl(handle, linux.F.DUPFD_CLOEXEC, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return error.InvalidFileDescriptor;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);
    const original = try fileStat(fd);
    if (original.mode & linux.S.IFMT != linux.S.IFREG) return error.InvalidAttachment;
    var buffer: [64]u8 = undefined;
    const proc_path = try std.fmt.bufPrintSentinel(&buffer, "/proc/self/fd/{d}", .{fd}, 0);
    const filename = files.readLink(allocator, proc_path) catch return error.InvalidAttachment;
    defer allocator.free(filename);
    if (!std.mem.startsWith(u8, filename, "/")) return error.InvalidAttachment;
    // The mail client opens this path later. Require an existing readable file
    // referring to the passed descriptor, rather than an anonymous/deleted fd.
    const reopened_rc = linux.open(filename, .{ .CLOEXEC = true, .NONBLOCK = true }, 0);
    if (linux.errno(reopened_rc) != .SUCCESS) return error.InvalidAttachment;
    const reopened: linux.fd_t = @intCast(reopened_rc);
    defer _ = linux.close(reopened);
    const current = try fileStat(reopened);
    if (current.dev_major != original.dev_major or current.dev_minor != original.dev_minor or current.ino != original.ino) return error.InvalidAttachment;
    return files.fileUri(allocator, filename);
}

pub fn composeUri(allocator: std.mem.Allocator, options: portal_options.Dict, descriptors: []const i32) ![:0]const u8 {
    var uri = Uri{ .allocator = allocator };
    defer uri.bytes.deinit(allocator);
    try uri.append("mailto:");
    const address = try option(options, "address", "s");
    if (address) |value| try uri.recipient(value.string);
    const addresses = try option(options, "addresses", "as");
    if (addresses != null) try uri.recipients(addresses.?, address != null);
    try uri.append("?");
    for ([_][]const u8{ "cc", "bcc" }) |key| {
        const values = try option(options, key, "as");
        if (values != null) {
            try uri.append(key);
            try uri.append("=");
            try uri.recipients(values.?, false);
            try uri.append("&");
        }
    }
    for ([_][]const u8{ "subject", "body" }) |key| {
        const value = try option(options, key, "s");
        try uri.append(key);
        try uri.append("=");
        if (value != null) {
            const content = value.?.string;
            if (std.mem.eql(u8, key, "subject")) {
                if (std.mem.indexOfAny(u8, content, "\r\n") != null or try std.unicode.utf8CountCodepoints(content) > 200) return error.InvalidEmailSubject;
            }
            try uri.escaped(content, false);
        }
        if (std.mem.eql(u8, key, "subject")) try uri.append("&");
    }
    const attachments = try option(options, "attachment_fds", "ah");
    if (attachments) |list| {
        for (list.array.items) |value| {
            const file_uri = try attachmentUri(allocator, descriptors, value.fd);
            defer allocator.free(file_uri);
            try uri.append("&attachment=");
            try uri.escaped(file_uri, false);
        }
    }
    return allocator.dupeSentinel(u8, uri.bytes.items, 0);
}

/// The xdg-activation token the mail client should start with, if the caller gave one.
pub fn activationToken(options: portal_options.Dict) !?[]const u8 {
    return Options.string(options, "activation_token");
}

fn strings(comptime items: []const []const u8) dbus.Value {
    comptime var values: [items.len]dbus.Value = undefined;
    inline for (items, 0..) |item, i| values[i] = .{ .string = item };
    const final = values;
    return .{ .array = .{ .element = "s", .items = &final } };
}
fn one(comptime key: []const u8, comptime value: dbus.Value) portal_options.Dict {
    return comptime .{ .entries = &.{.{ .key = key, .value = value }} };
}
test "email URI escapes recipients and Unicode headers independently" {
    const options: portal_options.Dict = .{ .entries = &.{
        .{ .key = "address", .value = .{ .string = "a+b@example.org" } },
        .{ .key = "addresses", .value = strings(&.{"local@host"}) },
        .{ .key = "cc", .value = strings(&.{"c&d@example.org"}) },
        .{ .key = "bcc", .value = strings(&.{"hidden@example.org"}) },
        .{ .key = "subject", .value = .{ .string = "日本語 &bcc=extra" } },
        .{ .key = "body", .value = .{ .string = "first\nsecond?body=other" } },
    } };
    const uri = try composeUri(std.testing.allocator, options, &.{});
    defer std.testing.allocator.free(uri);
    try std.testing.expectEqualStrings("mailto:a%2Bb@example.org,local@host?cc=c%26d@example.org&bcc=hidden@example.org&subject=%E6%97%A5%E6%9C%AC%E8%AA%9E%20%26bcc%3Dextra&body=first%0Asecond%3Fbody%3Dother", uri);
}
test "email rejects invalid recipients, subjects and typed options" {
    for ([_]portal_options.Dict{ one("address", .{ .string = "Name <a@b>" }), one("cc", strings(&.{ "a@b", "bad@-host" })), one("bcc", strings(&.{"a@host..org"})) }) |options| {
        try std.testing.expectError(error.InvalidEmailAddress, composeUri(std.testing.allocator, options, &.{}));
    }
    inline for ([_][]const u8{ "first\nsecond", "first\rsecond" }) |subject| {
        try std.testing.expectError(error.InvalidEmailSubject, composeUri(std.testing.allocator, one("subject", .{ .string = subject }), &.{}));
    }
    try std.testing.expectError(error.InvalidEmailOption, composeUri(std.testing.allocator, one("addresses", .{ .string = "a@b" }), &.{}));
    const missing = one("attachment_fds", .{ .array = .{ .element = "h", .items = &.{.{ .fd = 0 }} } });
    try std.testing.expectError(error.MissingFileDescriptor, composeUri(std.testing.allocator, missing, &.{}));
}
