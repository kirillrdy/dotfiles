//! Kernel mode setting without libdrm: connector discovery, modes, the
//! cursor plane and page flips through the DRM ioctls. Frames are drawn by
//! the GPU (desktop-vulkan.zig) into dmabufs registered as framebuffers;
//! dumb buffers only hold the cursor.
const std = @import("std");
const linux = std.os.linux;

pub const Error = error{ DrmFailed, NoDisplays, OutOfMemory };

fn ioctlNumber(comptime dir: u32, comptime nr: u8, comptime T: type) u32 {
    return dir << 30 | @as(u32, @sizeOf(T)) << 16 | @as(u32, 'd') << 8 | nr;
}
const read_write: u32 = 3;
const write_only: u32 = 1;

pub const ModeInfo = extern struct {
    clock: u32 = 0,
    hdisplay: u16 = 0,
    hsync_start: u16 = 0,
    hsync_end: u16 = 0,
    htotal: u16 = 0,
    hskew: u16 = 0,
    vdisplay: u16 = 0,
    vsync_start: u16 = 0,
    vsync_end: u16 = 0,
    vtotal: u16 = 0,
    vscan: u16 = 0,
    vrefresh: u32 = 0,
    flags: u32 = 0,
    type: u32 = 0,
    name: [32]u8 = @splat(0),

    pub const type_preferred: u32 = 1 << 3;

    /// Refresh rate in millihertz, as wl_output reports it.
    pub fn refreshMilli(self: ModeInfo) u32 {
        if (self.htotal == 0 or self.vtotal == 0) return self.vrefresh * 1000;
        var refresh = (@as(u64, self.clock) * 1_000_000 / self.htotal + self.vtotal / 2) / self.vtotal;
        if (self.flags & 0x10 != 0) refresh *= 2; // DRM_MODE_FLAG_INTERLACE
        if (self.flags & 0x20 != 0) refresh /= 2; // DRM_MODE_FLAG_DBLSCAN
        if (self.vscan > 1) refresh /= self.vscan;
        return @intCast(refresh);
    }
};

pub const CardResources = extern struct {
    fb_id_ptr: u64 = 0,
    crtc_id_ptr: u64 = 0,
    connector_id_ptr: u64 = 0,
    encoder_id_ptr: u64 = 0,
    count_fbs: u32 = 0,
    count_crtcs: u32 = 0,
    count_connectors: u32 = 0,
    count_encoders: u32 = 0,
    min_width: u32 = 0,
    max_width: u32 = 0,
    min_height: u32 = 0,
    max_height: u32 = 0,
};

pub const Crtc = extern struct {
    set_connectors_ptr: u64 = 0,
    count_connectors: u32 = 0,
    crtc_id: u32 = 0,
    fb_id: u32 = 0,
    x: u32 = 0,
    y: u32 = 0,
    gamma_size: u32 = 0,
    mode_valid: u32 = 0,
    mode: ModeInfo = .{},
};

pub const Encoder = extern struct {
    encoder_id: u32 = 0,
    encoder_type: u32 = 0,
    crtc_id: u32 = 0,
    possible_crtcs: u32 = 0,
    possible_clones: u32 = 0,
};

pub const Connector = extern struct {
    encoders_ptr: u64 = 0,
    modes_ptr: u64 = 0,
    props_ptr: u64 = 0,
    prop_values_ptr: u64 = 0,
    count_modes: u32 = 0,
    count_props: u32 = 0,
    count_encoders: u32 = 0,
    encoder_id: u32 = 0,
    connector_id: u32 = 0,
    connector_type: u32 = 0,
    connector_type_id: u32 = 0,
    connection: u32 = 0,
    mm_width: u32 = 0,
    mm_height: u32 = 0,
    subpixel: u32 = 0,
    pad: u32 = 0,
};

pub const FbCommand2 = extern struct {
    fb_id: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    pixel_format: u32 = 0,
    flags: u32 = 0,
    handles: [4]u32 = @splat(0),
    pitches: [4]u32 = @splat(0),
    offsets: [4]u32 = @splat(0),
    modifier: [4]u64 = @splat(0),
};

pub const CreateDumb = extern struct {
    height: u32 = 0,
    width: u32 = 0,
    bpp: u32 = 0,
    flags: u32 = 0,
    handle: u32 = 0,
    pitch: u32 = 0,
    size: u64 = 0,
};

pub const MapDumb = extern struct {
    handle: u32 = 0,
    pad: u32 = 0,
    offset: u64 = 0,
};

pub const DestroyDumb = extern struct { handle: u32 = 0 };

/// struct drm_prime_handle and struct drm_gem_close.
const PrimeHandle = extern struct { handle: u32 = 0, flags: u32 = 0, fd: i32 = -1 };
const GemClose = extern struct { handle: u32, pad: u32 = 0 };
/// DRM_CLOEXEC | DRM_RDWR: the descriptor PRIME hands out.
const prime_flags: u32 = 0o2000000 | 0o2;

/// Where one plane lies in a shared buffer.
pub const PlaneLayout = struct { offset: u32, stride: u32 };

/// A GPU buffer shared as a dmabuf: one buffer holding up to four planes.
pub const SharedBuffer = struct {
    fd: i32,
    width: u32,
    height: u32,
    format: u32,
    modifier: u64,
    planes: []const PlaneLayout,
};

/// Registers a dmabuf as a framebuffer on the card open as `fd`. Tiled
/// layouts (NVIDIA's always are) need their modifier, where the driver
/// takes modifiers (`modifiers`); DRM_FORMAT_MOD_INVALID keeps the implicit layout.
pub fn dmabufFramebuffer(fd: i32, modifiers: bool, buffer: SharedBuffer) ?u32 {
    var prime: PrimeHandle = .{ .fd = buffer.fd };
    if (!call(fd, ioctl.prime_fd_to_handle, &prime)) return null;
    // The framebuffer keeps the buffer; the handle is only needed to name it.
    defer closeHandle(fd, prime.handle);
    const explicit = buffer.modifier != modifier_invalid and modifiers;
    var command: FbCommand2 = .{ .width = buffer.width, .height = buffer.height, .pixel_format = buffer.format, .flags = if (explicit) fb_modifiers else 0 };
    for (buffer.planes[0..@min(buffer.planes.len, 4)], 0..) |plane, index| {
        command.handles[index] = prime.handle;
        command.pitches[index] = plane.stride;
        command.offsets[index] = plane.offset;
        if (explicit) command.modifier[index] = buffer.modifier;
    }
    if (!call(fd, ioctl.add_fb2, &command)) return null;
    return command.fb_id;
}

/// A linear 32-bit buffer on the card open as `fd`, shared as a dmabuf: what
/// a GPU of its own draws into for a card without one (a virtual display).
pub fn sharedDumbBuffer(fd: i32, width: u32, height: u32) ?struct { fd: i32, stride: u32 } {
    var request: CreateDumb = .{ .width = width, .height = height, .bpp = 32 };
    if (!call(fd, ioctl.create_dumb, &request)) return null;
    // The dmabuf keeps the buffer.
    defer closeHandle(fd, request.handle);
    var prime: PrimeHandle = .{ .handle = request.handle, .flags = prime_flags };
    if (!call(fd, ioctl.prime_handle_to_fd, &prime)) return null;
    return .{ .fd = prime.fd, .stride = request.pitch };
}

/// Whether the card open as `fd` is driven by the kernel driver `name`.
pub fn driverIs(fd: i32, name: []const u8) bool {
    var buffer: [16]u8 = undefined;
    var version: Version = .{ .name_len = buffer.len, .name = @intFromPtr(&buffer) };
    if (!call(fd, ioctl.version, &version)) return false;
    return std.mem.eql(u8, buffer[0..@min(version.name_len, buffer.len)], name);
}

