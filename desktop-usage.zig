//! Allowance usage shared by the Codex, Claude, and Antigravity panel indicators.
//! Providers parse their service's response into a `Report`;
//! `update` renders it as remaining budget for the panel and popup.
const std = @import("std");
const panel = @import("desktop-panel-data.zig");
const datetime = @import("desktop-datetime.zig");
const Zone = datetime.Zone;

const FetchResponse = struct { status: std.http.Status, body: []u8 };
const FetchOptions = struct {
    url: []const u8,
    headers: []const std.http.Header = &.{},
    user_agent: []const u8 = "codex-cli",
    /// Sent as a POST body when set; otherwise the request is a bodiless GET.
    body: ?[]const u8 = null,
};

pub fn fetch(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, options: FetchOptions) !FetchResponse {
    var proxy_arena = std.heap.ArenaAllocator.init(allocator);
    defer proxy_arena.deinit();
    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();
    try client.initDefaultProxies(proxy_arena.allocator(), environ);
    const uri = try std.Uri.parse(options.url);
    var req = try client.request(if (options.body == null) .GET else .POST, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .user_agent = .{ .override = options.user_agent },
            .accept_encoding = .{ .override = "identity" },
        },
        // Redirects are disabled, so credentials remain on the original URL.
        .extra_headers = options.headers,
    });
    defer req.deinit();
    if (options.body) |body| {
        req.transfer_encoding = .{ .content_length = body.len };
        var body_writer = try req.sendBodyUnflushed(&.{});
        try body_writer.writer.writeAll(body);
        try body_writer.end();
        try req.connection.?.flush();
    } else try req.sendBodiless();
    var response = try req.receiveHead(&.{});
    if (response.head.content_encoding != .identity) return error.UnsupportedEncoding;
    var transfer_buffer: [4096]u8 = undefined;
    const body = try response.reader(&transfer_buffer).allocRemaining(allocator, .limited(1024 * 1024));
    return .{ .status = response.head.status, .body = body };
}

pub const Window = struct { used: f64, reset_at: ?i64 = null };
pub const Report = struct {
    name: []const u8,
    windows: [2]?Window = .{ null, null },
    /// Explains why usage cannot be shown; becomes the tooltip and popup error.
    @"error": []const u8 = "",
};

pub fn unavailable(name: []const u8, message: []const u8) Report {
    return .{ .name = name, .@"error" = message };
}

/// The report for a usage response other than HTTP 200, or null for 200.
/// A rejected login (401 or 403) shows `relogin`.
pub fn statusError(allocator: std.mem.Allocator, name: []const u8, status: std.http.Status, relogin: []const u8) !?Report {
    const code = @backingInt(status);
    if (code == 200) return null;
    if (code == 401 or code == 403) return unavailable(name, relogin);
    return unavailable(name, try std.fmt.allocPrint(allocator, "{s} usage service returned HTTP {d}", .{ name, code }));
}

/// Validates a bearer token against header injection and formats an Authorization header.
pub fn bearerHeader(allocator: std.mem.Allocator, token: []const u8) !std.http.Header {
    if (std.mem.indexOfAny(u8, token, "\r\n") != null) return error.InvalidToken;
    return .{ .name = "Authorization", .value = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token}) };
}

/// Accepts JSON epoch seconds within a range that converts and formats safely.
pub fn stamp(value: std.json.Value) ?i64 {
    const n = jsonNumber(value) orelse return null;
    return if (@abs(n) < 1e12) @intFromFloat(n) else null;
}
pub fn jsonNumber(v: std.json.Value) ?f64 {
    const n: f64 = switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => return null,
    };
    return if (std.math.isFinite(n)) n else null;
}
pub fn jsonGet(o: std.json.Value, key: []const u8) std.json.Value {
    return if (o == .object) o.object.get(key) orelse .null else .null;
}
pub fn jsonString(v: std.json.Value) []const u8 {
    return if (v == .string) v.string else "";
}
pub fn parseJson(allocator: std.mem.Allocator, s: []const u8) !std.json.Value {
    return (try std.json.parseFromSlice(std.json.Value, allocator, s, .{ .allocate = .alloc_always })).value;
}
pub fn localTime(allocator: std.mem.Allocator, zone: *const Zone, unix_time: i64, comptime format: [:0]const u8) ![]const u8 {
    const value = @import("desktop-datetime.zig").DateTime.fromUnix(zone, unix_time) catch return error.InvalidTime;
    var buffer: [128]u8 = undefined;
    return allocator.dupe(u8, value.format(&buffer, format) catch return error.InvalidTime);
}

pub fn resetText(allocator: std.mem.Allocator, reset_at: ?i64, now: i64) ![]const u8 {
    const reset = reset_at orelse return "Resets: —";
    const m: u64 = @intCast(@max(0, @divFloor(reset - now, 60)));
    if (m >= 1440) return std.fmt.allocPrint(allocator, "Resets in {d}d {d}h", .{ m / 1440, m / 60 % 24 });
    if (m >= 60) return std.fmt.allocPrint(allocator, "Resets in {d}h {d}m", .{ m / 60, m % 60 });
    return if (m > 0) std.fmt.allocPrint(allocator, "Resets in {d}m", .{m}) else "Resets in now";
}

