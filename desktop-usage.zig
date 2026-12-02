//! Allowance usage shared by the Codex, Claude, and Antigravity panel indicators.
//! Providers parse their service's response into a `Report`;
//! `update` renders it as remaining budget for the panel and popup.
const std = @import("std");
const Environment = @import("desktop-env").Environment;
const panel = @import("desktop-panel-data.zig");
const Zone = @import("desktop-datetime.zig").Zone;

const FetchResponse = struct {
    status: std.http.Status,
    body: []u8,
    /// Seconds from a numeric Retry-After header; HTTP-date values are ignored.
    retry_after: ?u32 = null,
};
const FetchOptions = struct {
    url: []const u8,
    headers: []const std.http.Header = &.{},
    timeout: std.Io.Duration = .fromSeconds(10),
    max_bytes: usize = 1024 * 1024,
    use_proxy: bool = true,
    user_agent: []const u8 = "codex-cli",
    /// Sent as a POST body when set; otherwise the request is a bodiless GET.
    body: ?[]const u8 = null,
};

pub fn fetch(a: std.mem.Allocator, io: std.Io, environ: *Environment, options: FetchOptions) !FetchResponse {
    const Result = union(enum) { response: anyerror!FetchResponse, timeout: std.Io.Cancelable!void };
    var buffer: [2]Result = undefined;
    var pending = std.Io.Select(Result).init(io, &buffer);
    // A response can finish at the same time as the deadline. Drain and free
    // any unclaimed result after canceling, before the caller's allocator dies.
    defer while (pending.cancel()) |result| switch (result) {
        .response => |value| if (value) |response| a.free(response.body) else |_| {},
        .timeout => {},
    };
    try pending.concurrent(.timeout, std.Io.sleep, .{ io, options.timeout, .awake });
    try pending.concurrent(.response, fetchResponse, .{ a, io, environ, options });
    return switch (try pending.await()) {
        .response => |response| response,
        .timeout => |result| blk: {
            try result;
            break :blk error.Timeout;
        },
    };
}

fn fetchResponse(a: std.mem.Allocator, io: std.Io, environ: *Environment, options: FetchOptions) !FetchResponse {
    var proxy_arena = std.heap.ArenaAllocator.init(a);
    defer proxy_arena.deinit();
    var client = std.http.Client{ .allocator = a, .io = io };
    defer client.deinit();
    if (options.use_proxy) {
        var environment = try environ.createMap(a);
        defer environment.deinit();
        try client.initDefaultProxies(proxy_arena.allocator(), &environment);
    }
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
    // Head bytes are only valid until the body reader takes over the buffer.
    var retry_after: ?u32 = null;
    var headers = response.head.iterateHeaders();
    while (headers.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) retry_after = std.fmt.parseInt(u32, std.mem.trim(u8, header.value, " \t"), 10) catch null;
    }
    var transfer_buffer: [4096]u8 = undefined;
    const body = try response.reader(&transfer_buffer).allocRemaining(a, .limited(options.max_bytes));
    return .{ .status = response.head.status, .body = body, .retry_after = retry_after };
}

pub const Window = struct { used: f64, reset_at: ?i64 = null };
pub const Report = struct {
    name: []const u8,
    windows: [2]?Window = .{ null, null },
    /// Explains why usage cannot be shown; becomes the tooltip and popup error.
    @"error": []const u8 = "",
    /// When the shown windows were fetched; defaults to the render time.
    checked: ?i64 = null,
    /// Set while rate limited and showing an earlier report.
    retry_at: ?i64 = null,
};

pub fn unavailable(name: []const u8, message: []const u8) Report {
    return .{ .name = name, .@"error" = message };
}

/// Validates a bearer token against header injection and formats an Authorization header.
pub fn bearerHeader(a: std.mem.Allocator, token: []const u8) !std.http.Header {
    if (std.mem.indexOfAny(u8, token, "\r\n") != null) return error.InvalidToken;
    return .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "Bearer {s}", .{token}) };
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
pub fn parseJson(a: std.mem.Allocator, s: []const u8) !std.json.Value {
    return (try std.json.parseFromSlice(std.json.Value, a, s, .{ .allocate = .alloc_always })).value;
}
pub fn localTime(a: std.mem.Allocator, zone: *const Zone, unix_time: i64, comptime format: [:0]const u8) ![]const u8 {
    const value = @import("desktop-datetime.zig").DateTime.fromUnix(zone, unix_time) catch return error.InvalidTime;
    var buffer: [128]u8 = undefined;
    return a.dupe(u8, value.format(&buffer, format) catch return error.InvalidTime);
}

