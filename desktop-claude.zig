//! Claude allowance data using Claude Code's existing OAuth login. The token is
//! only read; Claude Code itself owns refreshing and rotating it.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const datetime = @import("desktop-datetime.zig");
const usage = @import("desktop-usage.zig");

/// Reads the OAuth usage response. A null window means no usage has started it
/// yet; at least one window object is required so an unexpected response is
/// not shown as a full budget.
pub fn parseUsage(data: std.json.Value) [2]?usage.Window {
    const keys = [_][]const u8{ "five_hour", "seven_day" };
    var windows: [2]?usage.Window = .{ null, null };
    if (usage.jsonGet(data, keys[0]) != .object and usage.jsonGet(data, keys[1]) != .object) return windows;
    for (&windows, keys) |*window, key| {
        const source = usage.jsonGet(data, key);
        const utilization = usage.jsonGet(source, "utilization");
        const used = if (source == .null or (source == .object and utilization == .null)) 0 else usage.jsonNumber(utilization) orelse continue;
        window.* = .{ .used = used, .reset_at = datetime.parseTimestamp(usage.jsonString(usage.jsonGet(source, "resets_at"))) };
    }
    return windows;
}

fn unavailable(message: []const u8) usage.Report {
    return usage.unavailable("Claude", message);
}

pub fn read(a: std.mem.Allocator, io: std.Io, environ: *Environment) usage.Report {
    return fetch(a, io, environ) catch unavailable("Claude usage is unavailable; check login and network");
}
fn fetch(a: std.mem.Allocator, io: std.Io, environ: *Environment) !usage.Report {
    const now = std.Io.Clock.real.now(io).toSeconds();
    const dir = environ.get("CLAUDE_CONFIG_DIR") orelse try std.fmt.allocPrint(a, "{s}/.claude", .{environ.get("HOME") orelse return error.NoHome});
    const path = try std.fmt.allocPrint(a, "{s}/.credentials.json", .{dir});
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 * 1024 * 1024)) catch
        (if (@import("builtin").os.tag.isDarwin()) keychain(a, io) else null) orelse return unavailable("Sign in with claude to see account usage");
    const oauth = usage.jsonGet(try usage.parseJson(a, raw), "claudeAiOauth");
    const token = usage.jsonString(usage.jsonGet(oauth, "accessToken"));
    if (token.len == 0) return unavailable("Sign in with claude to see account usage");
    if (usage.jsonNumber(usage.jsonGet(oauth, "expiresAt"))) |expires| {
        if (expires / 1000 < @as(f64, @floatFromInt(now))) return unavailable("Claude login expired; run claude to refresh it");
    }
    const headers = [_]std.http.Header{
        try usage.bearerHeader(a, token),
        .{ .name = "anthropic-beta", .value = "oauth-2025-04-20" },
    };
    const response = try usage.fetch(a, io, environ, .{
        .url = "https://api.anthropic.com/api/oauth/usage",
        .headers = &headers,
        .user_agent = "claude-code",
    });
    defer a.free(response.body);
    const status = @backingInt(response.status);
    if (status == 401 or status == 403) return unavailable("Claude login needs refreshing; run claude");
    if (status != 200) return unavailable(try std.fmt.allocPrint(a, "Claude usage service returned HTTP {d}", .{status}));
    return .{ .name = "Claude", .windows = parseUsage(try usage.parseJson(a, response.body)) };
}

/// On macOS Claude Code keeps the same JSON in the login keychain instead of a file.
fn keychain(a: std.mem.Allocator, io: std.Io) ?[]const u8 {
    const result = std.process.run(a, io, .{
        .argv = &.{ "/usr/bin/security", "find-generic-password", "-s", "Claude Code-credentials", "-w" },
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024),
    }) catch return null;
    a.free(result.stderr);
    if (!result.term.success()) {
        a.free(result.stdout);
        return null;
    }
    return result.stdout;
}
