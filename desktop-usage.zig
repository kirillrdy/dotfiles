//! Allowance usage shared by the Claude and Antigravity panel indicators.
//! Providers parse their service's response into a `Report`;
//! `update` renders it as remaining budget for the panel and popup.
const std = @import("std");
const dbus = @import("dbus");
const panel = @import("desktop-panel-data.zig");
const datetime = @import("desktop-datetime.zig");
const Zone = datetime.Zone;

const FetchResponse = struct { status: std.http.Status, body: []u8 };
const FetchOptions = struct {
    url: []const u8,
    headers: []const std.http.Header,
    user_agent: []const u8,
    body: ?[]const u8 = null,
};

pub fn fetch(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, options: FetchOptions) !FetchResponse {
    var client = std.http.Client{ .allocator = allocator, .io = io };
    defer client.deinit();
    // The client never frees the proxies it is given.
    defer for ([_]?*std.http.Client.Proxy{ client.http_proxy, client.https_proxy }) |entry| if (entry) |proxy| {
        if (proxy.authorization) |authorization| allocator.free(authorization);
        allocator.free(proxy.host.bytes);
        allocator.destroy(proxy);
    };
    try client.initDefaultProxies(allocator, environ);
    const uri = try std.Uri.parse(options.url);
    var req = try client.request(if (options.body == null) .GET else .POST, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .user_agent = .{ .override = options.user_agent },
            .accept_encoding = .{ .override = "identity" },
        },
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
/// Borrows nothing: `error` is always a string literal.
const Report = struct {
    name: []const u8,
    windows: [2]?Window = .{ null, null },
    @"error": []const u8 = "",
    /// Set when the usage service answered with an unexpected HTTP status.
    http_status: ?u16 = null,
};

fn statusError(name: []const u8, status: std.http.Status, relogin: []const u8) ?Report {
    const code = @backingInt(status);
    if (code == 200) return null;
    if (code == 401 or code == 403) return .{ .name = name, .@"error" = relogin };
    return .{ .name = name, .http_status = code };
}

fn bearerHeader(allocator: std.mem.Allocator, token: []const u8) !std.http.Header {
    if (std.mem.indexOfAny(u8, token, "\r\n") != null) return error.InvalidToken;
    return .{ .name = "Authorization", .value = try std.fmt.allocPrint(allocator, "Bearer {s}", .{token}) };
}

/// An RFC 3339 JSON string as Unix seconds; null or unparsable text gives null.
const Timestamp = struct {
    unix: ?i64 = null,
    pub fn jsonParse(allocator: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Timestamp {
        const text = try std.json.innerParse(?[]const u8, allocator, source, options) orelse return .{};
        return .{ .unix = datetime.parseTimestamp(text) };
    }
};
fn parse(comptime T: type, allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(T) {
    return std.json.parseFromSlice(T, allocator, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}
fn localTime(allocator: std.mem.Allocator, zone: *const Zone, unix_time: i64, comptime format: [:0]const u8) ![]const u8 {
    const value = try @import("desktop-datetime.zig").DateTime.fromUnix(zone, unix_time);
    var buffer: [128]u8 = undefined;
    return allocator.dupe(u8, try value.format(&buffer, format));
}

const periods = [2]i64{ 5 * 3600, 7 * 86400 };

pub fn pace(reset_at: ?i64, now: i64, period: i64) ?f64 {
    const reset = reset_at orelse return null;
    const left: f64 = @floatFromInt(reset - now);
    return std.math.clamp(left / @as(f64, @floatFromInt(period)) * 100, 0, 100);
}

/// The result owns all its strings; release it with `Update.deinit`.
pub fn update(allocator: std.mem.Allocator, zone: *const Zone, report: Report, icon: []const u8, now: i64) !panel.Update {
    const items = try allocator.alloc(panel.Item, 1);
    items[0] = .{};
    var result: panel.Update = .{ .items = items };
    errdefer result.deinit(allocator);
    items[0].icon = try allocator.dupe(u8, icon);
    if (report.@"error".len != 0 or report.http_status != null or (report.windows[0] == null and report.windows[1] == null)) {
        items[0].text = try allocator.dupe(u8, "—");
        result.tooltip = if (report.@"error".len != 0)
            try allocator.dupe(u8, report.@"error")
        else if (report.http_status) |code|
            try std.fmt.allocPrint(allocator, "{s} usage service returned HTTP {d}", .{ report.name, code })
        else
            try std.fmt.allocPrint(allocator, "{s} usage is unavailable", .{report.name});
        result.@"error" = try allocator.dupe(u8, result.tooltip);
        return result;
    }
    const windows = try allocator.alloc(panel.Window, 2);
    @memset(windows, .{});
    result.windows = windows;
    var tooltip: std.ArrayList(u8) = .empty;
    defer tooltip.deinit(allocator);
    try tooltip.print(allocator, "{s} allowance remaining", .{report.name});
    for (report.windows, [_][]const u8{ "5h", "7d" }, windows, 0..) |source, label, *window, i| {
        const w = source orelse continue;
        const left = 100 - std.math.clamp(w.used, 0, 100);
        const expected = pace(w.reset_at, now, periods[i]);
        window.* = .{ .percent = left, .pace = expected };
        if (w.reset_at) |reset| {
            const m: u64 = @intCast(@max(0, @divFloor(reset - now, 60)));
            window.reset = if (m >= 1440)
                try std.fmt.allocPrint(allocator, "Resets in {d}d {d}h", .{ m / 1440, m / 60 % 24 })
            else if (m >= 60)
                try std.fmt.allocPrint(allocator, "Resets in {d}h {d}m", .{ m / 60, m % 60 })
            else if (m > 0)
                try std.fmt.allocPrint(allocator, "Resets in {d}m", .{m})
            else
                try allocator.dupe(u8, "Resets in now");
        } else window.reset = try allocator.dupe(u8, "Resets: —");
        if (i == 0) items[0].text = try std.fmt.allocPrint(allocator, "{d:.0}%", .{left});
        try tooltip.print(allocator, "\n{s}: {d:.0}% remaining", .{ label, left });
        if (w.reset_at) |reset| if (localTime(allocator, zone, reset, ", resets %a %H:%M")) |text| {
            defer allocator.free(text);
            try tooltip.appendSlice(allocator, text);
        } else |_| {};
        if (expected) |target| {
            const difference = left - target;
            if (@round(difference) == 0)
                try tooltip.appendSlice(allocator, "\n    on pace")
            else
                try tooltip.print(allocator, "\n    {d:.0} points {s} pace", .{ @abs(difference), if (difference > 0) "ahead of" else "behind" });
        }
    }
    if (items[0].text.len == 0) items[0].text = try allocator.dupe(u8, "—");
    result.checked = try localTime(allocator, zone, now, "Checked: %H:%M:%S");
    result.tooltip = try tooltip.toOwnedSlice(allocator);
    return result;
}

pub const claude = struct {
    pub fn parseUsage(allocator: std.mem.Allocator, body: []const u8) [2]?Window {
        const Usage = struct { utilization: ?f64 = null, resets_at: Timestamp = .{} };
        const Limit = ?Usage;
        const parsed = parse(struct { five_hour: Limit = null, seven_day: Limit = null }, allocator, body) catch return .{ null, null };
        defer parsed.deinit();
        const data = parsed.value;
        if (data.five_hour == null and data.seven_day == null) return .{ null, null };
        var windows: [2]?Window = undefined;
        for (&windows, [_]Limit{ data.five_hour, data.seven_day }) |*window, limit| {
            const l = limit orelse Usage{};
            window.* = .{ .used = l.utilization orelse 0, .reset_at = l.resets_at.unix };
        }
        return windows;
    }

    pub fn read(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) Report {
        return fetchClaude(allocator, io, environ) catch .{ .name = "Claude", .@"error" = "Claude usage is unavailable; check login and network" };
    }

    fn fetchClaude(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !Report {
        const now = std.Io.Clock.real.now(io).toSeconds();
        const path = if (environ.get("CLAUDE_CONFIG_DIR")) |dir|
            try std.fmt.allocPrint(allocator, "{s}/.credentials.json", .{dir})
        else
            try std.fmt.allocPrint(allocator, "{s}/.claude/.credentials.json", .{environ.get("HOME") orelse return error.NoHome});
        defer allocator.free(path);
        var raw: []const u8 = undefined;
        if (std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024))) |bytes| {
            raw = bytes;
        } else |_| if (@import("builtin").os.tag.isDarwin()) {
            const result = std.process.run(allocator, io, .{
                .argv = &.{ "/usr/bin/security", "find-generic-password", "-s", "Claude Code-credentials", "-w" },
                .stdout_limit = .limited(4 * 1024 * 1024),
                .stderr_limit = .limited(64 * 1024),
            }) catch return .{ .name = "Claude", .@"error" = "Sign in with claude to see account usage" };
            allocator.free(result.stderr);
            if (!result.term.success()) {
                allocator.free(result.stdout);
                return .{ .name = "Claude", .@"error" = "Sign in with claude to see account usage" };
            }
            raw = result.stdout;
        } else return .{ .name = "Claude", .@"error" = "Sign in with claude to see account usage" };
        defer allocator.free(raw);
        const credentials = try parse(struct { claudeAiOauth: struct { accessToken: []const u8 = "", expiresAt: ?f64 = null } = .{} }, allocator, raw);
        defer credentials.deinit();
        const oauth = credentials.value.claudeAiOauth;
        const token = oauth.accessToken;
        if (token.len == 0) return .{ .name = "Claude", .@"error" = "Sign in with claude to see account usage" };
        if (oauth.expiresAt) |expires| {
            if (expires / 1000 < @as(f64, @floatFromInt(now))) return .{ .name = "Claude", .@"error" = "Claude login expired; run claude to refresh it" };
        }
        const authorization = try bearerHeader(allocator, token);
        defer allocator.free(authorization.value);
        const headers = [_]std.http.Header{
            authorization,
            .{ .name = "anthropic-beta", .value = "oauth-2025-04-20" },
        };
        const response = try fetch(allocator, io, environ, .{
            .url = "https://api.anthropic.com/api/oauth/usage",
            .headers = &headers,
            .user_agent = "claude-code",
        });
        defer allocator.free(response.body);
        if (statusError("Claude", response.status, "Claude login needs refreshing; run claude")) |report| return report;
        return .{ .name = "Claude", .windows = parseUsage(allocator, response.body) };
    }
};

pub const antigravity = struct {
    const name = "Antigravity";
    const agy_dir = ".gemini/antigravity-cli";

    const Bucket = struct {
        window: std.json.Value = .null,
        bucketId: []const u8 = "",
        displayName: []const u8 = "",
        modelId: []const u8 = "",
        disabled: bool = false,
        remainingFraction: ?f64 = null,
        resetTime: Timestamp = .{},
    };
    const Group = struct { displayName: []const u8 = "", buckets: []const Bucket = &.{} };

    fn number(value: std.json.Value) ?f64 {
        return switch (value) {
            .integer => |n| @floatFromInt(n),
            .float => |n| n,
            .string, .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
            else => null,
        };
    }

    fn slot(bucket: Bucket) ?usize {
        const window_text = if (bucket.window == .string) bucket.window.string else "";
        const seconds: ?f64 = switch (bucket.window) {
            .string => |s| if (s.len > 1 and s[s.len - 1] == 's') std.fmt.parseFloat(f64, s[0 .. s.len - 1]) catch null else null,
            .object => |o| number(o.get("seconds") orelse .null),
            else => number(bucket.window),
        };
        if (seconds) |s| return if (s <= 86400) 0 else 1;
        for ([_][]const u8{ window_text, bucket.bucketId, bucket.displayName }) |text| {
            var buffer: [128]u8 = undefined;
            const lower = std.ascii.lowerString(buffer[0..@min(text.len, buffer.len)], text[0..@min(text.len, buffer.len)]);
            for ([_][]const u8{ "week", "7d", "7 d", "seven", "day" }) |word| if (std.mem.indexOf(u8, lower, word) != null) return 1;
            for ([_][]const u8{ "hour", "5h", "5 h", "five", "session" }) |word| if (std.mem.indexOf(u8, lower, word) != null) return 0;
        }
        if (bucket.modelId.len > 0) return 0;
        return null;
    }

    fn mentions(text: []const u8, word: []const u8) bool {
        var buffer: [128]u8 = undefined;
        const lower = std.ascii.lowerString(buffer[0..@min(text.len, buffer.len)], text[0..@min(text.len, buffer.len)]);
        return std.mem.indexOf(u8, lower, word) != null;
    }

    pub fn parseUsage(allocator: std.mem.Allocator, body: []const u8) [2]?Window {
        var windows: [2]?Window = .{ null, null };
        var unknown: [2]?Window = .{ null, null };
        const parsed = parse(struct { buckets: []const Bucket = &.{}, groups: []const Group = &.{} }, allocator, body) catch return windows;
        defer parsed.deinit();
        const data = parsed.value;
        // Top-level buckets belong to no group; then each group's own.
        for (0..data.groups.len + 1) |g| {
            const group: Group = if (g == 0) .{ .buckets = data.buckets } else data.groups[g - 1];
            for (group.buckets) |bucket| {
                // Skip third-party models, unless the group is Gemini's.
                if (!mentions(group.displayName, "gemini")) {
                    if (mentions(group.displayName, "claude") or mentions(group.displayName, "gpt")) continue;
                    if (std.mem.startsWith(u8, bucket.bucketId, "3p")) continue;
                    if (mentions(bucket.modelId, "claude") or mentions(bucket.modelId, "gpt")) continue;
                }
                if (bucket.disabled) continue;
                const fraction = bucket.remainingFraction orelse continue;
                const window: Window = .{ .used = (1 - std.math.clamp(fraction, 0, 1)) * 100, .reset_at = bucket.resetTime.unix };
                if (slot(bucket)) |i| {
                    // Keep the tighter window: higher usage, then the sooner reset.
                    const prev = windows[i] orelse {
                        windows[i] = window;
                        continue;
                    };
                    if (window.used > prev.used) {
                        windows[i] = window;
                        continue;
                    }
                    if (window.used < prev.used) continue;
                    if (window.reset_at) |c_reset| {
                        if (prev.reset_at == null or c_reset < prev.reset_at.?) windows[i] = window;
                    }
                    continue;
                }
                const reset = window.reset_at orelse std.math.maxInt(i64);
                if (unknown[0] == null or reset < unknown[0].?.reset_at orelse std.math.maxInt(i64)) unknown[0] = window;
                if (unknown[1] == null or reset > unknown[1].?.reset_at orelse std.math.maxInt(i64)) unknown[1] = window;
            }
        }
        if (windows[0] == null and windows[1] == null) {
            windows[0] = unknown[0];
            if (unknown[1] != null and unknown[0] != null and unknown[1].?.reset_at != unknown[0].?.reset_at) windows[1] = unknown[1];
        }
        return windows;
    }

    const service = "org.freedesktop.secrets";
    const root = "/org/freedesktop/secrets";
    const Secret = struct { dbus.ObjectPath, dbus.Bytes, dbus.Bytes, []const u8 };

    fn call(bus: *dbus.Connection, path: []const u8, interface: []const u8, member: []const u8, args: anytype) !dbus.Connection.Owned {
        return bus.callBlocking(.{ .destination = service, .path = path, .interface = interface, .member = member }, args, 5000);
    }

    fn secret(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) ![]const u8 {
        const bus = try dbus.Connection.open(allocator, io, environ, .session);
        defer bus.close();
        const item = blk: {
            const attributes = dbus.Dict([]const u8, []const u8){ .entries = &.{ .{ .key = "service", .value = "gemini" }, .{ .key = "username", .value = "antigravity" } } };
            const reply = try call(bus, root, "org.freedesktop.Secret.Service", "SearchItems", .{attributes});
            defer reply.deinit();
            const found = try reply.message().read(struct { []const dbus.ObjectPath, []const dbus.ObjectPath });
            defer dbus.free(reply.message().allocator, found);
            if (found[0].len == 0) return if (found[1].len > 0) error.Locked else error.NoToken;
            break :blk try allocator.dupe(u8, found[0][0].value);
        };
        defer allocator.free(item);
        const session = blk: {
            const reply = try call(bus, root, "org.freedesktop.Secret.Service", "OpenSession", .{ "plain", dbus.Value{ .string = "" } });
            defer reply.deinit();
            const opened = try reply.message().read(struct { dbus.Value, dbus.ObjectPath });
            defer dbus.free(reply.message().allocator, opened);
            break :blk try allocator.dupe(u8, opened[1].value);
        };
        defer allocator.free(session);
        defer if (call(bus, session, "org.freedesktop.Secret.Session", "Close", .{})) |reply| reply.deinit() else |_| {};
        const reply = try call(bus, item, "org.freedesktop.Secret.Item", "GetSecret", .{dbus.ObjectPath{ .value = session }});
        defer reply.deinit();
        const value = (try reply.message().read(struct { Secret }))[0];
        if (value[2].value.len > 64 * 1024) return error.InvalidReply;
        return allocator.dupe(u8, value[2].value);
    }

    pub fn read(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) Report {
        return fetchAntigravity(allocator, io, environ) catch |err| switch (err) {
            error.NoToken => .{ .name = name, .@"error" = "Sign in with agy to see account usage" },
            error.Locked => .{ .name = name, .@"error" = "Unlock the keyring to see Antigravity usage" },
            else => .{ .name = name, .@"error" = "Antigravity usage is unavailable; check login and network" },
        };
    }

    fn fetchAntigravity(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) !Report {
        const now = std.Io.Clock.real.now(io).toSeconds();
        const home_path = environ.get("HOME") orelse return error.NoHome;
        const home = try std.Io.Dir.cwd().openDir(io, home_path, .{});
        defer home.close(io);
        const stored = try secret(allocator, io, environ);
        defer allocator.free(stored);
        const prefix = "go-keyring-base64:";
        const decoded: ?[]u8 = if (std.mem.startsWith(u8, stored, prefix)) blk: {
            const encoded = stored[prefix.len..];
            const bytes = try allocator.alloc(u8, try std.base64.standard.Decoder.calcSizeForSlice(encoded));
            errdefer allocator.free(bytes);
            try std.base64.standard.Decoder.decode(bytes, encoded);
            break :blk bytes;
        } else null;
        defer if (decoded) |bytes| allocator.free(bytes);
        const text = decoded orelse stored;
        const Credentials = struct { access_token: []const u8 = "", accessToken: []const u8 = "", expiry: Timestamp = .{} };
        const wrapped = parse(struct { token: ?Credentials = null }, allocator, text) catch null;
        defer if (wrapped) |parsed| parsed.deinit();
        const flat: ?std.json.Parsed(Credentials) = if (wrapped != null and wrapped.?.value.token == null) try parse(Credentials, allocator, text) else null;
        defer if (flat) |parsed| parsed.deinit();
        var token = std.mem.trim(u8, text, " \n\r\t");
        if (wrapped) |parsed| {
            const credentials = parsed.value.token orelse flat.?.value;
            token = if (credentials.access_token.len > 0) credentials.access_token else credentials.accessToken;
            if (token.len == 0) return error.NoToken;
            if (credentials.expiry.unix) |expiry| if (expiry <= now) return .{ .name = name, .@"error" = "Antigravity login expired; run agy to refresh it" };
        }
        const project_file = home.readFileAlloc(io, agy_dir ++ "/cache/default_project_id.txt", allocator, .limited(4 * 1024 * 1024)) catch null;
        defer if (project_file) |bytes| allocator.free(bytes);
        const project = std.mem.trim(u8, project_file orelse "", " \n\r\t");
        const body = if (project.len > 0 and std.mem.indexOfAny(u8, project, "\"\\") == null) try std.fmt.allocPrint(allocator, "{{\"project\":\"{s}\"}}", .{project}) else null;
        defer if (body) |bytes| allocator.free(bytes);
        const authorization = try bearerHeader(allocator, token);
        defer allocator.free(authorization.value);
        const headers = [_]std.http.Header{
            authorization,
            .{ .name = "Content-Type", .value = "application/json" },
        };
        const response = try fetch(allocator, io, environ, .{
            .url = "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary",
            .headers = &headers,
            .body = body orelse "{}",
            .user_agent = "antigravity/hub/3.0.0 linux/amd64",
        });
        defer allocator.free(response.body);
        if (statusError(name, response.status, "Antigravity login needs refreshing; run agy")) |report| return report;
        const windows = parseUsage(allocator, response.body);
        if (windows[0] == null and windows[1] == null) return .{ .name = name, .@"error" = "Antigravity did not report a Gemini quota" };
        return .{ .name = name, .windows = windows };
    }
};

test "pace marks the remaining share expected from even usage until the reset" {
    const now: i64 = 1_000_000;
    try std.testing.expectApproxEqAbs(@as(f64, 45), pace(now + 2 * 3600 + 15 * 60, now, periods[0]).?, 1e-9);
    try std.testing.expectEqual(@as(?f64, null), pace(null, now, periods[0]));
    try std.testing.expectEqual(@as(f64, 0), pace(now - 60, now, periods[1]).?);
    try std.testing.expectEqual(@as(f64, 100), pace(now + 8 * 86400, now, periods[1]).?);
    const result = try update(std.testing.allocator, &Zone.utc, .{ .name = "Claude", .windows = .{
        .{ .used = 46, .reset_at = now + 2 * 3600 + 15 * 60 },
        .{ .used = 7, .reset_at = now + 4 * 86400 + 8 * 3600 },
    } }, "icon", now);
    defer result.deinit(std.testing.allocator);
    try std.testing.expectApproxEqAbs(@as(f64, 45), result.windows[0].pace.?, 1e-9);
    try std.testing.expect(std.mem.indexOf(u8, result.tooltip, "9 points ahead of pace") != null);
}