/// Length of the 5h and 7d windows in seconds.
const periods = [2]i64{ 5 * 3600, 7 * 86400 };

/// The remaining percentage expected if usage were spread evenly until the reset.
pub fn pace(reset_at: ?i64, now: i64, period: i64) ?f64 {
    const reset = reset_at orelse return null;
    const left: f64 = @floatFromInt(reset - now);
    return std.math.clamp(left / @as(f64, @floatFromInt(period)) * 100, 0, 100);
}

/// Times in tooltips are shown in `zone`.
pub fn update(allocator: std.mem.Allocator, zone: *const Zone, report: Report, icon: []const u8, now: i64) !panel.Update {
    const items = try allocator.alloc(panel.Item, 1);
    items[0] = .{ .icon = icon, .text = "—" };
    if (report.@"error".len != 0 or (report.windows[0] == null and report.windows[1] == null)) {
        const message = if (report.@"error".len != 0) report.@"error" else try std.fmt.allocPrint(allocator, "{s} usage is unavailable", .{report.name});
        return .{ .items = items, .tooltip = message, .@"error" = message };
    }
    const windows = try allocator.alloc(panel.Window, 2);
    var tooltip = std.array_list.Managed(u8).init(allocator);
    try tooltip.appendSlice(try std.fmt.allocPrint(allocator, "{s} allowance remaining", .{report.name}));
    for (report.windows, [_][]const u8{ "5h", "7d" }, windows, 0..) |source, label, *window, i| {
        const w = source orelse {
            window.* = .{};
            continue;
        };
        const left = 100 - std.math.clamp(w.used, 0, 100);
        const expected = pace(w.reset_at, now, periods[i]);
        window.* = .{ .percent = left, .reset = try resetText(allocator, w.reset_at, now), .pace = expected };
        if (i == 0) items[0].text = try std.fmt.allocPrint(allocator, "{d:.0}%", .{left});
        try tooltip.appendSlice(try std.fmt.allocPrint(allocator, "\n{s}: {d:.0}% remaining", .{ label, left }));
        if (w.reset_at) |reset| try tooltip.appendSlice(localTime(allocator, zone, reset, ", resets %a %H:%M") catch "");
        if (expected) |target| {
            const difference = left - target;
            try tooltip.appendSlice(if (@round(difference) == 0) "\n    on pace" else try std.fmt.allocPrint(allocator, "\n    {d:.0} points {s} pace", .{ @abs(difference), if (difference > 0) "ahead of" else "behind" }));
        }
    }
    const checked = try localTime(allocator, zone, now, "Checked: %H:%M:%S");
    return .{ .items = items, .tooltip = try tooltip.toOwnedSlice(), .windows = windows, .checked = checked };
}

/// Fixed usage for screenshots and demos.
pub fn demo(now: i64) Report {
    return .{ .name = "Codex", .windows = .{
        .{ .used = 46, .reset_at = now + 2 * 3600 + 15 * 60 },
        .{ .used = 7, .reset_at = now + 4 * 86400 + 8 * 3600 },
    } };
}