pub fn resetText(a: std.mem.Allocator, reset_at: ?i64, now: i64) ![]const u8 {
    const reset = reset_at orelse return "Resets: —";
    const m: u64 = @intCast(@max(0, @divFloor(reset - now, 60)));
    if (m >= 1440) return std.fmt.allocPrint(a, "Resets in {d}d {d}h", .{ m / 1440, m / 60 % 24 });
    if (m >= 60) return std.fmt.allocPrint(a, "Resets in {d}h {d}m", .{ m / 60, m % 60 });
    return if (m > 0) std.fmt.allocPrint(a, "Resets in {d}m", .{m}) else "Resets in now";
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
pub fn update(a: std.mem.Allocator, zone: *const Zone, report: Report, icon: []const u8, now: i64) !panel.Update {
    const items = try a.alloc(panel.Item, 1);
    items[0] = .{ .icon = icon, .text = "—" };
    if (report.@"error".len != 0 or (report.windows[0] == null and report.windows[1] == null)) {
        const message = if (report.@"error".len != 0) report.@"error" else try std.fmt.allocPrint(a, "{s} usage is unavailable", .{report.name});
        return .{ .items = items, .tooltip = message, .@"error" = message };
    }
    const windows = try a.alloc(panel.Window, 2);
    var tooltip = std.array_list.Managed(u8).init(a);
    try tooltip.appendSlice(try std.fmt.allocPrint(a, "{s} allowance remaining", .{report.name}));
    for (report.windows, [_][]const u8{ "5h", "7d" }, windows, 0..) |source, label, *window, i| {
        const w = source orelse {
            window.* = .{};
            continue;
        };
        const left = 100 - std.math.clamp(w.used, 0, 100);
        const expected = pace(w.reset_at, now, periods[i]);
        window.* = .{ .percent = left, .reset = try resetText(a, w.reset_at, now), .pace = expected };
        if (i == 0) items[0].text = try std.fmt.allocPrint(a, "{d:.0}%", .{left});
        try tooltip.appendSlice(try std.fmt.allocPrint(a, "\n{s}: {d:.0}% remaining", .{ label, left }));
        if (w.reset_at) |reset| try tooltip.appendSlice(localTime(a, zone, reset, ", resets %a %H:%M") catch "");
        if (expected) |target| {
            const difference = left - target;
            try tooltip.appendSlice(if (@round(difference) == 0) "\n    on pace" else try std.fmt.allocPrint(a, "\n    {d:.0} points {s} pace", .{ @abs(difference), if (difference > 0) "ahead of" else "behind" }));
        }
    }
    var checked = try localTime(a, zone, report.checked orelse now, "Checked: %H:%M:%S");
    if (report.retry_at) |retry_at| {
        const retry = try localTime(a, zone, retry_at, "%H:%M");
        try tooltip.appendSlice(try std.fmt.allocPrint(a, "\nRate limited; retrying at {s}", .{retry}));
        checked = try std.fmt.allocPrint(a, "Checked {s} · retry {s}", .{ try localTime(a, zone, report.checked orelse now, "%H:%M"), retry });
    }
    return .{ .items = items, .tooltip = try tooltip.toOwnedSlice(), .windows = windows, .checked = checked };
}

/// Fixed usage for screenshots and demos.
pub fn demo(now: i64) Report {
    return .{ .name = "Codex", .windows = .{
        .{ .used = 46, .reset_at = now + 2 * 3600 + 15 * 60 },
        .{ .used = 7, .reset_at = now + 4 * 86400 + 8 * 3600 },
    } };
}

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

const Fixture = struct {
    server: std.Io.net.Server,
    response: []const u8,
    stall: bool = false,
    check_headers: bool = false,
    expected_payload: ?[]const u8 = null,

    fn init(response: []const u8) !Fixture {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        return .{ .server = try address.listen(std.testing.io, .{ .mode = .stream }), .response = response };
    }
    fn serve(self: *Fixture) !void {
        const io = std.testing.io;
        const stream = try self.server.accept(io);
        defer stream.close(io);
        var buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &buffer);
        const request_line = try reader.interface.takeDelimiterInclusive('\n');
        if (self.expected_payload != null) try std.testing.expect(std.mem.startsWith(u8, request_line, "POST "));
        var bearer = false;
        var account = false;
        var user_agent = false;
        while (true) {
            const line = try reader.interface.takeDelimiterInclusive('\n');
            if (std.mem.eql(u8, line, "\r\n")) break;
            bearer = bearer or std.mem.indexOf(u8, line, "Bearer fixture-token") != null;
            account = account or std.mem.indexOf(u8, line, "fixture-account") != null;
            user_agent = user_agent or std.mem.indexOf(u8, line, "codex-cli") != null;
        }
        if (self.check_headers) try std.testing.expect(bearer and account and user_agent);
        if (self.expected_payload) |payload| {
            try std.testing.expectEqualStrings(payload, try reader.interface.take(payload.len));
        }
        if (self.stall) try io.sleep(.fromSeconds(30), .awake);
        var writer = stream.writer(io, &buffer);
        try writer.interface.writeAll(self.response);
        try writer.interface.flush();
    }
    fn url(self: *Fixture) ![]u8 {
        return std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/usage", .{self.server.socket.address.getPort()});
    }
};