/// A buffer of `size` bytes on an xe card open as `fd`, made for the display
/// and shared as a dmabuf. xe registers framebuffers only from buffers made
/// for it or not yet mapped by any GPU, so never from ones Vulkan exports.
pub fn xeScanoutBuffer(fd: i32, size: u64) ?i32 {
    var request: XeGemCreate = .{
        // Video memory pages may be 64 KiB.
        .size = std.mem.alignForward(u64, size, 64 * 1024),
        .placement = xePlacement(fd) orelse return null,
        .flags = xe_create_scanout,
        // The display reads past the CPU's caches.
        .cpu_caching = xe_caching_write_combined,
    };
    if (!call(fd, ioctl.xe_gem_create, &request)) return null;
    // The dmabuf keeps the buffer.
    defer closeHandle(fd, request.handle);
    var prime: PrimeHandle = .{ .handle = request.handle, .flags = prime_flags };
    if (!call(fd, ioctl.prime_handle_to_fd, &prime)) return null;
    return prime.fd;
}

/// Where xe places scanout buffers: in video memory where the card has
/// some, as its dumb buffers are, else in system memory.
fn xePlacement(fd: i32) ?u32 {
    var query: XeDeviceQuery = .{ .query = xe_query_mem_regions };
    if (!call(fd, ioctl.xe_device_query, &query)) return null;
    var buffer: [4096]u8 align(8) = undefined;
    if (query.size < @sizeOf(XeMemRegions) or query.size > buffer.len) return null;
    query.data = @intFromPtr(&buffer);
    if (!call(fd, ioctl.xe_device_query, &query)) return null;
    const header: *const XeMemRegions = @ptrCast(&buffer);
    const available = (query.size - @sizeOf(XeMemRegions)) / @sizeOf(XeMemRegion);
    const regions: [*]const XeMemRegion = @ptrCast(@alignCast(buffer[@sizeOf(XeMemRegions)..].ptr));
    var system: ?u32 = null;
    for (regions[0..@min(header.count, available)]) |region| {
        if (region.instance >= 32) continue;
        const bit = @as(u32, 1) << @intCast(region.instance);
        if (region.class == xe_class_vram) return bit;
        if (region.class == xe_class_system and system == null) system = bit;
    }
    return system;
}

/// struct drm_version, for the driver's name.
const Version = extern struct {
    major: i32 = 0,
    minor: i32 = 0,
    patch: i32 = 0,
    name_len: usize = 0,
    name: u64 = 0,
    date_len: usize = 0,
    date: u64 = 0,
    desc_len: usize = 0,
    desc: u64 = 0,
};

/// struct drm_xe_gem_create.
const XeGemCreate = extern struct {
    extensions: u64 = 0,
    size: u64,
    placement: u32,
    flags: u32,
    vm_id: u32 = 0,
    handle: u32 = 0,
    cpu_caching: u16,
    pad: [3]u16 = @splat(0),
    reserved: [2]u64 = @splat(0),
};
const xe_create_scanout: u32 = 1 << 1;
const xe_caching_write_combined: u16 = 2;

/// struct drm_xe_device_query, and the memory regions it lists.
const XeDeviceQuery = extern struct {
    extensions: u64 = 0,
    query: u32,
    size: u32 = 0,
    data: u64 = 0,
    reserved: [2]u64 = @splat(0),
};
const xe_query_mem_regions: u32 = 1;
const XeMemRegions = extern struct { count: u32, pad: u32 };
const XeMemRegion = extern struct {
    class: u16,
    instance: u16,
    min_page_size: u32,
    total_size: u64,
    used: u64,
    cpu_visible_size: u64,
    cpu_visible_used: u64,
    reserved: [6]u64,
};
const xe_class_system: u16 = 0;
const xe_class_vram: u16 = 1;

comptime {
    std.debug.assert(@sizeOf(Version) == 64);
    std.debug.assert(@sizeOf(XeGemCreate) == 56);
    std.debug.assert(@sizeOf(XeDeviceQuery) == 40);
    std.debug.assert(@sizeOf(XeMemRegion) == 88);
}

fn closeHandle(fd: i32, handle: u32) void {
    var request: GemClose = .{ .handle = handle };
    _ = call(fd, ioctl.gem_close, &request);
}

pub const GetCap = extern struct { capability: u64 = 0, value: u64 = 0 };
pub const SetClientCap = extern struct { capability: u64 = 0, value: u64 = 0 };

pub const PlaneResources = extern struct {
    plane_id_ptr: u64 = 0,
    count_planes: u32 = 0,
};

pub const Plane = extern struct {
    plane_id: u32 = 0,
    crtc_id: u32 = 0,
    fb_id: u32 = 0,
    possible_crtcs: u32 = 0,
    gamma_size: u32 = 0,
    count_format_types: u32 = 0,
    format_type_ptr: u64 = 0,
};

pub const Atomic = extern struct {
    flags: u32 = 0,
    count_objs: u32 = 0,
    objs_ptr: u64 = 0,
    count_props_ptr: u64 = 0,
    props_ptr: u64 = 0,
    prop_values_ptr: u64 = 0,
    reserved: u64 = 0,
    user_data: u64 = 0,
};

pub const ObjectProperties = extern struct {
    props_ptr: u64 = 0,
    prop_values_ptr: u64 = 0,
    count_props: u32 = 0,
    obj_id: u32 = 0,
    obj_type: u32 = 0,
};

pub const Property = extern struct {
    values_ptr: u64 = 0,
    enum_blob_ptr: u64 = 0,
    prop_id: u32 = 0,
    flags: u32 = 0,
    name: [32]u8 = @splat(0),
    count_values: u32 = 0,
    count_enum_blobs: u32 = 0,
};

pub const SetProperty = extern struct {
    value: u64 = 0,
    prop_id: u32 = 0,
    obj_id: u32 = 0,
    obj_type: u32 = 0,
};

pub const GetBlob = extern struct {
    blob_id: u32 = 0,
    length: u32 = 0,
    data: u64 = 0,
};

/// struct drm_format_modifier_blob, the header of a plane's IN_FORMATS.
const FormatModifierBlob = extern struct {
    version: u32,
    flags: u32,
    count_formats: u32,
    formats_offset: u32,
    count_modifiers: u32,
    modifiers_offset: u32,
};

/// struct drm_format_modifier: `modifier` applies to the formats whose bits
/// are set in `formats`, counted from the format list's index `offset`.
const FormatModifier = extern struct {
    formats: u64,
    offset: u32,
    pad: u32,
    modifier: u64,
};

/// The modifiers an IN_FORMATS blob allows with `format`, written to `out`.
pub fn formatModifiers(blob: []const u8, format: u32, out: []u64) []u64 {
    if (blob.len < @sizeOf(FormatModifierBlob)) return out[0..0];
    const header = std.mem.bytesToValue(FormatModifierBlob, blob[0..@sizeOf(FormatModifierBlob)]);
    const formats_end = @as(u64, header.formats_offset) + @as(u64, header.count_formats) * 4;
    const modifiers_end = @as(u64, header.modifiers_offset) + @as(u64, header.count_modifiers) * @sizeOf(FormatModifier);
    if (formats_end > blob.len or modifiers_end > blob.len) return out[0..0];
    const index = for (0..header.count_formats) |i| {
        const at = header.formats_offset + i * 4;
        if (std.mem.readInt(u32, blob[at..][0..4], .little) == format) break i;
    } else return out[0..0];
    var count: usize = 0;
    for (0..header.count_modifiers) |i| {
        if (count == out.len) break;
        const at = header.modifiers_offset + i * @sizeOf(FormatModifier);
        const entry = std.mem.bytesToValue(FormatModifier, blob[at..][0..@sizeOf(FormatModifier)]);
        if (index < entry.offset or index - entry.offset >= 64) continue;
        if (entry.formats & (@as(u64, 1) << @intCast(index - entry.offset)) == 0) continue;
        out[count] = entry.modifier;
        count += 1;
    }
    return out[0..count];
}

