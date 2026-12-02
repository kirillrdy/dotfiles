//! Bounded asynchronous text clipboard for the desktop's data-control protocol.
const std = @import("std");
const linux = std.os.linux;
const mainloop = @import("desktop-loop.zig");
const wl = @import("wayland-client");
const input = @import("desktop-input.zig");
const capacity = 4096;
const utf8: [:0]const u8 = "text/plain;charset=utf-8";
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
        if (self.stopped or value.len > capacity) return;
        const manager = self.seat.client.clipboard_manager orelse return;
        const source = self.seat.client.allocator.create(Source) catch return;
        const text = self.seat.client.allocator.dupe(u8, value) catch {
            self.seat.client.allocator.destroy(source);
            return;
        };
        source.* = .{ .device = self, .proxy = manager.create_data_source(), .text = text };
        source.proxy.listen(Source, source, Source.sourceEvent);
        source.proxy.offer(utf8);
        source.proxy.offer("text/plain");
        if (self.source) |previous| previous.destroy();
        self.source = source;
        self.proxy.set_selection(source.proxy);
        self.seat.client.flush();
    }
    pub fn paste(self: *Device, callback: Callback, context: ?*anyopaque) void {
        if (self.stopped) {
            callback(context, null);
            return;
        }
        if (self.source) |source| {
            callback(context, source.text);
            return;
        }
        const offer = self.selection orelse {
            callback(context, null);
            return;
        };
        const mime = offer.mime orelse {
            callback(context, null);
            return;
        };
        var fds: [2]c_int = undefined;
        if (linux.pipe2(&fds, .{ .CLOEXEC = true }) != 0) {
            callback(context, null);
            return;
        }
        const request = self.seat.client.allocator.create(Request) catch {
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
            callback(context, null);
            return;
        };
        request.* = .{ .device = self, .fd = fds[0], .callback = callback, .context = context };
        self.requests.append(self.seat.client.allocator, request) catch {
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
            self.seat.client.allocator.destroy(request);
            callback(context, null);
            return;
        };
        offer.proxy.receive(mime, fds[1]);
        _ = linux.close(fds[1]);
        request.reader = self.seat.client.io.concurrent(Request.readWork, .{request}) catch {
            request.finish(null);
            return;
        };
        request.timer = self.seat.client.loop.timeout(5000, request, Request.timeout);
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
            // Primary selection offers are not tracked; destroy them so they do not leak.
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
    mime: ?[:0]const u8 = null,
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
    text: []u8,
    fn sourceEvent(self: *Source, _: wl.zwlr_data_control_source_v1, event: wl.zwlr_data_control_source_v1.Event) void {
        switch (event) {
            .send => |value| self.write(value.fd),
            .cancelled => {
                if (self.device.source == self) self.device.source = null;
                self.destroy();
            },
        }
    }
    fn write(self: *Source, fd: c_int) void {
        defer _ = linux.close(fd);
        // Text is bounded to PIPE_BUF, so the empty transfer pipe cannot block.
        var offset: usize = 0;
        while (offset < self.text.len) {
            const n = linux.write(fd, self.text.ptr + offset, self.text.len - offset);
            const syscall_error = linux.errno(n);
            if (syscall_error != .SUCCESS) {
                if (syscall_error == .INTR) continue;
                return;
            }
            if (n == 0) return;
            offset += @intCast(n);
        }
    }
    fn destroy(self: *Source) void {
        self.proxy.destroy();
        self.device.seat.client.allocator.free(self.text);
        self.device.seat.client.allocator.destroy(self);
    }
};
const Request = struct {
    device: *Device,
    fd: c_int,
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
        const file: std.Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = false } };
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
    fn timeout(self: *Request) bool {
        self.timer = 0;
        self.finish(null);
        return false;
    }
    fn finish(self: *Request, value: ?[]const u8) void {
        const io = self.device.seat.client.io;
        const a = self.device.seat.client.allocator;
        if (self.reader) |*f| f.cancel(io);
        self.reader = null;
        const pending = self.deliver_source.swap(0, .acq_rel);
        if (pending != 0) _ = self.device.seat.client.loop.remove(pending);
        if (self.timer != 0) _ = self.device.seat.client.loop.remove(self.timer);
        _ = linux.close(self.fd);
        for (self.device.requests.items, 0..) |request, index| if (request == self) {
            _ = self.device.requests.orderedRemove(index);
            break;
        };
        self.callback(self.context, value);
        std.crypto.secureZero(u8, &self.bytes);
        a.destroy(self);
    }
};