test "integration: HTTP sends auth headers and reads bounded chunked responses" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var fixture = try Fixture.init("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n4\r\ntest\r\n0\r\n\r\n");
    defer fixture.server.deinit(io);
    fixture.check_headers = true;
    var worker = try io.concurrent(Fixture.serve, .{&fixture});
    defer worker.cancel(io) catch {};
    const url = try fixture.url();
    defer a.free(url);
    const response = try fetch(a, io, environ, .{ .url = url, .use_proxy = false, .max_bytes = 4, .headers = &.{
        .{ .name = "Authorization", .value = "Bearer fixture-token" },
        .{ .name = "ChatGPT-Account-Id", .value = "fixture-account" },
    } });
    defer a.free(response.body);
    try std.testing.expectEqual(.ok, response.status);
    try std.testing.expectEqualStrings("test", response.body);
    try worker.await(io);
}

test "integration: HTTP returns login failures and does not follow redirects" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    for ([_][]const u8{
        "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:1/credential-leak\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    }, [_]std.http.Status{ .forbidden, .found }) |reply, status| {
        var fixture = try Fixture.init(reply);
        defer fixture.server.deinit(io);
        var worker = try io.concurrent(Fixture.serve, .{&fixture});
        defer worker.cancel(io) catch {};
        const url = try fixture.url();
        defer a.free(url);
        const response = try fetch(a, io, environ, .{ .url = url, .use_proxy = false });
        defer a.free(response.body);
        try std.testing.expectEqual(status, response.status);
        try worker.await(io);
    }
}

test "integration: HTTP rejects oversized responses" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var fixture = try Fixture.init("HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\n12345");
    defer fixture.server.deinit(io);
    var worker = try io.concurrent(Fixture.serve, .{&fixture});
    defer worker.cancel(io) catch {};
    const url = try fixture.url();
    defer a.free(url);
    try std.testing.expectError(error.StreamTooLong, fetch(a, io, environ, .{ .url = url, .use_proxy = false, .max_bytes = 4 }));
    try worker.await(io);
}

test "integration: HTTP sends POST payloads and reads Retry-After" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var fixture = try Fixture.init("HTTP/1.1 429 Too Many Requests\r\nRetry-After: 60\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
    defer fixture.server.deinit(io);
    const payload = "{\"project\":\"fixture\"}";
    fixture.expected_payload = payload;
    var worker = try io.concurrent(Fixture.serve, .{&fixture});
    defer worker.cancel(io) catch {};
    const url = try fixture.url();
    defer a.free(url);
    const response = try fetch(a, io, environ, .{ .url = url, .use_proxy = false, .body = payload });
    defer a.free(response.body);
    try std.testing.expectEqual(.too_many_requests, response.status);
    try std.testing.expectEqual(@as(?u32, 60), response.retry_after);
    try worker.await(io);
}

test "integration: HTTP deadline cancels a server that never responds" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var fixture = try Fixture.init("");
    defer fixture.server.deinit(io);
    fixture.stall = true;
    var worker = try io.concurrent(Fixture.serve, .{&fixture});
    defer worker.cancel(io) catch {};
    const url = try fixture.url();
    defer a.free(url);
    try std.testing.expectError(error.Timeout, fetch(a, io, environ, .{ .url = url, .use_proxy = false, .timeout = .fromMilliseconds(100) }));
}

test "integration: HTTP deadline cancels a connection stalled in the accept queue" {
    var test_environment: Environment = .init(std.testing.allocator, std.testing.environ);
    defer test_environment.deinit();
    const environ = &test_environment;
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .mode = .stream, .kernel_backlog = 0 });
    defer server.deinit(io);
    const queued = try server.socket.address.connect(io, .{ .mode = .stream });
    defer queued.close(io);

    // Linux holds one pending connection at backlog zero. Further connects stall.
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/usage", .{server.socket.address.getPort()});
    defer a.free(url);
    const started = std.Io.Clock.awake.now(io);
    try std.testing.expectError(error.Timeout, fetch(a, io, environ, .{ .url = url, .use_proxy = false, .timeout = .fromMilliseconds(100) }));
    try std.testing.expect(started.untilNow(io, .awake).toSeconds() < 5);
}