pub const object_crtc: u32 = 0xcccccccc;
pub const object_connector: u32 = 0xc0c0c0c0;
pub const object_plane: u32 = 0xeeeeeeee;

/// struct drm_event_vblank, the payload of page flip completion events.
pub const VblankEvent = extern struct {
    type: u32,
    length: u32,
    user_data: u64,
    tv_sec: u32,
    tv_usec: u32,
    sequence: u32,
    crtc_id: u32,
};

pub const ioctl = struct {
    pub const version = ioctlNumber(read_write, 0x00, Version);
    pub const xe_device_query = ioctlNumber(read_write, 0x40, XeDeviceQuery);
    pub const xe_gem_create = ioctlNumber(read_write, 0x41, XeGemCreate);
    pub const gem_close = ioctlNumber(write_only, 0x09, GemClose);
    pub const get_cap = ioctlNumber(read_write, 0x0c, GetCap);
    pub const prime_handle_to_fd = ioctlNumber(read_write, 0x2d, PrimeHandle);
    pub const prime_fd_to_handle = ioctlNumber(read_write, 0x2e, PrimeHandle);
    pub const set_client_cap = ioctlNumber(write_only, 0x0d, SetClientCap);
    pub const get_resources = ioctlNumber(read_write, 0xa0, CardResources);
    pub const set_crtc = ioctlNumber(read_write, 0xa2, Crtc);
    pub const get_encoder = ioctlNumber(read_write, 0xa6, Encoder);
    pub const get_connector = ioctlNumber(read_write, 0xa7, Connector);
    pub const remove_fb = ioctlNumber(read_write, 0xaf, u32);
    pub const get_property = ioctlNumber(read_write, 0xaa, Property);
    pub const get_blob = ioctlNumber(read_write, 0xac, GetBlob);
    pub const get_plane_resources = ioctlNumber(read_write, 0xb5, PlaneResources);
    pub const get_plane = ioctlNumber(read_write, 0xb6, Plane);
    pub const object_properties = ioctlNumber(read_write, 0xb9, ObjectProperties);
    pub const set_object_property = ioctlNumber(read_write, 0xba, SetProperty);
    pub const add_fb2 = ioctlNumber(read_write, 0xb8, FbCommand2);
    pub const create_dumb = ioctlNumber(read_write, 0xb2, CreateDumb);
    pub const map_dumb = ioctlNumber(read_write, 0xb3, MapDumb);
    pub const destroy_dumb = ioctlNumber(read_write, 0xb4, DestroyDumb);
    pub const atomic = ioctlNumber(read_write, 0xbc, Atomic);
    pub const syncobj_create = ioctlNumber(read_write, 0xbf, syncobj.Create);
    pub const syncobj_destroy = ioctlNumber(read_write, 0xc0, syncobj.Destroy);
    pub const syncobj_handle_to_fd = ioctlNumber(read_write, 0xc1, syncobj.Handle);
    pub const syncobj_fd_to_handle = ioctlNumber(read_write, 0xc2, syncobj.Handle);
    pub const syncobj_timeline_wait = ioctlNumber(read_write, 0xca, syncobj.TimelineWait);
    pub const syncobj_transfer = ioctlNumber(read_write, 0xcc, syncobj.Transfer);
    pub const syncobj_timeline_signal = ioctlNumber(read_write, 0xcd, syncobj.TimelineArray);
};

const page_flip_event: u32 = 0x01;
const atomic_nonblock: u32 = 0x0200;
const event_flip_complete: u32 = 0x02;
const cap_dumb_buffer: u64 = 0x1;
const cap_cursor_width: u64 = 0x8;
const cap_addfb2_modifiers: u64 = 0x10;
const fb_modifiers: u32 = 1 << 1;
/// DRM_FORMAT_MOD_INVALID: no explicit layout.
pub const modifier_invalid: u64 = 0x00ffffffffffffff;
const cap_cursor_height: u64 = 0x9;
const client_cap_atomic: u64 = 0x3;
const plane_type_primary: u64 = 1;
const plane_type_cursor: u64 = 2;
const format_argb8888: u32 = 0x34325241; // 'AR24'
const connected: u32 = 1;

pub fn call(fd: i32, request: u32, argument: anytype) bool {
    while (true) {
        const result = linux.ioctl(fd, request, @intFromPtr(argument));
        switch (linux.errno(result)) {
            .SUCCESS => return true,
            .INTR, .AGAIN => continue,
            else => return false,
        }
    }
}

/// The kernel's connector names, as wlroots and wlr-randr show them (e.g. eDP-1, HDMI-A-1).
pub fn connectorName(buffer: []u8, kind: u32, index: u32) []const u8 {
    const names = [_][]const u8{ "Unknown", "VGA", "DVI-I", "DVI-D", "DVI-A", "Composite", "SVIDEO", "LVDS", "Component", "DIN", "DP", "HDMI-A", "HDMI-B", "TV", "eDP", "Virtual", "DSI", "DPI", "Writeback", "SPI", "USB" };
    const base = if (kind < names.len) names[kind] else "Unknown";
    return std.fmt.bufPrint(buffer, "{s}-{d}", .{ base, index }) catch base;
}

/// A scan-out buffer: CPU-mapped dumb memory registered as a framebuffer.
pub const Dumb = struct {
    handle: u32 = 0,
    fb: u32 = 0,
    pitch: u32 = 0,
    memory: ?[*]u8 = null,
    size: usize = 0,

    fn create(fd: i32, width: u32, height: u32, format: u32) Error!Dumb {
        var request: CreateDumb = .{ .width = width, .height = height, .bpp = 32 };
        if (!call(fd, ioctl.create_dumb, &request)) return error.DrmFailed;
        var self: Dumb = .{ .handle = request.handle, .pitch = request.pitch, .size = @intCast(request.size) };
        errdefer self.destroy(fd);
        var command: FbCommand2 = .{ .width = width, .height = height, .pixel_format = format };
        command.handles[0] = request.handle;
        command.pitches[0] = request.pitch;
        if (!call(fd, ioctl.add_fb2, &command)) return error.DrmFailed;
        self.fb = command.fb_id;
        var map: MapDumb = .{ .handle = request.handle };
        if (!call(fd, ioctl.map_dumb, &map)) return error.DrmFailed;
        const address = linux.mmap(null, self.size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, @intCast(map.offset));
        if (linux.errno(address) != .SUCCESS) return error.DrmFailed;
        self.memory = @ptrFromInt(address);
        @memset(self.memory.?[0..self.size], 0);
        return self;
    }

    fn destroy(self: *Dumb, fd: i32) void {
        if (self.memory) |memory| _ = linux.munmap(memory, self.size);
        if (self.fb != 0) _ = call(fd, ioctl.remove_fb, &self.fb);
        if (self.handle != 0) {
            var request: DestroyDumb = .{ .handle = self.handle };
            _ = call(fd, ioctl.destroy_dumb, &request);
        }
        self.* = .{};
    }
};

