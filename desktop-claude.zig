//! Claude allowance data using Claude Code's existing OAuth login. The token is
//! only read; Claude Code itself owns refreshing and rotating it.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const env = @import("desktop-env");
const datetime = @import("desktop-datetime.zig");
const usage = @import("desktop-usage.zig");
const Zone = datetime.Zone;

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

/// Mirrors Claude Code: honour Retry-After, else wait 5 minutes, never over an hour.
pub fn backoffSeconds(retry_after: ?u32) i64 {
    const seconds: i64 = retry_after orelse 0;
    return @min(if (seconds > 0) seconds else 300, 3600);
}

fn unavailable(message: []const u8) usage.Report {
    return usage.unavailable("Claude", message);
}

/// Shows the last good report while rate limited, so a 429 does not blank
/// the widget; without one, explains when the next request will be made.
pub fn rateLimited(a: std.mem.Allocator, zone: *const Zone, previous: ?usage.Report, until: i64) !usage.Report {
    var report = previous orelse return unavailable(try std.fmt.allocPrint(a, "Claude usage is rate limited; retrying at {s}", .{try usage.localTime(a, zone, until, "%H:%M")}));
    report.retry_at = until;
    return report;
}

// Only touched from the collector's worker, which runs one Claude fetch at a time.
var backoff_until: i64 = 0;
var last: ?usage.Report = null;

pub fn read(a: std.mem.Allocator, io: std.Io, environ: *Environment, zone: *const Zone) usage.Report {
    return fetch(a, io, environ, zone) catch unavailable("Claude usage is unavailable; check login and network");
}
fn fetch(a: std.mem.Allocator, io: std.Io, environ: *Environment, zone: *const Zone) !usage.Report {
    // Manual refreshes land here too, so they also respect the back-off.
    const now = std.Io.Clock.real.now(io).toSeconds();
    if (now < backoff_until) return rateLimited(a, zone, last, backoff_until);
    const dir = environ.get("CLAUDE_CONFIG_DIR") orelse try std.fmt.allocPrint(a, "{s}/.claude", .{environ.get("HOME") orelse return error.NoHome});
    const path = try std.fmt.allocPrint(a, "{s}/.credentials.json", .{dir});
    const raw = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(4 * 1024 * 1024)) catch return unavailable("Sign in with claude to see account usage");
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
    if (status == 429) {
        backoff_until = now + backoffSeconds(response.retry_after);
        return rateLimited(a, zone, last, backoff_until);
    }
    if (status != 200) return unavailable(try std.fmt.allocPrint(a, "Claude usage service returned HTTP {d}", .{status}));
    const report: usage.Report = .{ .name = "Claude", .windows = parseUsage(try usage.parseJson(a, response.body)), .checked = now };
    if (report.windows[0] != null or report.windows[1] != null) last = report;
    return report;
}
