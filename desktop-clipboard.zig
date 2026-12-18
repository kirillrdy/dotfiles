//! Bounded asynchronous text clipboard for the desktop's data-control protocol.
const std = @import("std");
const linux = std.os.linux;
const mainloop = @import("desktop-loop");
const wl = @import("wayland-client");
const input = @import("desktop-input.zig");
const capacity = 4096;
const utf8: []const u8 = "text/plain;charset=utf-8";
pub const Callback = *const fn (?*anyopaque, ?[]const u8) void;
pub const Device = struct {
    seat: *input.Seat,
    proxy: wl.zwlr_data_control_device_v1,
    offers: std.ArrayList(*Offer) = .empty,
    selection: ?*Offer = null,
    source: ?*Source = null,
    requests: std.ArrayList(*Request) = .empty,
    stopped: bool = false,
    pub fn create(seat: *input.Seat, manager: wl.zwlr_data_control_manager_v1) !*Device {
        const self = try seat.client.allocator.create(Device);
        self.* = .{ .seat = seat, .proxy = manager.get_data_device(seat.proxy) };
        self.proxy.listen(Device, self, deviceEvent);
        return self;
    }
    pub fn destroy(self: *Device) void {
        while (self.requests.items.len != 0) self.requests.items[0].finish(null);
        self.requests.deinit(self.seat.client.allocator);
        for (self.offers.items) |offer| offer.destroy();
        self.offers.deinit(self.seat.client.allocator);
        if (self.source) |source| source.destroy();
        self.proxy.destroy();
        self.seat.client.allocator.destroy(self);
    }
    pub fn copy(self: *Device, value: []const u8) void {
        if (value.len > capacity) return;
        self.copyOffered(value, &.{ utf8, "text/plain" }, true);
    }
    pub fn copyBytes(self: *Device, value: []const u8, mimes: []const []const u8) void {
        self.copyOffered(value, mimes, false);
    }
    fn copyOffered(self: *Device, value: []const u8, mimes: []const []const u8, is_text: bool) void {
        if (self.stopped) return;
        const manager = self.seat.client.clipboard_manager orelse return;
        const source = self.seat.client.allocator.create(Source) catch return;
        const bytes = self.seat.client.allocator.dupe(u8, value) catch return self.seat.client.allocator.destroy(source);
        source.* = .{ .device = self, .proxy = manager.create_data_source(), .bytes = bytes, .is_text = is_text };
        source.proxy.listen(Source, source, Source.sourceEvent);
        for (mimes) |mime| source.proxy.offer(mime);
        if (self.source) |previous| previous.destroy();
        self.source = source;
        self.proxy.set_selection(source.proxy);
        self.seat.client.flush();
    }
    pub fn paste(self: *Device, callback: Callback, context: ?*anyopaque) void {
        if (self.stopped) return callback(context, null);
        if (self.source) |source| if (source.is_text) return callback(context, source.bytes);
        const offer = self.selection orelse return callback(context, null);
        const mime = offer.mime orelse return callback(context, null);
        var fds: [2]i32 = undefined;
        if (linux.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return callback(context, null);
        const request = self.seat.client.allocator.create(Request) catch {
            std.Io.File.close(.{ .handle = fds[0], .flags = .{ .nonblocking = false } }, self.seat.client.io);
            std.Io.File.close(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, self.seat.client.io);
            callback(context, null);
            return;
        };
        request.* = .{ .device = self, .fd = fds[0], .callback = callback, .context = context };
        self.requests.append(self.seat.client.allocator, request) catch {
            std.Io.File.close(.{ .handle = fds[0], .flags = .{ .nonblocking = false } }, self.seat.client.io);
            std.Io.File.close(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, self.seat.client.io);
            self.seat.client.allocator.destroy(request);
            callback(context, null);
            return;
        };
        offer.proxy.receive(mime, fds[1]);
        std.Io.File.close(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, self.seat.client.io);
        request.reader = self.seat.client.io.concurrent(Request.readWork, .{request}) catch return request.finish(null);
        self.seat.client.loop.after(&request.timer, 5000, request, Request.timeout);
        self.seat.client.flush();
    }
    fn deviceEvent(self: *Device, _: wl.zwlr_data_control_device_v1, event: wl.zwlr_data_control_device_v1.Event) void {
        switch (event) {
            .data_offer => |value| {
                const offer = self.seat.client.allocator.create(Offer) catch @panic("clipboard offer");
                offer.* = .{ .allocator = self.seat.client.allocator, .proxy = value.id };
                self.offers.append(self.seat.client.allocator, offer) catch @panic("clipboard offer");
                value.id.listen(Offer, offer, Offer.offerEvent);
            },
            .selection => |value| {
                self.selection = null;
                var index: usize = 0;
                while (index < self.offers.items.len) {
                    const offer = self.offers.items[index];
                    if (@import("desktop-surface.zig").same(@as(?wl.zwlr_data_control_offer_v1, offer.proxy), value.id)) {
                        self.selection = offer;
                        index += 1;
                    } else {
                        _ = self.offers.orderedRemove(index);
                        offer.destroy();
                    }
                }
            },
            .finished => {
                self.stopped = true;
                while (self.requests.items.len != 0) self.requests.items[0].finish(null);
            },
            .primary_selection => |value| if (value.id) |offer| {
                for (self.offers.items, 0..) |entry, index| if (entry.proxy.proxy.id == offer.proxy.id) {
                    _ = self.offers.orderedRemove(index);
                    entry.destroy();
                    break;
                };
            },
        }
    }
};
const Offer = struct {
    allocator: std.mem.Allocator,
    proxy: wl.zwlr_data_control_offer_v1,
    mime: ?[]const u8 = null,
    fn offerEvent(self: *Offer, _: wl.zwlr_data_control_offer_v1, event: wl.zwlr_data_control_offer_v1.Event) void {
        const value = event.offer.mime_type;
        if (std.mem.eql(u8, value, utf8)) self.mime = utf8 else if (self.mime == null and (std.mem.eql(u8, value, "text/plain") or std.mem.eql(u8, value, "UTF8_STRING"))) self.mime = if (std.mem.eql(u8, value, "UTF8_STRING")) "UTF8_STRING" else "text/plain";
    }
    fn destroy(self: *Offer) void {
        self.proxy.destroy();
        self.allocator.destroy(self);
    }
};
const Source = struct {
    device: *Device,
    proxy: wl.zwlr_data_control_source_v1,
    bytes: []u8,
    is_text: bool = true,
    fn sourceEvent(self: *Source, _: wl.zwlr_data_control_source_v1, event: wl.zwlr_data_control_source_v1.Event) void {
        switch (event) {
            .send => |value| self.write(value.fd),
            .cancelled => {
                if (self.device.source == self) self.device.source = null;
                self.destroy();
            },
        }
    }
    fn write(self: *Source, fd: i32) void {
        const client = self.device.seat.client;
        if (self.bytes.len <= capacity) {
            defer std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, client.io);
            std.Io.File.writeStreamingAll(.{ .handle = fd, .flags = .{ .nonblocking = false } }, client.io, self.bytes) catch {};
            return;
        }
        const Job = struct {
            allocator: std.mem.Allocator,
            io: std.Io,
            fd: i32,
            bytes: []u8,
            fn run(job: *@This()) void {
                defer std.Io.File.close(.{ .handle = job.fd, .flags = .{ .nonblocking = false } }, job.io);
                std.Io.File.writeStreamingAll(.{ .handle = job.fd, .flags = .{ .nonblocking = false } }, job.io, job.bytes) catch {};
            }
            fn done(job: *@This()) void {
                job.allocator.free(job.bytes);
                job.allocator.destroy(job);
            }
        };
        const job = client.allocator.create(Job) catch {
            std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, client.io);
            return;
        };
        const copy = client.allocator.dupe(u8, self.bytes) catch {
            client.allocator.destroy(job);
            std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, client.io);
            return;
        };
        job.* = .{ .allocator = client.allocator, .io = client.io, .fd = fd, .bytes = copy };
        client.loop.background(job, Job.run, Job.done);
    }
    fn destroy(self: *Source) void {
        self.proxy.destroy();
        self.device.seat.client.allocator.free(self.bytes);
        self.device.seat.client.allocator.destroy(self);
    }
};
const Request = struct {
    device: *Device,
    fd: i32,
    callback: Callback,
    context: ?*anyopaque,
    bytes: [capacity + 1]u8 = @splat(0),
    len: usize = 0,
    ok: bool = false,
    reader: ?std.Io.Future(void) = null,
    deliver_source: std.atomic.Value(u32) = .init(0),
    timer: u32 = 0,

    fn readWork(self: *Request) void {
        const io = self.device.seat.client.io;
        const file = std.Io.File{ .handle = self.fd, .flags = .{ .nonblocking = false } };
        while (true) {
            var bufs = [_][]u8{self.bytes[self.len..]};
            const op = io.operate(.{ .file_read_streaming = .{ .file = file, .data = &bufs } }) catch |err| switch (err) {
                error.Canceled => return,
            };
            const n = op.file_read_streaming catch |err| {
                self.ok = (err == error.EndOfStream);
                break;
            };
            if (n == 0) {
                self.ok = true;
                break;
            }
            self.len += n;
            if (self.len > capacity) {
                self.ok = false;
                break;
            }
        }
        self.deliver_source.store(self.device.seat.client.loop.timeout(0, self, deliver), .release);
    }
    fn deliver(self: *Request) bool {
        self.deliver_source.store(0, .release);
        self.finish(if (self.ok) self.bytes[0..self.len] else null);
        return false;
    }
    fn timeout(self: *Request) void {
        self.finish(null);
    }
    fn finish(self: *Request, value: ?[]const u8) void {
        const io = self.device.seat.client.io;
        const allocator = self.device.seat.client.allocator;
        if (self.reader) |*f| f.cancel(io);
        self.reader = null;
        const pending = self.deliver_source.swap(0, .acq_rel);
        if (pending != 0) _ = self.device.seat.client.loop.remove(pending);
        self.device.seat.client.loop.cancel(&self.timer);
        std.Io.File.close(.{ .handle = self.fd, .flags = .{ .nonblocking = false } }, io);
        for (self.device.requests.items, 0..) |request, index| if (request == self) {
            _ = self.device.requests.orderedRemove(index);
            break;
        };
        self.callback(self.context, value);
        std.crypto.secureZero(u8, &self.bytes);
        allocator.destroy(self);
    }
};