/// Codex allowance data using the existing login. Credentials stay in memory.
pub const codex = struct {
    /// Reads `rate_limit.{primary,secondary}_window` from the usage response.
    pub fn parseUsage(data: std.json.Value) [2]?Window {
        const limits = jsonGet(data, "rate_limit");
        var windows: [2]?Window = .{ null, null };
        for (&windows, [_][]const u8{ "primary_window", "secondary_window" }) |*window, key| {
            const source = jsonGet(limits, key);
            const used = jsonNumber(jsonGet(source, "used_percent")) orelse continue;
            window.* = .{ .used = used, .reset_at = stamp(jsonGet(source, "reset_at")) };
        }
        return windows;
    }

    pub fn read(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) Report {
        return fetchCodex(allocator, io, environ) catch unavailable("Codex", "Codex usage is unavailable; check login and network");
    }

    fn fetchCodex(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !Report {
        const dir = environ.get("CODEX_HOME") orelse try std.fmt.allocPrint(allocator, "{s}/.codex", .{environ.get("HOME") orelse return error.NoHome});
        const auth = try parseJson(allocator, try std.Io.Dir.cwd().readFileAlloc(io, try std.fmt.allocPrint(allocator, "{s}/auth.json", .{dir}), allocator, .limited(4 * 1024 * 1024)));
        const nested = jsonGet(auth, "tokens");
        const tokens = if (nested == .object) nested else auth;
        const token = jsonString(jsonGet(tokens, "access_token"));
        if (token.len == 0) return unavailable("Codex", "Sign in with codex login to see account usage");
        const account = jsonString(jsonGet(tokens, "account_id"));
        if (std.mem.indexOfAny(u8, account, "\r\n") != null) return error.InvalidAccount;
        const headers = [_]std.http.Header{
            try bearerHeader(allocator, token),
            .{ .name = "ChatGPT-Account-Id", .value = account },
        };
        const response = try fetch(allocator, io, environ, .{
            .url = "https://chatgpt.com/backend-api/wham/usage",
            .headers = headers[0..if (account.len > 0) 2 else 1],
        });
        defer allocator.free(response.body);
        if (try statusError(allocator, "Codex", response.status, "Codex login needs refreshing; run codex login")) |report| return report;
        return .{ .name = "Codex", .windows = parseUsage(try parseJson(allocator, response.body)) };
    }
};

/// Claude allowance data using Claude Code's existing OAuth login. The token is
/// only read; Claude Code itself owns refreshing and rotating it.
pub const claude = struct {
    /// Reads the OAuth usage response. A null window means no usage has started it
    /// yet; at least one window object is required so an unexpected response is
    /// not shown as a full budget.
    pub fn parseUsage(data: std.json.Value) [2]?Window {
        const keys = [_][]const u8{ "five_hour", "seven_day" };
        var windows: [2]?Window = .{ null, null };
        if (jsonGet(data, keys[0]) != .object and jsonGet(data, keys[1]) != .object) return windows;
        for (&windows, keys) |*window, key| {
            const source = jsonGet(data, key);
            const utilization = jsonGet(source, "utilization");
            const used = if (source == .null or (source == .object and utilization == .null)) 0 else jsonNumber(utilization) orelse continue;
            window.* = .{ .used = used, .reset_at = datetime.parseTimestamp(jsonString(jsonGet(source, "resets_at"))) };
        }
        return windows;
    }

    pub fn read(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) Report {
        return fetchClaude(allocator, io, environ) catch unavailable("Claude", "Claude usage is unavailable; check login and network");
    }

    fn fetchClaude(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !Report {
        const now = std.Io.Clock.real.now(io).toSeconds();
        const dir = environ.get("CLAUDE_CONFIG_DIR") orelse try std.fmt.allocPrint(allocator, "{s}/.claude", .{environ.get("HOME") orelse return error.NoHome});
        const path = try std.fmt.allocPrint(allocator, "{s}/.credentials.json", .{dir});
        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024)) catch
            (if (@import("builtin").os.tag.isDarwin()) keychain(allocator, io) else null) orelse return unavailable("Claude", "Sign in with claude to see account usage");
        const oauth = jsonGet(try parseJson(allocator, raw), "claudeAiOauth");
        const token = jsonString(jsonGet(oauth, "accessToken"));
        if (token.len == 0) return unavailable("Claude", "Sign in with claude to see account usage");
        if (jsonNumber(jsonGet(oauth, "expiresAt"))) |expires| {
            if (expires / 1000 < @as(f64, @floatFromInt(now))) return unavailable("Claude", "Claude login expired; run claude to refresh it");
        }
        const headers = [_]std.http.Header{
            try bearerHeader(allocator, token),
            .{ .name = "anthropic-beta", .value = "oauth-2025-04-20" },
        };
        const response = try fetch(allocator, io, environ, .{
            .url = "https://api.anthropic.com/api/oauth/usage",
            .headers = &headers,
            .user_agent = "claude-code",
        });
        defer allocator.free(response.body);
        if (try statusError(allocator, "Claude", response.status, "Claude login needs refreshing; run claude")) |report| return report;
        return .{ .name = "Claude", .windows = parseUsage(try parseJson(allocator, response.body)) };
    }

    /// On macOS Claude Code keeps the same JSON in the login keychain instead of a file.
    fn keychain(allocator: std.mem.Allocator, io: std.Io) ?[]const u8 {
        const result = std.process.run(allocator, io, .{
            .argv = &.{ "/usr/bin/security", "find-generic-password", "-s", "Claude Code-credentials", "-w" },
            .stdout_limit = .limited(4 * 1024 * 1024),
            .stderr_limit = .limited(64 * 1024),
        }) catch return null;
        allocator.free(result.stderr);
        if (!result.term.success()) {
            allocator.free(result.stdout);
            return null;
        }
        return result.stdout;
    }
};

test "pace marks the remaining share expected from even usage until the reset" {
    const now: i64 = 1_000_000;
    // 2h15m left of a 5h window: spending evenly leaves 45%.
    try std.testing.expectApproxEqAbs(@as(f64, 45), pace(now + 2 * 3600 + 15 * 60, now, periods[0]).?, 1e-9);
    try std.testing.expectEqual(@as(?f64, null), pace(null, now, periods[0]));
    // Past resets and clock skew stay within the bar.
    try std.testing.expectEqual(@as(f64, 0), pace(now - 60, now, periods[1]).?);
    try std.testing.expectEqual(@as(f64, 100), pace(now + 8 * 86400, now, periods[1]).?);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const result = try update(arena.allocator(), &Zone.utc, demo(now), "icon", now);
    // The demo has 54% left with 45% expected (ahead) and 93% left with ~62% expected.
    try std.testing.expectApproxEqAbs(@as(f64, 45), result.windows[0].pace.?, 1e-9);
    try std.testing.expect(std.mem.indexOf(u8, result.tooltip, "9 points ahead of pace") != null);
}
