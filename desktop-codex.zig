//! Codex allowance data using the existing login. Credentials stay in memory.
const std = @import("std");
const usage = @import("desktop-usage.zig");

fn unavailable(message: []const u8) usage.Report {
    return usage.unavailable("Codex", message);
}

/// Reads `rate_limit.{primary,secondary}_window` from the usage response.
pub fn parseUsage(data: std.json.Value) [2]?usage.Window {
    const limits = usage.jsonGet(data, "rate_limit");
    var windows: [2]?usage.Window = .{ null, null };
    for (&windows, [_][]const u8{ "primary_window", "secondary_window" }) |*window, key| {
        const source = usage.jsonGet(limits, key);
        const used = usage.jsonNumber(usage.jsonGet(source, "used_percent")) orelse continue;
        window.* = .{ .used = used, .reset_at = usage.stamp(usage.jsonGet(source, "reset_at")) };
    }
    return windows;
}

pub fn read(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) usage.Report {
    return fetch(allocator, io, environ) catch unavailable("Codex usage is unavailable; check login and network");
}
fn fetch(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !usage.Report {
    const dir = environ.get("CODEX_HOME") orelse try std.fmt.allocPrint(allocator, "{s}/.codex", .{environ.get("HOME") orelse return error.NoHome});
    const auth = try usage.parseJson(allocator, try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(allocator, "{s}/auth.json", .{dir}), allocator, .limited(4 * 1024 * 1024)));
    const nested = usage.jsonGet(auth, "tokens");
    const tokens = if (nested == .object) nested else auth;
    const token = usage.jsonString(usage.jsonGet(tokens, "access_token"));
    if (token.len == 0) return unavailable("Sign in with codex login to see account usage");
    const account = usage.jsonString(usage.jsonGet(tokens, "account_id"));
    if (std.mem.indexOfAny(u8, account, "\r\n") != null) return error.InvalidAccount;
    const headers = [_]std.http.Header{
        try usage.bearerHeader(allocator, token),
        .{ .name = "ChatGPT-Account-Id", .value = account },
    };
    const response = try usage.fetch(allocator, io, environ, .{
        .url = "https://chatgpt.com/backend-api/wham/usage",
        .headers = headers[0..if (account.len > 0) 2 else 1],
    });
    defer allocator.free(response.body);
    if (try usage.statusError(allocator, "Codex", response.status, "Codex login needs refreshing; run codex login")) |report| return report;
    return .{ .name = "Codex", .windows = parseUsage(try usage.parseJson(allocator, response.body)) };
}