const native = @import("desktop-surface.zig");

fn copyBytes(io: std.Io, environ: *const std.process.Environ.Map, data: []const u8, mime: ?[]const u8, primary: bool, paste_once: bool) !void {
    const created = linux.memfd_create("desktop-clipboard", linux.MFD.CLOEXEC);
    if (linux.errno(created) != .SUCCESS) return error.ClipboardFailed;
    const mem = std.Io.File{ .handle = @intCast(created), .flags = .{ .nonblocking = false } };
    defer mem.close(io);
    mem.writePositionalAll(io, data, 0) catch return error.ClipboardFailed;
    var fds: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.ClipboardFailed;
    defer std.Io.File.close(.{ .handle = fds[0], .flags = .{ .nonblocking = false } }, io);
    var number: [16]u8 = undefined;
    var argv_buf: [11][]const u8 = undefined;
    var n: usize = 0;
    argv_buf[n] = "wl-copy";
    n += 1;
    argv_buf[n] = "--foreground";
    n += 1;
    if (primary) {
        argv_buf[n] = "--primary";
        n += 1;
    }
    if (paste_once) {
        argv_buf[n] = "--paste-once";
        n += 1;
    }
    if (mime) |m| {
        argv_buf[n] = "--type";
        n += 1;
        argv_buf[n] = m;
        n += 1;
    }
    argv_buf[n] = "--ready-fd";
    n += 1;
    argv_buf[n] = std.fmt.bufPrint(&number, "{d}", .{fds[1]}) catch unreachable;
    n += 1;
    const report = std.Io.File{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    var child = std.process.spawn(io, .{
        .exe = .{ .explicit = .{ .dir = .cwd(), .path = "/proc/self/exe" } },
        .argv = argv_buf[0..n],
        .environ_map = environ,
        .stdin = .{ .file = mem },
        .stdout = .ignore,
        .inherit_files = &.{report},
        .pgid = 0,
    }) catch {
        std.Io.File.close(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, io);
        return error.ClipboardFailed;
    };
    std.Io.File.close(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, io);
    const ready = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    var byte: [1]u8 = .{0};
    var buffers = [_][]u8{&byte};
    const got = ready.readStreaming(io, &buffers) catch 0;
    if (got != 1 or byte[0] != '1') {
        _ = child.wait(io) catch {};
        return error.ClipboardFailed;
    }
}

const CliSource = struct {
    io: std.Io,
    data: []const u8,
    paste_once: bool,
    done: bool = false,

    fn sourceEvent(self: *CliSource, _: wl.zwlr_data_control_source_v1, event: wl.zwlr_data_control_source_v1.Event) void {
        switch (event) {
            .send => |value| {
                defer std.Io.File.close(.{ .handle = value.fd, .flags = .{ .nonblocking = false } }, self.io);
                std.Io.File.writeStreamingAll(.{ .handle = value.fd, .flags = .{ .nonblocking = false } }, self.io, self.data) catch {};
                if (self.paste_once) self.done = true;
            },
            .cancelled => self.done = true,
        }
    }
};

pub fn runCopy(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, args: []const [:0]const u8) !u8 {
    var foreground = false;
    var primary = false;
    var clear = false;
    var trim_newline = false;
    var paste_once = false;
    var mime: ?[]const u8 = null;
    var ready_fd: ?i32 = null;
    var text_args: std.ArrayList([]const u8) = .empty;
    defer text_args.deinit(allocator);

    var i: usize = 0;
    var literal = false;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (!literal and std.mem.eql(u8, arg, "--")) {
            literal = true;
        } else if (!literal and (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--foreground"))) {
            foreground = true;
        } else if (!literal and (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--primary"))) {
            primary = true;
        } else if (!literal and (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--clear"))) {
            clear = true;
        } else if (!literal and (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--trim-newline"))) {
            trim_newline = true;
        } else if (!literal and (std.mem.eql(u8, arg, "-o") or std.mem.eql(u8, arg, "--paste-once"))) {
            paste_once = true;
        } else if (!literal and (std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--type")) and i + 1 < args.len) {
            i += 1;
            mime = args[i];
        } else if (!literal and std.mem.eql(u8, arg, "--ready-fd") and i + 1 < args.len) {
            i += 1;
            ready_fd = std.fmt.parseInt(i32, args[i], 10) catch return 1;
        } else if (!literal and std.mem.startsWith(u8, arg, "-")) {
            continue;
        } else {
            try text_args.append(allocator, arg);
        }
    }

    if (clear) {
        const client = native.Client.create(allocator, io, environ, loop, .{}, null, true) catch return 1;
        defer client.destroy();
        const mgr = client.clipboard_manager orelse return 1;
        if (client.seats.items.len == 0) return 1;
        const device = mgr.get_data_device(client.seats.items[0].proxy);
        defer device.destroy();
        if (primary) device.set_primary_selection(null) else device.set_selection(null);
        client.connection.roundtrip() catch return 1;
        return 0;
    }

    var owned_data: []u8 = undefined;
    if (text_args.items.len > 0) {
        owned_data = try std.mem.join(allocator, " ", text_args.items);
    } else {
        var chunk: [64 * 1024]u8 = undefined;
        var stdin = std.Io.File.stdin().readerStreaming(io, &chunk);
        owned_data = try stdin.interface.allocRemaining(allocator, .unlimited);
    }
    defer allocator.free(owned_data);

    var data: []const u8 = owned_data;
    if (trim_newline) {
        if (std.mem.endsWith(u8, data, "\r\n")) {
            data = data[0 .. data.len - 2];
        } else if (std.mem.endsWith(u8, data, "\n")) {
            data = data[0 .. data.len - 1];
        }
    }

    if (!foreground) {
        copyBytes(io, environ, data, if (mime) |m| m else null, primary, paste_once) catch return 1;
        return 0;
    }

    const client = native.Client.create(allocator, io, environ, loop, .{}, null, true) catch return 1;
    defer client.destroy();
    const mgr = client.clipboard_manager orelse return 1;
    if (client.seats.items.len == 0) return 1;

    const source = mgr.create_data_source();
    defer source.destroy();
    if (mime) |m| {
        source.offer(m);
        if (std.mem.eql(u8, m, "image/png")) source.offer("image/x-png");
    } else {
        source.offer(utf8);
        source.offer("text/plain");
        source.offer("UTF8_STRING");
        source.offer("STRING");
        source.offer("TEXT");
    }

    var offer = CliSource{ .io = io, .data = data, .paste_once = paste_once };
    source.listen(CliSource, &offer, CliSource.sourceEvent);

    const device = mgr.get_data_device(client.seats.items[0].proxy);
    defer device.destroy();
    if (primary) device.set_primary_selection(source) else device.set_selection(source);
    client.connection.roundtrip() catch return 1;
    if (ready_fd) |fd| {
        std.Io.File.writeStreamingAll(.{ .handle = fd, .flags = .{ .nonblocking = false } }, io, "1") catch {};
        std.Io.File.close(.{ .handle = fd, .flags = .{ .nonblocking = false } }, io);
    }

    while (!offer.done) client.connection.dispatch() catch break;
    client.flush();
    return 0;
}

const PasteOffer = struct {
    allocator: std.mem.Allocator,
    proxy: wl.zwlr_data_control_offer_v1,
    mimes: std.ArrayList([]u8) = .empty,

    fn offerEvent(self: *PasteOffer, _: wl.zwlr_data_control_offer_v1, event: wl.zwlr_data_control_offer_v1.Event) void {
        const dup = self.allocator.dupe(u8, event.offer.mime_type) catch return;
        self.mimes.append(self.allocator, dup) catch self.allocator.free(dup);
    }

    fn destroy(self: *PasteOffer) void {
        for (self.mimes.items) |m| self.allocator.free(m);
        self.mimes.deinit(self.allocator);
        self.proxy.destroy();
        self.allocator.destroy(self);
    }
};

const PasteDevice = struct {
    allocator: std.mem.Allocator,
    offers: std.ArrayList(*PasteOffer) = .empty,
    selection: ?*PasteOffer = null,
    primary_selection: ?*PasteOffer = null,

    fn deviceEvent(self: *PasteDevice, _: wl.zwlr_data_control_device_v1, event: wl.zwlr_data_control_device_v1.Event) void {
        switch (event) {
            .data_offer => |value| {
                const offer = self.allocator.create(PasteOffer) catch return;
                offer.* = .{ .allocator = self.allocator, .proxy = value.id };
                self.offers.append(self.allocator, offer) catch return self.allocator.destroy(offer);
                value.id.listen(PasteOffer, offer, PasteOffer.offerEvent);
            },
            .selection => |value| {
                self.selection = null;
                if (value.id) |id| for (self.offers.items) |o| if (o.proxy.proxy.id == id.proxy.id) {
                    self.selection = o;
                    break;
                };
            },
            .primary_selection => |value| {
                self.primary_selection = null;
                if (value.id) |id| for (self.offers.items) |o| if (o.proxy.proxy.id == id.proxy.id) {
                    self.primary_selection = o;
                    break;
                };
            },
            .finished => {},
        }
    }

    fn deinit(self: *PasteDevice) void {
        for (self.offers.items) |o| o.destroy();
        self.offers.deinit(self.allocator);
    }
};

fn isTextMime(mime: []const u8) bool {
    return std.mem.startsWith(u8, mime, "text/") or
        std.mem.eql(u8, mime, "UTF8_STRING") or
        std.mem.eql(u8, mime, "STRING") or
        std.mem.eql(u8, mime, "TEXT");
}

pub fn runPaste(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map, loop: *mainloop.MainLoop, args: []const [:0]const u8) !u8 {
    var primary = false;
    var no_newline = false;
    var list_types = false;
    var requested: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--primary")) {
            primary = true;
        } else if (std.mem.eql(u8, arg, "-n") or std.mem.eql(u8, arg, "--no-newline")) {
            no_newline = true;
        } else if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "--list-types")) {
            list_types = true;
        } else if ((std.mem.eql(u8, arg, "-t") or std.mem.eql(u8, arg, "--type")) and i + 1 < args.len) {
            i += 1;
            requested = args[i];
        }
    }

    const client = native.Client.create(allocator, io, environ, loop, .{}, null, true) catch return 1;
    defer client.destroy();
    const mgr = client.clipboard_manager orelse return 1;
    if (client.seats.items.len == 0) return 1;

    var state = PasteDevice{ .allocator = allocator };
    defer state.deinit();
    const device = mgr.get_data_device(client.seats.items[0].proxy);
    defer device.destroy();
    device.listen(PasteDevice, &state, PasteDevice.deviceEvent);
    client.connection.roundtrip() catch return 1;

    const offer = (if (primary) state.primary_selection else state.selection) orelse return 1;
    const stdout = std.Io.File.stdout();
    if (list_types) {
        for (offer.mimes.items) |m| {
            stdout.writeStreamingAll(io, m) catch return 1;
            stdout.writeStreamingAll(io, "\n") catch return 1;
        }
        return 0;
    }

    const chosen: []const u8 = blk: {
        if (requested) |req| {
            for (offer.mimes.items) |m| if (std.mem.eql(u8, m, req)) break :blk m;
            return 1;
        }
        const preferred = [_][]const u8{ utf8, "UTF8_STRING", "text/plain", "TEXT", "STRING" };
        for (preferred) |pref| {
            for (offer.mimes.items) |m| if (std.mem.eql(u8, m, pref)) break :blk m;
        }
        if (offer.mimes.items.len == 0) return 1;
        break :blk offer.mimes.items[0];
    };

    var fds: [2]i32 = undefined;
    if (linux.pipe2(&fds, .{ .CLOEXEC = true }) != 0) return 1;
    offer.proxy.receive(chosen, fds[1]);
    std.Io.File.close(.{ .handle = fds[1], .flags = .{ .nonblocking = false } }, io);
    client.flush();

    const read_file = std.Io.File{ .handle = fds[0], .flags = .{ .nonblocking = false } };
    defer read_file.close(io);
    var buf: [64 * 1024]u8 = undefined;
    var last_byte: ?u8 = null;
    while (true) {
        var bufs = [_][]u8{&buf};
        const n = read_file.readStreaming(io, &bufs) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return 1,
        };
        if (n == 0) break;
        stdout.writeStreamingAll(io, buf[0..n]) catch return 1;
        last_byte = buf[n - 1];
    }
    if (!no_newline and isTextMime(chosen) and last_byte != '\n') {
        stdout.writeStreamingAll(io, "\n") catch return 1;
    }
    return 0;
}