const PrimaryPlane = struct {
    id: u32 = 0,
    fb_id: u32 = 0,
    /// The IN_FORMATS blob: the formats and layout modifiers the plane scans out.
    in_formats: u32 = 0,
    /// IN_FENCE_FD: a fence the flip waits for before scanning out; 0 without it.
    in_fence_fd: u32 = 0,
};

const CursorPlane = struct {
    id: u32 = 0,
    /// FB_ID, CRTC_ID, CRTC_X, CRTC_Y, CRTC_W, CRTC_H, SRC_X, SRC_Y, SRC_W, SRC_H.
    props: [10]u32 = @splat(0),
};

/// A connected display driven by one CRTC.
pub const Display = struct {
    card: *Card,
    connector: u32,
    crtc: u32,
    primary_plane: PrimaryPlane = .{},
    cursor_plane: CursorPlane = .{},
    mode: ModeInfo,
    /// Every mode the connector offers, preferred first as the kernel lists them.
    modes: []ModeInfo = &.{},
    name_buffer: [32]u8 = undefined,
    name_len: usize = 0,
    mm_width: u32 = 0,
    mm_height: u32 = 0,
    /// Whether an atomic commit is pending.
    flipping: bool = false,
    /// True when the pending atomic commit updates only the cursor plane.
    cursor_commit: bool = false,
    /// Desired cursor position in display pixels, and what is currently committed.
    cursor_x: i32 = 0,
    cursor_y: i32 = 0,
    cursor_committed_x: i32 = 0,
    cursor_committed_y: i32 = 0,
    cursor_committed_fb: u32 = 0,
    cursor_shown: bool = false,
    cursor_dirty: bool = false,
    /// When the last flip reached the screen (CLOCK_MONOTONIC seconds and
    /// microseconds, from the vblank event) and its vblank count.
    flip_time: [2]u32 = .{ 0, 0 },
    flip_sequence: u32 = 0,
    /// Whether the display can vary its refresh rate, and whether it does.
    vrr_capable: bool = false,
    vrr_enabled: bool = false,
    /// The first frame sets the mode; later ones flip.
    modeset: bool = false,
    /// Called when an atomic commit finished (`primary` is false for cursor-only commits).
    on_flip: ?*const fn (?*anyopaque, bool) void = null,
    context: ?*anyopaque = null,

    pub fn name(self: *const Display) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    pub fn width(self: *const Display) u32 {
        return self.mode.hdisplay;
    }

    pub fn height(self: *const Display) u32 {
        return self.mode.vdisplay;
    }

    pub const Shown = enum { shown, flipping, failed };

    fn cursorVisible(self: *const Display) bool {
        const card = self.card;
        if (!card.cursor_visible or !card.cursor_hardware or self.cursor_plane.id == 0) return false;
        const cw: i32 = @intCast(card.cursor_size[0]);
        const ch: i32 = @intCast(card.cursor_size[1]);
        const w: i32 = @intCast(self.width());
        const h: i32 = @intCast(self.height());
        return self.cursor_x + cw > 0 and self.cursor_y + ch > 0 and self.cursor_x < w and self.cursor_y < h;
    }

    fn cursorPropValues(self: *const Display, visible: bool, fb: u32) [10]u64 {
        if (!visible) return @splat(0);
        const cw: u64 = self.card.cursor_size[0];
        const ch: u64 = self.card.cursor_size[1];
        return .{
            fb,
            self.crtc,
            @bitCast(@as(i64, self.cursor_x)),
            @bitCast(@as(i64, self.cursor_y)),
            cw,
            ch,
            0,
            0,
            cw << 16,
            ch << 16,
        };
    }

    /// Scans out framebuffer `fb`: the first frame sets the mode and shows at
    /// once; later ones flip atomically at the next vblank (folding in any
    /// pending cursor update) and report it through on_flip. The flip waits
    /// for `fence` (a sync_file, or -1): the GPU finishing the frame.
    pub fn show(self: *Display, fb: u32, fence: i32) Shown {
        if (self.flipping or !self.card.active) return .failed;
        // Without IN_FENCE_FD (and for mode sets) the frame is waited for here.
        const fenced = fence >= 0 and self.modeset and self.primary_plane.in_fence_fd != 0;
        if (fence >= 0 and !fenced) {
            var poll = [_]linux.pollfd{.{ .fd = fence, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&poll, 1, 1000);
        }
        if (!self.modeset) {
            var connectors = [_]u32{self.connector};
            var request: Crtc = .{ .set_connectors_ptr = @intFromPtr(&connectors), .count_connectors = 1, .crtc_id = self.crtc, .fb_id = fb, .mode_valid = 1, .mode = self.mode };
            if (!call(self.card.fd, ioctl.set_crtc, &request)) return .failed;
            self.modeset = true;
            self.cursor_shown = false;
            self.cursor_committed_fb = 0;
            self.cursor_dirty = true;
            self.commitCursor();
            return .shown;
        }
        if (self.primary_plane.id == 0) return .failed;
        const with_cursor = self.cursor_dirty and self.cursor_plane.id != 0;
        const want_visible = if (with_cursor) self.cursorVisible() else false;
        const want_fb: u32 = if (want_visible) self.card.cursors[self.card.cursor_front].fb else 0;
        var objs = [_]u32{ self.primary_plane.id, self.cursor_plane.id };
        const primary_count: u32 = if (fenced) 2 else 1;
        var counts = [_]u32{ primary_count, 10 };
        var props: [12]u32 = undefined;
        var values: [12]u64 = undefined;
        props[0] = self.primary_plane.fb_id;
        values[0] = fb;
        if (fenced) {
            props[1] = self.primary_plane.in_fence_fd;
            values[1] = @intCast(fence);
        }
        @memcpy(props[primary_count..][0..10], &self.cursor_plane.props);
        if (with_cursor) @memcpy(values[primary_count..][0..10], &self.cursorPropValues(want_visible, want_fb));
        var request: Atomic = .{
            .flags = atomic_nonblock | page_flip_event,
            .count_objs = if (with_cursor) 2 else 1,
            .objs_ptr = @intFromPtr(&objs),
            .count_props_ptr = @intFromPtr(&counts),
            .props_ptr = @intFromPtr(&props),
            .prop_values_ptr = @intFromPtr(&values),
            .user_data = @intFromPtr(self),
        };
        var used_cursor = with_cursor;
        if (!call(self.card.fd, ioctl.atomic, &request)) {
            if (with_cursor) {
                // Retry the primary flip alone if the cursor plane rejected the commit.
                used_cursor = false;
                self.cursor_dirty = false;
                request.count_objs = 1;
                if (!call(self.card.fd, ioctl.atomic, &request)) {
                    self.modeset = false;
                    return .failed;
                }
            } else {
                self.modeset = false;
                return .failed;
            }
        }
        self.flipping = true;
        self.cursor_commit = false;
        if (used_cursor) self.markCursorCommitted(want_visible, want_fb);
        return .flipping;
    }

    fn cursorMatchesCommitted(self: *const Display, want_visible: bool, want_fb: u32) bool {
        if (!want_visible and !self.cursor_shown) return true;
        return want_visible and self.cursor_shown and self.cursor_x == self.cursor_committed_x and self.cursor_y == self.cursor_committed_y and want_fb == self.cursor_committed_fb;
    }

    fn markCursorCommitted(self: *Display, visible: bool, fb: u32) void {
        self.cursor_dirty = false;
        self.cursor_shown = visible;
        self.cursor_committed_fb = fb;
        self.cursor_committed_x = self.cursor_x;
        self.cursor_committed_y = self.cursor_y;
    }

    /// Places the cursor image's top-left corner, in this display's pixels.
    pub fn moveCursor(self: *Display, x: i32, y: i32) void {
        self.cursor_x = x;
        self.cursor_y = y;
        if (!self.card.active or !self.card.cursor_hardware) return;
        const want_visible = self.cursorVisible();
        const want_fb: u32 = if (want_visible) self.card.cursors[self.card.cursor_front].fb else 0;
        if (!self.cursor_dirty and self.cursorMatchesCommitted(want_visible, want_fb)) return;
        self.cursor_dirty = true;
        self.commitCursor();
    }

    fn commitCursor(self: *Display) void {
        if (!self.card.active or !self.modeset or self.flipping or !self.cursor_dirty or self.cursor_plane.id == 0) return;
        const want_visible = self.cursorVisible();
        const want_fb: u32 = if (want_visible) self.card.cursors[self.card.cursor_front].fb else 0;
        if (self.cursorMatchesCommitted(want_visible, want_fb)) {
            self.cursor_dirty = false;
            return;
        }
        var objs = [_]u32{self.cursor_plane.id};
        var counts = [_]u32{10};
        var props = self.cursor_plane.props;
        var values = self.cursorPropValues(want_visible, want_fb);
        var request: Atomic = .{
            .flags = atomic_nonblock | page_flip_event,
            .count_objs = 1,
            .objs_ptr = @intFromPtr(&objs),
            .count_props_ptr = @intFromPtr(&counts),
            .props_ptr = @intFromPtr(&props),
            .prop_values_ptr = @intFromPtr(&values),
            .user_data = @intFromPtr(self),
        };
        if (!call(self.card.fd, ioctl.atomic, &request)) {
            self.cursor_dirty = false;
            return;
        }
        self.flipping = true;
        self.cursor_commit = true;
        self.markCursorCommitted(want_visible, want_fb);
    }

    /// Turns the display off until the next frame sets its mode again.
    pub fn disable(self: *Display) void {
        if (!self.card.active) return;
        var request: Crtc = .{ .crtc_id = self.crtc };
        _ = call(self.card.fd, ioctl.set_crtc, &request);
        self.modeset = false;
        self.flipping = false;
        self.cursor_commit = false;
        self.cursor_shown = false;
    }

    fn flipped(self: *Display, event: *const VblankEvent) void {
        if (!self.flipping) return;
        self.flip_time = .{ event.tv_sec, event.tv_usec };
        self.flip_sequence = event.sequence;
        self.flipping = false;
        const primary = !self.cursor_commit;
        self.cursor_commit = false;
        if (self.on_flip) |callback| callback(self.context, primary);
        if (self.cursor_dirty and !self.flipping) self.commitCursor();
    }

    /// Turns variable refresh on or off, as the CRTC's VRR_ENABLED property.
    pub fn setAdaptiveSync(self: *Display, enabled: bool) bool {
        if (enabled == self.vrr_enabled) return true;
        if (enabled and !self.vrr_capable) return false;
        const property = self.card.findProperty(self.crtc, object_crtc, "VRR_ENABLED") orelse return false;
        var request: SetProperty = .{ .value = @intFromBool(enabled), .prop_id = property.id, .obj_id = self.crtc, .obj_type = object_crtc };
        if (!call(self.card.fd, ioctl.set_object_property, &request)) return false;
        self.vrr_enabled = enabled;
        return true;
    }

    /// Switches to another of the connector's modes at the next frame.
    pub fn setMode(self: *Display, mode: ModeInfo) void {
        if (std.meta.eql(mode, self.mode)) return;
        self.mode = mode;
        self.modeset = false;
    }

    fn destroy(self: *Display) void {
        self.card.allocator.free(self.modes);
    }
};

/// A DRM device opened through the session, with its connected displays.
pub const Card = struct {
    allocator: std.mem.Allocator,
    fd: i32,
    displays: std.ArrayList(*Display) = .empty,
    /// False while the session is switched away; flips wait for resumption.
    active: bool = true,
    /// Double-buffered cursor image shared by every display.
    cursors: [2]Dumb = .{ .{}, .{} },
    cursor_front: usize = 0,
    cursor_size: [2]u32 = .{ 64, 64 },
    cursor_hotspot: [2]i32 = .{ 0, 0 },
    cursor_visible: bool = false,
    /// Whether framebuffers may carry layout modifiers.
    modifiers: bool = false,
    /// False when software cursor is requested (e.g. rotated displays or tests).
    cursor_hardware: bool = true,
    /// Called before a display that was unplugged is freed.
    on_remove: ?*const fn (?*anyopaque, *Display) void = null,
    remove_context: ?*anyopaque = null,

    pub fn cursorBuffer(self: *const Card) *const Dumb {
        return &self.cursors[self.cursor_front];
    }

    pub fn init(allocator: std.mem.Allocator, fd: i32) Error!*Card {
        var cap: GetCap = .{ .capability = cap_dumb_buffer };
        if (!call(fd, ioctl.get_cap, &cap) or cap.value == 0) return error.DrmFailed;
        var atomic_cap: SetClientCap = .{ .capability = client_cap_atomic, .value = 1 };
        if (!call(fd, ioctl.set_client_cap, &atomic_cap)) return error.DrmFailed;
        const self = try allocator.create(Card);
        self.* = .{ .allocator = allocator, .fd = fd };
        var modifiers: GetCap = .{ .capability = cap_addfb2_modifiers };
        self.modifiers = call(fd, ioctl.get_cap, &modifiers) and modifiers.value != 0;
        var width: GetCap = .{ .capability = cap_cursor_width };
        var height: GetCap = .{ .capability = cap_cursor_height };
        if (call(fd, ioctl.get_cap, &width) and call(fd, ioctl.get_cap, &height) and width.value > 0 and height.value > 0) {
            self.cursor_size = .{ @intCast(@min(width.value, 256)), @intCast(@min(height.value, 256)) };
        }
        return self;
    }

    pub fn deinit(self: *Card) void {
        for (&self.cursors) |*buffer| buffer.destroy(self.fd);
        for (self.displays.items) |display| {
            display.destroy();
            self.allocator.destroy(display);
        }
        self.displays.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// Finds connected connectors with a free CRTC; returns displays added since the last scan.
    pub fn scan(self: *Card, added: *std.ArrayList(*Display)) Error!void {
        const allocator = self.allocator;
        var resources: CardResources = .{};
        if (!call(self.fd, ioctl.get_resources, &resources)) return error.DrmFailed;
        const crtcs = try allocator.alloc(u32, resources.count_crtcs);
        defer allocator.free(crtcs);
        const connectors = try allocator.alloc(u32, resources.count_connectors);
        defer allocator.free(connectors);
        const encoders = try allocator.alloc(u32, resources.count_encoders);
        defer allocator.free(encoders);
        resources = .{ .crtc_id_ptr = @intFromPtr(crtcs.ptr), .connector_id_ptr = @intFromPtr(connectors.ptr), .encoder_id_ptr = @intFromPtr(encoders.ptr), .count_crtcs = @intCast(crtcs.len), .count_connectors = @intCast(connectors.len), .count_encoders = @intCast(encoders.len) };
        if (!call(self.fd, ioctl.get_resources, &resources)) return error.DrmFailed;
        const present = connectors[0..@min(connectors.len, resources.count_connectors)];
        // Remove displays whose dynamic connector (e.g. DP MST) vanished from resources.
        var existing = self.displays.items.len;
        while (existing > 0) {
            existing -= 1;
            const display = self.displays.items[existing];
            if (std.mem.indexOfScalar(u32, present, display.connector) == null) self.remove(display);
        }
        for (present) |connector_id| {
            const known = for (self.displays.items) |display| {
                if (display.connector == connector_id) break display;
            } else null;
            const info = self.connector(connector_id) orelse {
                if (known) |display| self.remove(display);
                continue;
            };
            defer info.deinit(allocator);
            if (info.header.connection != connected or info.modes.len == 0) {
                // A display that was unplugged.
                if (known) |display| self.remove(display);
                continue;
            }
            if (known != null) continue;
            const crtc = self.freeCrtc(info.encoders, crtcs[0..@min(crtcs.len, resources.count_crtcs)]) orelse continue;
            var mode = info.modes[0];
            for (info.modes) |candidate| if (candidate.type & ModeInfo.type_preferred != 0) {
                mode = candidate;
                break;
            };
            const planes = self.findPlanes(crtc.index);
            const display = try allocator.create(Display);
            errdefer allocator.destroy(display);
            const modes = try allocator.dupe(ModeInfo, info.modes);
            errdefer allocator.free(modes);
            display.* = .{ .card = self, .connector = connector_id, .crtc = crtc.id, .primary_plane = planes.primary, .cursor_plane = planes.cursor, .mode = mode, .mm_width = info.header.mm_width, .mm_height = info.header.mm_height, .modes = modes };
            display.name_len = connectorName(&display.name_buffer, info.header.connector_type, info.header.connector_type_id).len;
            if (self.findProperty(connector_id, object_connector, "vrr_capable")) |property| display.vrr_capable = property.value != 0;
            if (self.findProperty(crtc.id, object_crtc, "VRR_ENABLED")) |property| display.vrr_enabled = property.value != 0;
            try self.displays.append(allocator, display);
            errdefer _ = self.displays.pop();
            try added.append(allocator, display);
        }
    }

    const ConnectorInfo = struct {
        header: Connector,
        modes_alloc: []ModeInfo,
        encoders_alloc: []u32,
        modes: []ModeInfo,
        encoders: []u32,

        fn deinit(self: ConnectorInfo, allocator: std.mem.Allocator) void {
            allocator.free(self.modes_alloc);
            allocator.free(self.encoders_alloc);
        }
    };

    fn connector(self: *Card, id: u32) ?ConnectorInfo {
        const allocator = self.allocator;
        var header: Connector = .{ .connector_id = id };
        if (!call(self.fd, ioctl.get_connector, &header)) return null;
        // The counts may change between calls when a display is plugged in; retry until stable.
        for (0..4) |_| {
            const modes = allocator.alloc(ModeInfo, header.count_modes) catch return null;
            const encoders = allocator.alloc(u32, header.count_encoders) catch {
                allocator.free(modes);
                return null;
            };
            var full: Connector = .{ .connector_id = id, .modes_ptr = @intFromPtr(modes.ptr), .count_modes = @intCast(modes.len), .encoders_ptr = @intFromPtr(encoders.ptr), .count_encoders = @intCast(encoders.len) };
            if (call(self.fd, ioctl.get_connector, &full) and full.count_modes <= modes.len and full.count_encoders <= encoders.len) {
                return .{ .header = full, .modes_alloc = modes, .encoders_alloc = encoders, .modes = modes[0..full.count_modes], .encoders = encoders[0..full.count_encoders] };
            }
            allocator.free(modes);
            allocator.free(encoders);
            header = full;
        }
        return null;
    }

    fn freeCrtc(self: *Card, encoder_ids: []const u32, crtcs: []const u32) ?struct { id: u32, index: u5 } {
        for (encoder_ids) |encoder_id| {
            var encoder: Encoder = .{ .encoder_id = encoder_id };
            if (!call(self.fd, ioctl.get_encoder, &encoder)) continue;
            for (crtcs, 0..) |crtc, index| {
                if (index >= 32) break;
                if (encoder.possible_crtcs & (@as(u32, 1) << @intCast(index)) == 0) continue;
                const used = for (self.displays.items) |display| {
                    if (display.crtc == crtc) break true;
                } else false;
                if (!used) return .{ .id = crtc, .index = @intCast(index) };
            }
        }
        return null;
    }

    const Planes = struct { primary: PrimaryPlane = .{}, cursor: CursorPlane = .{} };

    /// Finds the primary and cursor planes compatible with `crtc_index`, with their atomic property IDs.
    fn findPlanes(self: *Card, crtc_index: u5) Planes {
        var result: Planes = .{};
        var resources: PlaneResources = .{};
        if (!call(self.fd, ioctl.get_plane_resources, &resources) or resources.count_planes == 0) return result;
        const ids = self.allocator.alloc(u32, resources.count_planes) catch return result;
        defer self.allocator.free(ids);
        resources = .{ .plane_id_ptr = @intFromPtr(ids.ptr), .count_planes = @intCast(ids.len) };
        if (!call(self.fd, ioctl.get_plane_resources, &resources)) return result;
        const mask = @as(u32, 1) << crtc_index;
        for (ids[0..@min(ids.len, resources.count_planes)]) |plane_id| {
            var plane: Plane = .{ .plane_id = plane_id };
            if (!call(self.fd, ioctl.get_plane, &plane)) continue;
            if (plane.possible_crtcs & mask == 0) continue;
            const kind = (self.findProperty(plane_id, object_plane, "type") orelse continue).value;
            if (kind == plane_type_primary and result.primary.id == 0) {
                const used = for (self.displays.items) |display| {
                    if (display.primary_plane.id == plane_id) break true;
                } else false;
                if (!used) if (self.findProperty(plane_id, object_plane, "FB_ID")) |fb_prop| {
                    const in_formats: u32 = if (self.findProperty(plane_id, object_plane, "IN_FORMATS")) |prop| @truncate(prop.value) else 0;
                    const in_fence_fd: u32 = if (self.findProperty(plane_id, object_plane, "IN_FENCE_FD")) |prop| prop.id else 0;
                    result.primary = .{ .id = plane_id, .fb_id = fb_prop.id, .in_formats = in_formats, .in_fence_fd = in_fence_fd };
                };
            } else if (kind == plane_type_cursor and result.cursor.id == 0) {
                const used = for (self.displays.items) |display| {
                    if (display.cursor_plane.id == plane_id) break true;
                } else false;
                if (!used) {
                    const names = [_][]const u8{ "FB_ID", "CRTC_ID", "CRTC_X", "CRTC_Y", "CRTC_W", "CRTC_H", "SRC_X", "SRC_Y", "SRC_W", "SRC_H" };
                    var props: [10]u32 = @splat(0);
                    var complete = true;
                    for (names, 0..) |name, i| {
                        if (self.findProperty(plane_id, object_plane, name)) |prop| {
                            props[i] = prop.id;
                        } else {
                            complete = false;
                            break;
                        }
                    }
                    if (complete) result.cursor = .{ .id = plane_id, .props = props };
                }
            }
        }
        return result;
    }

    pub fn remove(self: *Card, display: *Display) void {
        if (self.on_remove) |callback| callback(self.remove_context, display);
        for (self.displays.items, 0..) |candidate, index| if (candidate == display) {
            _ = self.displays.orderedRemove(index);
            break;
        };
        display.destroy();
        self.allocator.destroy(display);
    }

    /// A DRM object's property by name, with its current value.
    pub fn findProperty(self: *Card, object: u32, kind: u32, name: []const u8) ?struct { id: u32, value: u64 } {
        var ids: [64]u32 = undefined;
        var values: [64]u64 = undefined;
        var request: ObjectProperties = .{ .props_ptr = @intFromPtr(&ids), .prop_values_ptr = @intFromPtr(&values), .count_props = ids.len, .obj_id = object, .obj_type = kind };
        if (!call(self.fd, ioctl.object_properties, &request) or request.count_props > ids.len) return null;
        for (ids[0..@min(request.count_props, ids.len)], values[0..@min(request.count_props, ids.len)]) |id, value| {
            var property: Property = .{ .prop_id = id };
            if (!call(self.fd, ioctl.get_property, &property)) continue;
            const length = std.mem.indexOfScalar(u8, &property.name, 0) orelse property.name.len;
            if (std.mem.eql(u8, property.name[0..length], name)) return .{ .id = id, .value = value };
        }
        return null;
    }

    /// Registers a GPU buffer shared as a dmabuf as a framebuffer, for `Display.show`.
    pub fn addFramebuffer(self: *Card, buffer: SharedBuffer) ?u32 {
        return dmabufFramebuffer(self.fd, self.modifiers, buffer);
    }

    /// The layout modifiers `display`'s primary plane scans out `format` in,
    /// written to `out`; empty when the driver doesn't list them.
    pub fn scanoutModifiers(self: *Card, display: *const Display, format: u32, out: []u64) []u64 {
        const blob_id = display.primary_plane.in_formats;
        if (!self.modifiers or blob_id == 0) return out[0..0];
        var request: GetBlob = .{ .blob_id = blob_id };
        if (!call(self.fd, ioctl.get_blob, &request) or request.length == 0) return out[0..0];
        const data = self.allocator.alloc(u8, request.length) catch return out[0..0];
        defer self.allocator.free(data);
        request.data = @intFromPtr(data.ptr);
        if (!call(self.fd, ioctl.get_blob, &request) or request.length > data.len) return out[0..0];
        return formatModifiers(data[0..request.length], format, out);
    }

    pub fn removeFramebuffer(self: *Card, fb: u32) void {
        var id = fb;
        _ = call(self.fd, ioctl.remove_fb, &id);
    }

    /// Shows premultiplied ARGB `pixels` (`width` wide) as the cursor on every
    /// display, or hides it when null. Images larger than the cursor plane are cropped.
    pub fn setCursor(self: *Card, pixels: ?[]const u32, width: u32, hotspot: [2]i32) void {
        self.cursor_visible = false;
        if (pixels) |image| if (width > 0) {
            const next = 1 - self.cursor_front;
            if (self.cursors[next].handle == 0) self.cursors[next] = Dumb.create(self.fd, self.cursor_size[0], self.cursor_size[1], format_argb8888) catch return;
            const memory = self.cursors[next].memory.?;
            @memset(memory[0..self.cursors[next].size], 0);
            const height = image.len / width;
            for (0..@min(height, self.cursor_size[1])) |row| {
                const line: [*]u32 = @ptrCast(@alignCast(memory + row * self.cursors[next].pitch));
                const count = @min(width, self.cursor_size[0]);
                @memcpy(line[0..count], image[row * width ..][0..count]);
            }
            self.cursor_front = next;
            self.cursor_hotspot = hotspot;
            self.cursor_visible = true;
        };
        // Without the plane, the image is only kept for drawing into frames.
        if (!self.active or !self.cursor_hardware) return;
        for (self.displays.items) |display| {
            display.cursor_dirty = true;
            display.commitCursor();
        }
    }

    /// Handles page flip events read from the device; `bytes` is 8-aligned.
    pub fn handleEvents(self: *Card, bytes: []const u8) void {
        var offset: usize = 0;
        while (offset + @sizeOf(VblankEvent) <= bytes.len) {
            const event: *const VblankEvent = @ptrCast(@alignCast(&bytes[offset]));
            if (event.length < 8) break;
            if (event.type == event_flip_complete) {
                for (self.displays.items) |display| if (@intFromPtr(display) == event.user_data) {
                    display.flipped(event);
                    break;
                };
            }
            offset += event.length;
        }
    }

    /// The session was switched away: flips stop and master is released by the session.
    pub fn pause(self: *Card) void {
        self.active = false;
        for (self.displays.items) |display| {
            display.flipping = false;
            display.cursor_commit = false;
        }
    }

    /// The session is back: every display sets its mode again.
    pub fn resumeWith(self: *Card, fd: i32) void {
        self.fd = fd;
        self.active = true;
        for (self.displays.items) |display| {
            display.modeset = false;
            display.cursor_shown = false;
        }
    }
};

test "IN_FORMATS blobs list the modifiers of one format" {
    const xr24: u32 = 0x34325258;
    const ar24: u32 = 0x34325241;
    const nv12: u32 = 0x3231564e;
    const Blob = extern struct {
        header: FormatModifierBlob,
        formats: [3]u32,
        pad: u32 = 0,
        modifiers: [3]FormatModifier,
    };
    const blob: Blob = .{
        .header = .{ .version = 1, .flags = 0, .count_formats = 3, .formats_offset = 24, .count_modifiers = 3, .modifiers_offset = 40 },
        .formats = .{ ar24, xr24, nv12 },
        .modifiers = .{
            .{ .formats = 0b111, .offset = 0, .pad = 0, .modifier = 0 },
            .{ .formats = 0b011, .offset = 0, .pad = 0, .modifier = 0x0100000000000009 },
            .{ .formats = 0b100, .offset = 0, .pad = 0, .modifier = 0x0100000000000002 },
        },
    };
    try std.testing.expectEqual(@as(usize, 24), @offsetOf(Blob, "formats"));
    try std.testing.expectEqual(@as(usize, 40), @offsetOf(Blob, "modifiers"));
    const bytes = std.mem.asBytes(&blob);
    var out: [8]u64 = undefined;
    try std.testing.expectEqualSlices(u64, &.{ 0, 0x0100000000000009 }, formatModifiers(bytes, xr24, &out));
    try std.testing.expectEqualSlices(u64, &.{ 0, 0x0100000000000002 }, formatModifiers(bytes, nv12, &out));
    try std.testing.expectEqual(@as(usize, 0), formatModifiers(bytes, 0x36314752, &out).len);
    // A truncated blob lists nothing rather than reading past its end.
    try std.testing.expectEqual(@as(usize, 0), formatModifiers(bytes[0..48], xr24, &out).len);
}

test "atomic cursor properties encode signed coordinates and 16.16 source sizes" {
    var card: Card = .{ .allocator = std.testing.allocator, .fd = -1, .cursor_size = .{ 256, 256 }, .cursor_visible = true };
    var display: Display = .{
        .card = &card,
        .connector = 1,
        .crtc = 42,
        .cursor_plane = .{ .id = 7 },
        .mode = .{ .hdisplay = 2880, .vdisplay = 1800 },
        .cursor_x = -8,
        .cursor_y = -4,
    };
    try std.testing.expect(display.cursorVisible());
    const shown = display.cursorPropValues(true, 99);
    try std.testing.expectEqual(@as(u64, 99), shown[0]);
    try std.testing.expectEqual(@as(u64, 42), shown[1]);
    try std.testing.expectEqual(@as(i64, -8), @as(i64, @bitCast(shown[2])));
    try std.testing.expectEqual(@as(i64, -4), @as(i64, @bitCast(shown[3])));
    try std.testing.expectEqual(@as(u64, 256), shown[4]);
    try std.testing.expectEqual(@as(u64, 256), shown[5]);
    try std.testing.expectEqual(@as(u64, 0), shown[6]);
    try std.testing.expectEqual(@as(u64, 0), shown[7]);
    try std.testing.expectEqual(@as(u64, 256 << 16), shown[8]);
    try std.testing.expectEqual(@as(u64, 256 << 16), shown[9]);

    const hidden = display.cursorPropValues(false, 0);
    for (hidden) |value| try std.testing.expectEqual(@as(u64, 0), value);

    display.cursor_x = -256;
    try std.testing.expect(!display.cursorVisible());
    display.cursor_x = 2880;
    try std.testing.expect(!display.cursorVisible());
}

// DRM timeline synchronization objects without libdrm, for explicit sync
// (linux-drm-syncobj-v1): importing clients' timelines, waiting for their
// acquire points, and signalling release points from GPU fences.
pub const syncobj = struct {
    pub const Create = extern struct { handle: u32 = 0, flags: u32 = 0 };
    pub const Destroy = extern struct { handle: u32 = 0, pad: u32 = 0 };
    pub const Handle = extern struct { handle: u32 = 0, flags: u32 = 0, fd: i32 = -1, pad: u32 = 0, point: u64 = 0 };
    pub const Transfer = extern struct { src_handle: u32 = 0, dst_handle: u32 = 0, src_point: u64 = 0, dst_point: u64 = 0, flags: u32 = 0, pad: u32 = 0 };
    pub const TimelineArray = extern struct { handles: u64 = 0, points: u64 = 0, count_handles: u32 = 0, flags: u32 = 0 };
    pub const TimelineWait = extern struct { handles: u64 = 0, points: u64 = 0, timeout_nsec: i64 = 0, count_handles: u32 = 0, flags: u32 = 0, first_signaled: u32 = 0, pad: u32 = 0, deadline_nsec: u64 = 0 };

    const export_sync_file: u32 = 1 << 0;
    const import_sync_file: u32 = 1 << 0;
    const wait_for_submit: u32 = 1 << 1;
    const wait_available: u32 = 1 << 2;
    pub const cap_syncobj_timeline: u64 = 0x14;

    /// Whether the device supports timeline syncobjs.
    pub fn supported(fd: i32) bool {
        var cap: GetCap = .{ .capability = cap_syncobj_timeline };
        return call(fd, ioctl.get_cap, &cap) and cap.value != 0;
    }

    /// A syncobj handle on a DRM device.
    pub const Timeline = struct {
        device: i32,
        handle: u32,

        /// Takes a client's timeline descriptor.
        pub fn import(device: i32, fd: i32) ?Timeline {
            var request: Handle = .{ .fd = fd };
            if (!call(device, ioctl.syncobj_fd_to_handle, &request)) return null;
            return .{ .device = device, .handle = request.handle };
        }

        pub fn create(device: i32) ?Timeline {
            var request: Create = .{};
            if (!call(device, ioctl.syncobj_create, &request)) return null;
            return .{ .device = device, .handle = request.handle };
        }

        pub fn destroy(self: Timeline) void {
            var request: Destroy = .{ .handle = self.handle };
            _ = call(self.device, ioctl.syncobj_destroy, &request);
        }

        /// Waits until `point` has a fence (submitted), up to `timeout_ns`, without
        /// waiting for the GPU work itself.
        pub fn waitSubmitted(self: Timeline, io: std.Io, point: u64, timeout_ns: i64) bool {
            return self.wait(io, point, timeout_ns, wait_for_submit | wait_available);
        }

        /// Whether `point` has signalled, waiting up to `timeout_ns`.
        pub fn waitSignalled(self: Timeline, io: std.Io, point: u64, timeout_ns: i64) bool {
            return self.wait(io, point, timeout_ns, wait_for_submit);
        }

        fn wait(self: Timeline, io: std.Io, point: u64, timeout_ns: i64, flags: u32) bool {
            var handle = self.handle;
            var value = point;
            const now: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
            const deadline = now + timeout_ns;
            var request: TimelineWait = .{ .handles = @intFromPtr(&handle), .points = @intFromPtr(&value), .timeout_nsec = deadline, .count_handles = 1, .flags = flags };
            return call(self.device, ioctl.syncobj_timeline_wait, &request);
        }

        /// A sync_file of the fence at `point`, for the GPU to wait on.
        pub fn exportPoint(self: Timeline, point: u64) ?i32 {
            const binary = create(self.device) orelse return null;
            defer binary.destroy();
            var move: Transfer = .{ .src_handle = self.handle, .src_point = point, .dst_handle = binary.handle };
            if (!call(self.device, ioctl.syncobj_transfer, &move)) return null;
            var request: Handle = .{ .handle = binary.handle, .flags = export_sync_file };
            if (!call(self.device, ioctl.syncobj_handle_to_fd, &request)) return null;
            return request.fd;
        }

        /// Makes `point` signal when the GPU fence in `sync_file` does.
        pub fn importPoint(self: Timeline, point: u64, sync_file: i32) bool {
            const binary = create(self.device) orelse return false;
            defer binary.destroy();
            var request: Handle = .{ .handle = binary.handle, .flags = import_sync_file, .fd = sync_file };
            if (!call(self.device, ioctl.syncobj_fd_to_handle, &request)) return false;
            var move: Transfer = .{ .src_handle = binary.handle, .dst_handle = self.handle, .dst_point = point };
            return call(self.device, ioctl.syncobj_transfer, &move);
        }

        /// Signals `point` now, from the CPU.
        pub fn signal(self: Timeline, point: u64) bool {
            var handle = self.handle;
            var value = point;
            var request: TimelineArray = .{ .handles = @intFromPtr(&handle), .points = @intFromPtr(&value), .count_handles = 1 };
            return call(self.device, ioctl.syncobj_timeline_signal, &request);
        }
    };

    test "integration: timeline points signal, export and import on every GPU" {
        if (!@import("options").integration_tests) return error.SkipZigTest;
        var tested: usize = 0;
        var name_buffer: [32]u8 = undefined;
        for (128..136) |minor| {
            const path = std.fmt.bufPrintSentinel(&name_buffer, "/dev/dri/renderD{d}", .{minor}, 0) catch unreachable;
            const device_file = std.Io.Dir.cwd().openFile(std.testing.io, path, .{ .mode = .read_write }) catch continue;
            defer device_file.close(std.testing.io);
            const device = device_file.handle;
            if (!supported(device)) {
                std.debug.print("{s}: no timeline syncobjs\n", .{path});
                continue;
            }
            // A client's timeline, shared as a descriptor.
            const client = Timeline.create(device) orelse return error.Create;
            defer client.destroy();
            var shared: Handle = .{ .handle = client.handle };
            try std.testing.expect(call(device, ioctl.syncobj_handle_to_fd, &shared));
            const imported = Timeline.import(device, shared.fd) orelse return error.Import;
            _ = linux.close(shared.fd);
            defer imported.destroy();
            // An unsubmitted acquire point is not waited on forever.
            try std.testing.expect(!imported.waitSubmitted(std.testing.io, 1, 10 * std.time.ns_per_ms));
            try std.testing.expect(client.signal(1));
            try std.testing.expect(imported.waitSubmitted(std.testing.io, 1, std.time.ns_per_s));
            // Its fence, as the renderer waits on it, signals a release point.
            const fence = imported.exportPoint(1) orelse return error.Export;
            defer _ = linux.close(fence);
            try std.testing.expect(imported.importPoint(2, fence));
            try std.testing.expect(client.waitSignalled(std.testing.io, 2, std.time.ns_per_s));
            std.debug.print("{s}: timeline points work\n", .{path});
            tested += 1;
        }
        if (tested == 0) return error.SkipZigTest;
    }
};
