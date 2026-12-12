//! GPU compositing for the native compositor: Vulkan drawing into buffers
//! that the DRM backend scans out, or into offscreen images. Surfaces are
//! drawn as textured quads with premultiplied alpha, as wlroots draws them.
//!
//! Scanout buffers are allocated by Vulkan in layouts the display takes and
//! shared with it as dmabufs. xe scans out only buffers it allocates for the
//! display, so on xe cards those are imported into Vulkan instead. A card
//! without a Vulkan driver of its own (a virtual display) gets linear buffers
//! of its own, which Mesa's lavapipe draws into.
//!
//! Frames are recorded into two command buffers submitted together: the first
//! uploads pixels and takes client buffers over from their queue, the second
//! draws. Up to three frames are in flight; an image released while a frame
//! may still use it is destroyed once that frame's fence signals.
const std = @import("std");
const linux = std.os.linux;
const vk = @import("vulkan");
const kms = @import("desktop-drm.zig");

pub const Error = error{ NoVulkan, NoDevice, NoShaders, NoSurface, OutOfMemory };

// ------------------------------------------------------------------ dmabuf

/// A buffer format clients may share, with its layout modifier.
pub const FormatModifier = extern struct { format: u32, pad: u32 = 0, modifier: u64 };
/// DRM_FORMAT_MOD_INVALID: the driver's implicit layout, which Vulkan cannot import.
pub const modifier_invalid: u64 = 0x00ffffffffffffff;
const modifier_linear: u64 = 0;

/// Intel layouts xe allocates scanout buffers in, best first: the alignment
/// of their rows in bytes and of their height in rows. Tile 4 rows are padded
/// to four tiles, which compressed buffers need on Battlemage.
const IntelLayout = struct { modifier: u64, stride: u32, rows: u32 };
const intel_layouts = [_]IntelLayout{
    .{ .modifier = 0x0100000000000010, .stride = 512, .rows = 32 }, // I915_FORMAT_MOD_4_TILED_LNL_CCS
    .{ .modifier = 0x0100000000000011, .stride = 512, .rows = 32 }, // I915_FORMAT_MOD_4_TILED_BMG_CCS
    .{ .modifier = 0x0100000000000009, .stride = 512, .rows = 32 }, // I915_FORMAT_MOD_4_TILED
    .{ .modifier = 0x0100000000000001, .stride = 512, .rows = 8 }, // I915_FORMAT_MOD_X_TILED
    .{ .modifier = modifier_linear, .stride = 256, .rows = 1 },
};

/// One plane of a dmabuf, as zwp_linux_buffer_params_v1.add describes it.
pub const Plane = struct { fd: i32, offset: u32, stride: u32, modifier: u64 };

/// Scanout buffers hold XRGB8888, drawn as B8G8R8A8.
pub const format_xrgb8888: u32 = 0x34325258; // fourcc 'XR24'

/// A buffer the display scans out, shared with it as a dmabuf.
pub const Scanout = struct {
    fd: i32 = -1,
    width: u32 = 0,
    height: u32 = 0,
    modifier: u64 = modifier_linear,
    planes: [4]kms.PlaneLayout = @splat(.{ .offset = 0, .stride = 0 }),
    plane_count: usize = 0,
    /// The display backend's framebuffer for it, removed through `release`
    /// when the buffer goes.
    framebuffer: u32 = 0,
    release: ?*const fn (?*anyopaque, u32) void = null,
    context: ?*anyopaque = null,

    /// The buffer as the display backend registers it.
    pub fn shared(self: *const Scanout) kms.SharedBuffer {
        return .{ .fd = self.fd, .width = self.width, .height = self.height, .format = format_xrgb8888, .modifier = self.modifier, .planes = self.planes[0..self.plane_count] };
    }

    fn deinit(self: *Scanout) void {
        if (self.framebuffer != 0) if (self.release) |release| release(self.context, self.framebuffer);
        if (self.fd >= 0) _ = linux.close(self.fd);
        self.* = .{};
    }
};

/// The DRM formats clients may share, as the Vulkan formats that sample them.
const client_formats = [_]struct { fourcc: u32, format: vk.VkFormat }{
    .{ .fourcc = 0x34325241, .format = vk.VK_FORMAT_B8G8R8A8_UNORM }, // ARGB8888
    .{ .fourcc = 0x34325258, .format = vk.VK_FORMAT_B8G8R8A8_UNORM }, // XRGB8888
    .{ .fourcc = 0x34324241, .format = vk.VK_FORMAT_R8G8B8A8_UNORM }, // ABGR8888
    .{ .fourcc = 0x34324258, .format = vk.VK_FORMAT_R8G8B8A8_UNORM }, // XBGR8888
    .{ .fourcc = 0x30335241, .format = vk.VK_FORMAT_A2R10G10B10_UNORM_PACK32 }, // ARGB2101010
    .{ .fourcc = 0x30335258, .format = vk.VK_FORMAT_A2R10G10B10_UNORM_PACK32 }, // XRGB2101010
    .{ .fourcc = 0x30334241, .format = vk.VK_FORMAT_A2B10G10R10_UNORM_PACK32 }, // ABGR2101010
    .{ .fourcc = 0x30334258, .format = vk.VK_FORMAT_A2B10G10R10_UNORM_PACK32 }, // XBGR2101010
    .{ .fourcc = 0x48344241, .format = vk.VK_FORMAT_R16G16B16A16_SFLOAT }, // ABGR16161616F
    .{ .fourcc = 0x48344258, .format = vk.VK_FORMAT_R16G16B16A16_SFLOAT }, // XBGR16161616F
    .{ .fourcc = 0x36314752, .format = vk.VK_FORMAT_R5G6B5_UNORM_PACK16 }, // RGB565
};

fn clientFormat(fourcc: u32) ?vk.VkFormat {
    for (client_formats) |entry| if (entry.fourcc == fourcc) return entry.format;
    return null;
}

/// struct dma_buf_export_sync_file and dma_buf_import_sync_file.
const DmaBufSyncFile = extern struct { flags: u32, fd: i32 };
const dma_buf_sync_read: u32 = 1 << 0;
const dma_buf_export_sync_file = linux.IOCTL.IOWR('b', 2, DmaBufSyncFile);
const dma_buf_import_sync_file = linux.IOCTL.IOW('b', 3, DmaBufSyncFile);

/// The fence of the writes pending on a dmabuf: what reading it must wait for, or -1.
fn exportReadFence(fd: i32) i32 {
    var request: DmaBufSyncFile = .{ .flags = dma_buf_sync_read, .fd = -1 };
    if (linux.errno(linux.ioctl(fd, dma_buf_export_sync_file, @intFromPtr(&request))) != .SUCCESS) return -1;
    return request.fd;
}

/// Adds `fence` to a dmabuf as a read, so its owner's next writes wait for it.
fn importReadFence(fd: i32, fence: i32) void {
    var request: DmaBufSyncFile = .{ .flags = dma_buf_sync_read, .fd = fence };
    _ = linux.ioctl(fd, dma_buf_import_sync_file, @intFromPtr(&request));
}

/// struct sync_merge_data and SYNC_IOC_MERGE.
const SyncMergeData = extern struct { name: [32]u8 = @splat(0), fd2: i32, fence: i32 = -1, flags: u32 = 0, pad: u32 = 0 };
const sync_ioc_merge = linux.IOCTL.IOWR('>', 3, SyncMergeData);

/// Merges two sync_files into a new one; returns -1 on failure.
fn mergeFences(a: i32, b: i32) i32 {
    var request: SyncMergeData = .{ .fd2 = b };
    if (linux.errno(linux.ioctl(a, sync_ioc_merge, @intFromPtr(&request))) != .SUCCESS) return -1;
    return request.fence;
}

/// Waits up to `timeout_ms` for a sync_file to signal.
fn pollFence(fd: i32, timeout_ms: i32) void {
    var poll = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    _ = linux.poll(&poll, 1, timeout_ms);
}

/// Whether two descriptors refer to the same file, as planes of one dmabuf do.
fn sameFile(a: i32, b: i32) bool {
    if (a == b) return true;
    var first: linux.Statx = undefined;
    var second: linux.Statx = undefined;
    const mask: linux.STATX = .{ .INO = true };
    if (linux.errno(linux.statx(a, "", linux.AT.EMPTY_PATH, mask, &first)) != .SUCCESS) return false;
    if (linux.errno(linux.statx(b, "", linux.AT.EMPTY_PATH, mask, &second)) != .SUCCESS) return false;
    return first.ino == second.ino and first.dev_major == second.dev_major and first.dev_minor == second.dev_minor;
}

// ------------------------------------------------------------------ Drawing

/// A rectangle in output pixels, as raster.Rect.
pub const Rect = struct { x: f64, y: f64, width: f64, height: f64 };
pub const Clip = struct { x: i32, y: i32, width: i32, height: i32 };

/// A wl_output transform as an affine map of normalized coordinates: the
/// point q of the upright picture is at (a*qx + b*qy + c, d*qx + e*qy + f)
/// of a buffer holding it turned counter-clockwise (flipping first).
pub fn transformMatrix(transform: u32) [6]f64 {
    return switch (transform) {
        1 => .{ 0, 1, 0, -1, 0, 1 },
        2 => .{ -1, 0, 1, 0, -1, 1 },
        3 => .{ 0, -1, 1, 1, 0, 0 },
        4 => .{ -1, 0, 1, 0, 1, 0 },
        5 => .{ 0, 1, 0, 1, 0, 0 },
        6 => .{ 1, 0, 0, 0, -1, 1 },
        7 => .{ 0, -1, 1, -1, 0, 1 },
        else => .{ 1, 0, 0, 0, 1, 0 },
    };
}

/// Where the quad's corners sample the texture: the top-left corner samples
/// `origin`, and moving right or down across the quad moves by `x` or `y`.
/// It expresses a crop combined with any of the eight buffer transforms.
pub const UvMap = struct {
    origin: [2]f32 = .{ 0, 0 },
    x: [2]f32 = .{ 1, 0 },
    y: [2]f32 = .{ 0, 1 },

    pub const identity: UvMap = .{};
};

/// The shaders' push constants, as desktop-vulkan.vert declares them.
const Constants = extern struct {
    rect: [4]f32,
    out_x: [4]f32,
    out_y: [4]f32,
    viewport: [2]f32,
    uv_origin: [2]f32,
    uv_x: [2]f32,
    uv_y: [2]f32,
    opacity: f32,
    opaque_alpha: f32,
};

const vertex_spirv align(4) = @embedFile("desktop-vulkan.vert.spv").*;
const fragment_spirv align(4) = @embedFile("desktop-vulkan.frag.spv").*;

/// Every target is drawn in this format: XRGB8888 in memory.
const target_format = vk.VK_FORMAT_B8G8R8A8_UNORM;
const color_range: vk.VkImageSubresourceRange = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 };
const frame_count = 3;

/// A Vulkan image with its memory, view and sampling descriptor.
const Image = struct {
    image: vk.VkImage = null,
    memory: vk.VkDeviceMemory = null,
    view: vk.VkImageView = null,
    /// Null for images that are only drawn into.
    set: vk.VkDescriptorSet = null,
    width: u32,
    height: u32,
    format: vk.VkFormat = target_format,
    layout: vk.VkImageLayout = vk.VK_IMAGE_LAYOUT_UNDEFINED,
    /// The serial of the last frame that used it.
    last_use: u64 = 0,
};

/// Something drawn: pixels uploaded by the compositor, or a client's GPU
/// buffer. Shared by reference; the last release destroys it once no frame
/// in flight uses it.
pub const Texture = struct {
    refs: u32 = 1,
    image: ?*Image = null,
    /// A client's dmabuf, owned by the client's queue between frames; its
    /// descriptor carries implicit fences.
    foreign: bool = false,
    fd: i32 = -1,
    /// The serial of the frame that took it over from the client's queue.
    acquired: u64 = 0,
};

/// A host-visible buffer for uploads and readback.
const Buffer = struct {
    buffer: vk.VkBuffer = null,
    memory: vk.VkDeviceMemory = null,
    mapped: [*]u8 = undefined,
    size: usize = 0,
};

/// One submission's resources, reused once its fence has signalled.
const Frame = struct {
    /// Uploads and ownership transfers, submitted before `draw`.
    prepare: vk.VkCommandBuffer = null,
    draw: vk.VkCommandBuffer = null,
    fence: vk.VkFence = null,
    /// Signalled by the submission, for its sync_file.
    done: vk.VkSemaphore = null,
    /// Waited on by the submission when `wait_fd` carries merged client fences.
    wait: vk.VkSemaphore = null,
    wait_fd: i32 = -1,
    serial: u64 = 0,
    submitted: bool = false,
    prepared: bool = false,
    /// Staging memory for this frame's uploads; the last is the largest.
    staging: std.ArrayList(Buffer) = .empty,
    staging_used: usize = 0,
    /// Client buffers taken over for this submission, referenced until it is done.
    foreign: std.ArrayList(*Texture) = .empty,
};

/// The extension functions used: dmabuf memory, layout modifiers and sync_files.
const DeviceFunctions = struct {
    memory_fd_properties: vk.PFN_vkGetMemoryFdPropertiesKHR = null,
    memory_fd: vk.PFN_vkGetMemoryFdKHR = null,
    modifier_properties: vk.PFN_vkGetImageDrmFormatModifierPropertiesEXT = null,
    semaphore_fd: vk.PFN_vkGetSemaphoreFdKHR = null,
    import_semaphore_fd: vk.PFN_vkImportSemaphoreFdKHR = null,
};

pub const Renderer = struct {
    allocator: std.mem.Allocator,
    /// The display's card, open for the backend; null when drawing offscreen.
    card: ?i32,
    /// Whether the device is the card's own GPU, allocating its scanout
    /// buffers; otherwise (lavapipe) it draws into the card's.
    card_device: bool,
    /// Whether the card is driven by xe, which scans out only buffers it
    /// allocates for the display itself.
    xe: bool = false,
    instance: vk.VkInstance,
    physical: vk.VkPhysicalDevice,
    device: vk.VkDevice,
    queue: vk.VkQueue,
    queue_family: u32,
    /// Who owns client buffers and scanout buffers between frames.
    foreign_family: u32,
    memory: vk.VkPhysicalDeviceMemoryProperties,
    functions: DeviceFunctions,
    /// Whether dmabufs can be imported, and fences shared as sync_files.
    dmabufs: bool,
    sync_files: bool,
    sampler: vk.VkSampler = null,
    set_layout: vk.VkDescriptorSetLayout = null,
    descriptor_pool: vk.VkDescriptorPool = null,
    pipeline_layout: vk.VkPipelineLayout = null,
    /// Blending premultiplied colour, and replacing it for opaque content.
    pipelines: [2]vk.VkPipeline = .{ null, null },
    command_pool: vk.VkCommandPool = null,
    frames: [frame_count]Frame = @splat(.{}),
    next_frame: usize = 0,
    /// The frame being recorded, if any.
    current: ?*Frame = null,
    /// Serials of the frame being recorded and of the last one known done.
    serial: u64 = 0,
    completed: u64 = 0,
    /// Images released while a frame in flight may still use them.
    garbage: std.ArrayList(*Image) = .empty,
    readback: Buffer = .{},
    /// The target being drawn, its image, and whether rendering into it is open.
    target: ?*Target = null,
    image: ?*Image = null,
    rendering: bool = false,
    /// The scanout buffer's size, and how the scene maps onto it.
    target_size: [2]f32 = .{ 1, 1 },
    transform: [6]f32 = .{ 1, 0, 0, 0, 1, 0 },
    /// The size of the scene being drawn, in pixels.
    viewport: [2]f32 = .{ 1, 1 },
    /// The part of the frame being redrawn; drawing outside it is clipped.
    frame_clip: ?Clip = null,
    pipeline: vk.VkPipeline = null,
    /// A sync_file that signals when the last submission is done, or -1: held
    /// buffers' release points and the next scanout wait for it.
    last_fence: i32 = -1,
    name_buffer: [vk.VK_MAX_PHYSICAL_DEVICE_NAME_SIZE]u8 = undefined,
    name_len: usize = 0,

    /// Opens the Vulkan device that drives the card, or Mesa's lavapipe when
    /// the card has no Vulkan driver (a virtual GPU); fails where neither loads.
    /// Without a card it draws only into offscreen targets: headless outputs,
    /// on whatever device loads (lavapipe in tests).
    pub fn init(allocator: std.mem.Allocator, card_fd: ?i32) Error!*Renderer {
        const application: vk.VkApplicationInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_APPLICATION_INFO, .pApplicationName = "desktop-zig", .apiVersion = vk.VK_API_VERSION_1_3 };
        const instance_info: vk.VkInstanceCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &application };
        var instance: vk.VkInstance = null;
        if (vk.vkCreateInstance(&instance_info, null, &instance) != vk.VK_SUCCESS) return error.NoVulkan;
        errdefer vk.vkDestroyInstance(instance, null);
        const chosen = choosePhysical(allocator, instance, card_fd) orelse return error.NoDevice;
        const self = try allocator.create(Renderer);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .card = card_fd,
            .card_device = chosen.card_device,
            .instance = instance,
            .physical = chosen.physical,
            .device = null,
            .queue = null,
            .queue_family = chosen.queue_family,
            .foreign_family = if (chosen.extensions.foreign) vk.VK_QUEUE_FAMILY_FOREIGN_EXT else vk.VK_QUEUE_FAMILY_EXTERNAL,
            .memory = undefined,
            .functions = .{},
            .dmabufs = chosen.extensions.dmabuf,
            .sync_files = false,
        };
        if (card_fd) |fd| self.xe = chosen.card_device and kms.driverIs(fd, "xe");
        vk.vkGetPhysicalDeviceMemoryProperties(self.physical, &self.memory);
        var properties: vk.VkPhysicalDeviceProperties = undefined;
        vk.vkGetPhysicalDeviceProperties(self.physical, &properties);
        const device_name = std.mem.sliceTo(&properties.deviceName, 0);
        self.name_len = device_name.len;
        @memcpy(self.name_buffer[0..self.name_len], device_name);
        try self.createDevice(chosen.extensions);
        errdefer self.destroyObjects();
        try self.createPipelines();
        try self.createFrames();
        return self;
    }

    pub fn deinit(self: *Renderer) void {
        self.destroyObjects();
        vk.vkDestroyInstance(self.instance, null);
        self.allocator.destroy(self);
    }

    /// Destroys everything made on the device, once it is idle, and the device.
    fn destroyObjects(self: *Renderer) void {
        const device = self.device orelse return;
        _ = vk.vkDeviceWaitIdle(device);
        self.completed = self.serial;
        for (&self.frames) |*frame| {
            self.recycle(frame);
            for (frame.staging.items) |*buffer| self.destroyBuffer(buffer);
            frame.staging.deinit(self.allocator);
            frame.foreign.deinit(self.allocator);
            if (frame.fence != null) vk.vkDestroyFence(device, frame.fence, null);
            if (frame.done != null) vk.vkDestroySemaphore(device, frame.done, null);
            if (frame.wait != null) vk.vkDestroySemaphore(device, frame.wait, null);
        }
        self.collect();
        self.garbage.deinit(self.allocator);
        self.destroyBuffer(&self.readback);
        if (self.last_fence >= 0) _ = linux.close(self.last_fence);
        if (self.command_pool != null) vk.vkDestroyCommandPool(device, self.command_pool, null);
        for (self.pipelines) |pipeline| if (pipeline != null) vk.vkDestroyPipeline(device, pipeline, null);
        if (self.pipeline_layout != null) vk.vkDestroyPipelineLayout(device, self.pipeline_layout, null);
        if (self.descriptor_pool != null) vk.vkDestroyDescriptorPool(device, self.descriptor_pool, null);
        if (self.set_layout != null) vk.vkDestroyDescriptorSetLayout(device, self.set_layout, null);
        if (self.sampler != null) vk.vkDestroySampler(device, self.sampler, null);
        vk.vkDestroyDevice(device, null);
        self.device = null;
    }

    /// The device's name, such as "Intel(R) Graphics (LNL)" or "llvmpipe".
    pub fn name(self: *const Renderer) []const u8 {
        return self.name_buffer[0..self.name_len];
    }

    const Extensions = struct {
        dmabuf: bool = false,
        drm: bool = false,
        foreign: bool = false,
        semaphore_fd: bool = false,
    };

    const Chosen = struct { physical: vk.VkPhysicalDevice, queue_family: u32, extensions: Extensions, card_device: bool = false };

    /// The device driving the card (matched by its DRM node), else lavapipe;
    /// without a card, the first GPU, else lavapipe.
    fn choosePhysical(allocator: std.mem.Allocator, instance: vk.VkInstance, card_fd: ?i32) ?Chosen {
        var count: u32 = 0;
        if (vk.vkEnumeratePhysicalDevices(instance, &count, null) != vk.VK_SUCCESS or count == 0) return null;
        const devices = allocator.alloc(vk.VkPhysicalDevice, count) catch return null;
        defer allocator.free(devices);
        if (vk.vkEnumeratePhysicalDevices(instance, &count, devices.ptr) < 0) return null;
        var node: ?[2]i64 = null;
        if (card_fd) |fd| {
            var stat: linux.Statx = undefined;
            if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &stat)) == .SUCCESS) node = .{ stat.rdev_major, stat.rdev_minor };
        }
        var gpu: ?Chosen = null;
        var cpu: ?Chosen = null;
        for (devices[0..count]) |physical| {
            var properties: vk.VkPhysicalDeviceProperties = undefined;
            vk.vkGetPhysicalDeviceProperties(physical, &properties);
            if (properties.apiVersion < vk.VK_API_VERSION_1_3) continue;
            const extensions = deviceExtensions(allocator, physical) orelse continue;
            const queue_family = graphicsFamily(allocator, physical) orelse continue;
            const candidate: Chosen = .{ .physical = physical, .queue_family = queue_family, .extensions = extensions };
            if (properties.deviceType == vk.VK_PHYSICAL_DEVICE_TYPE_CPU) {
                if (cpu == null) cpu = candidate;
                continue;
            }
            if (card_fd == null) {
                if (gpu == null) gpu = candidate;
                continue;
            }
            // A display's buffers are imported: the device must be the card's own.
            if (!extensions.dmabuf or !extensions.drm) continue;
            if (node) |wanted| if (drmNode(physical, wanted)) return .{ .physical = physical, .queue_family = queue_family, .extensions = extensions, .card_device = true };
        }
        if (card_fd != null) if (cpu) |software| if (!software.extensions.dmabuf) return null;
        return gpu orelse cpu;
    }

    /// Whether the device drives the DRM node with this major and minor.
    fn drmNode(physical: vk.VkPhysicalDevice, wanted: [2]i64) bool {
        var drm: vk.VkPhysicalDeviceDrmPropertiesEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRM_PROPERTIES_EXT };
        var properties: vk.VkPhysicalDeviceProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &drm };
        vk.vkGetPhysicalDeviceProperties2(physical, &properties);
        if (drm.hasPrimary != 0 and drm.primaryMajor == wanted[0] and drm.primaryMinor == wanted[1]) return true;
        return drm.hasRender != 0 and drm.renderMajor == wanted[0] and drm.renderMinor == wanted[1];
    }

    fn deviceExtensions(allocator: std.mem.Allocator, physical: vk.VkPhysicalDevice) ?Extensions {
        var count: u32 = 0;
        if (vk.vkEnumerateDeviceExtensionProperties(physical, null, &count, null) != vk.VK_SUCCESS) return null;
        const list = allocator.alloc(vk.VkExtensionProperties, count) catch return null;
        defer allocator.free(list);
        if (vk.vkEnumerateDeviceExtensionProperties(physical, null, &count, list.ptr) < 0) return null;
        const has = struct {
            fn f(items: []const vk.VkExtensionProperties, wanted: []const u8) bool {
                for (items) |item| if (std.mem.eql(u8, std.mem.sliceTo(&item.extensionName, 0), wanted)) return true;
                return false;
            }
        }.f;
        const items = list[0..count];
        return .{
            .dmabuf = has(items, "VK_EXT_external_memory_dma_buf") and has(items, "VK_KHR_external_memory_fd") and
                has(items, "VK_EXT_image_drm_format_modifier"),
            .drm = has(items, "VK_EXT_physical_device_drm"),
            .foreign = has(items, "VK_EXT_queue_family_foreign"),
            .semaphore_fd = has(items, "VK_KHR_external_semaphore_fd"),
        };
    }

    fn graphicsFamily(allocator: std.mem.Allocator, physical: vk.VkPhysicalDevice) ?u32 {
        var count: u32 = 0;
        vk.vkGetPhysicalDeviceQueueFamilyProperties(physical, &count, null);
        const families = allocator.alloc(vk.VkQueueFamilyProperties, count) catch return null;
        defer allocator.free(families);
        vk.vkGetPhysicalDeviceQueueFamilyProperties(physical, &count, families.ptr);
        for (families[0..count], 0..) |family, index| if (family.queueFlags & vk.VK_QUEUE_GRAPHICS_BIT != 0) return @intCast(index);
        return null;
    }

    fn createDevice(self: *Renderer, extensions: Extensions) Error!void {
        var names: [6][*:0]const u8 = undefined;
        var count: u32 = 0;
        if (extensions.dmabuf) for ([_][*:0]const u8{ "VK_EXT_external_memory_dma_buf", "VK_KHR_external_memory_fd", "VK_EXT_image_drm_format_modifier" }) |extension| {
            names[count] = extension;
            count += 1;
        };
        if (extensions.foreign) {
            names[count] = "VK_EXT_queue_family_foreign";
            count += 1;
        }
        if (extensions.semaphore_fd) {
            names[count] = "VK_KHR_external_semaphore_fd";
            count += 1;
        }
        var features13: vk.VkPhysicalDeviceVulkan13Features = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, .dynamicRendering = vk.VK_TRUE, .synchronization2 = vk.VK_TRUE };
        const priority: f32 = 1;
        const queue_info: vk.VkDeviceQueueCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueFamilyIndex = self.queue_family, .queueCount = 1, .pQueuePriorities = &priority };
        const info: vk.VkDeviceCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
            .pNext = &features13,
            .queueCreateInfoCount = 1,
            .pQueueCreateInfos = &queue_info,
            .enabledExtensionCount = count,
            .ppEnabledExtensionNames = @ptrCast(&names),
        };
        if (vk.vkCreateDevice(self.physical, &info, null, &self.device) != vk.VK_SUCCESS) return error.NoDevice;
        vk.vkGetDeviceQueue(self.device, self.queue_family, 0, &self.queue);
        const load = struct {
            fn f(comptime T: type, device: vk.VkDevice, function: [*:0]const u8) T {
                return @ptrCast(vk.vkGetDeviceProcAddr(device, function));
            }
        }.f;
        if (extensions.dmabuf) {
            self.functions.memory_fd_properties = load(vk.PFN_vkGetMemoryFdPropertiesKHR, self.device, "vkGetMemoryFdPropertiesKHR");
            self.functions.memory_fd = load(vk.PFN_vkGetMemoryFdKHR, self.device, "vkGetMemoryFdKHR");
            self.functions.modifier_properties = load(vk.PFN_vkGetImageDrmFormatModifierPropertiesEXT, self.device, "vkGetImageDrmFormatModifierPropertiesEXT");
        }
        if (extensions.semaphore_fd) {
            self.functions.semaphore_fd = load(vk.PFN_vkGetSemaphoreFdKHR, self.device, "vkGetSemaphoreFdKHR");
            self.functions.import_semaphore_fd = load(vk.PFN_vkImportSemaphoreFdKHR, self.device, "vkImportSemaphoreFdKHR");
        }
        self.dmabufs = extensions.dmabuf and self.functions.memory_fd_properties != null and self.functions.memory_fd != null and self.functions.modifier_properties != null;
        self.sync_files = self.functions.semaphore_fd != null and self.functions.import_semaphore_fd != null and self.syncFileSemaphores();
    }

    /// Whether binary semaphores can take in and give out sync_files.
    fn syncFileSemaphores(self: *Renderer) bool {
        const info: vk.VkPhysicalDeviceExternalSemaphoreInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_INFO, .handleType = vk.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT };
        var properties: vk.VkExternalSemaphoreProperties = .{ .sType = vk.VK_STRUCTURE_TYPE_EXTERNAL_SEMAPHORE_PROPERTIES };
        vk.vkGetPhysicalDeviceExternalSemaphoreProperties(self.physical, &info, &properties);
        const wanted = vk.VK_EXTERNAL_SEMAPHORE_FEATURE_EXPORTABLE_BIT | vk.VK_EXTERNAL_SEMAPHORE_FEATURE_IMPORTABLE_BIT;
        return properties.externalSemaphoreFeatures & wanted == wanted;
    }

    fn shaderModule(self: *Renderer, code: []align(4) const u8) Error!vk.VkShaderModule {
        const info: vk.VkShaderModuleCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = code.len, .pCode = @ptrCast(code.ptr) };
        var module: vk.VkShaderModule = null;
        if (vk.vkCreateShaderModule(self.device, &info, null, &module) != vk.VK_SUCCESS) return error.NoShaders;
        return module;
    }

    fn createPipelines(self: *Renderer) Error!void {
        const device = self.device;
        const sampler_info: vk.VkSamplerCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
            .magFilter = vk.VK_FILTER_LINEAR,
            .minFilter = vk.VK_FILTER_LINEAR,
            .mipmapMode = vk.VK_SAMPLER_MIPMAP_MODE_NEAREST,
            .addressModeU = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeV = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .addressModeW = vk.VK_SAMPLER_ADDRESS_MODE_CLAMP_TO_EDGE,
            .maxLod = 0.25,
        };
        if (vk.vkCreateSampler(device, &sampler_info, null, &self.sampler) != vk.VK_SUCCESS) return error.NoShaders;
        const binding: vk.VkDescriptorSetLayoutBinding = .{
            .binding = 0,
            .descriptorType = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .descriptorCount = 1,
            .stageFlags = vk.VK_SHADER_STAGE_FRAGMENT_BIT,
            .pImmutableSamplers = &self.sampler,
        };
        const set_info: vk.VkDescriptorSetLayoutCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO, .bindingCount = 1, .pBindings = &binding };
        if (vk.vkCreateDescriptorSetLayout(device, &set_info, null, &self.set_layout) != vk.VK_SUCCESS) return error.NoShaders;
        // One descriptor per sampled image: windows, wallpaper and one-off pixels.
        const pool_size: vk.VkDescriptorPoolSize = .{ .type = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, .descriptorCount = 4096 };
        const pool_info: vk.VkDescriptorPoolCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
            .flags = vk.VK_DESCRIPTOR_POOL_CREATE_FREE_DESCRIPTOR_SET_BIT,
            .maxSets = 4096,
            .poolSizeCount = 1,
            .pPoolSizes = &pool_size,
        };
        if (vk.vkCreateDescriptorPool(device, &pool_info, null, &self.descriptor_pool) != vk.VK_SUCCESS) return error.NoShaders;
        const push: vk.VkPushConstantRange = .{ .stageFlags = vk.VK_SHADER_STAGE_VERTEX_BIT | vk.VK_SHADER_STAGE_FRAGMENT_BIT, .size = @sizeOf(Constants) };
        const layout_info: vk.VkPipelineLayoutCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
            .setLayoutCount = 1,
            .pSetLayouts = &self.set_layout,
            .pushConstantRangeCount = 1,
            .pPushConstantRanges = &push,
        };
        if (vk.vkCreatePipelineLayout(device, &layout_info, null, &self.pipeline_layout) != vk.VK_SUCCESS) return error.NoShaders;
        const vertex = try self.shaderModule(&vertex_spirv);
        defer vk.vkDestroyShaderModule(device, vertex, null);
        const fragment = try self.shaderModule(&fragment_spirv);
        defer vk.vkDestroyShaderModule(device, fragment, null);
        const stages = [_]vk.VkPipelineShaderStageCreateInfo{
            .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = vk.VK_SHADER_STAGE_VERTEX_BIT, .module = vertex, .pName = "main" },
            .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = vk.VK_SHADER_STAGE_FRAGMENT_BIT, .module = fragment, .pName = "main" },
        };
        const vertex_input: vk.VkPipelineVertexInputStateCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO };
        const assembly: vk.VkPipelineInputAssemblyStateCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = vk.VK_PRIMITIVE_TOPOLOGY_TRIANGLE_STRIP };
        const viewport: vk.VkPipelineViewportStateCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .scissorCount = 1 };
        const raster: vk.VkPipelineRasterizationStateCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
            .polygonMode = vk.VK_POLYGON_MODE_FILL,
            .cullMode = vk.VK_CULL_MODE_NONE,
            .frontFace = vk.VK_FRONT_FACE_COUNTER_CLOCKWISE,
            .lineWidth = 1,
        };
        const multisample: vk.VkPipelineMultisampleStateCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = vk.VK_SAMPLE_COUNT_1_BIT };
        const dynamic_states = [_]vk.VkDynamicState{ vk.VK_DYNAMIC_STATE_VIEWPORT, vk.VK_DYNAMIC_STATE_SCISSOR };
        const dynamic: vk.VkPipelineDynamicStateCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO, .dynamicStateCount = dynamic_states.len, .pDynamicStates = &dynamic_states };
        const format: vk.VkFormat = target_format;
        const rendering: vk.VkPipelineRenderingCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO, .colorAttachmentCount = 1, .pColorAttachmentFormats = &format };
        const all_channels = vk.VK_COLOR_COMPONENT_R_BIT | vk.VK_COLOR_COMPONENT_G_BIT | vk.VK_COLOR_COMPONENT_B_BIT | vk.VK_COLOR_COMPONENT_A_BIT;
        for (&self.pipelines, [_]bool{ true, false }) |*pipeline, blend| {
            const attachment: vk.VkPipelineColorBlendAttachmentState = .{
                .blendEnable = if (blend) vk.VK_TRUE else vk.VK_FALSE,
                .srcColorBlendFactor = vk.VK_BLEND_FACTOR_ONE,
                .dstColorBlendFactor = vk.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
                .colorBlendOp = vk.VK_BLEND_OP_ADD,
                .srcAlphaBlendFactor = vk.VK_BLEND_FACTOR_ONE,
                .dstAlphaBlendFactor = vk.VK_BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
                .alphaBlendOp = vk.VK_BLEND_OP_ADD,
                .colorWriteMask = all_channels,
            };
            const blending: vk.VkPipelineColorBlendStateCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1, .pAttachments = &attachment };
            const info: vk.VkGraphicsPipelineCreateInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
                .pNext = &rendering,
                .stageCount = stages.len,
                .pStages = &stages,
                .pVertexInputState = &vertex_input,
                .pInputAssemblyState = &assembly,
                .pViewportState = &viewport,
                .pRasterizationState = &raster,
                .pMultisampleState = &multisample,
                .pColorBlendState = &blending,
                .pDynamicState = &dynamic,
                .layout = self.pipeline_layout,
            };
            if (vk.vkCreateGraphicsPipelines(device, null, 1, &info, null, pipeline) != vk.VK_SUCCESS) return error.NoShaders;
        }
    }

    fn createFrames(self: *Renderer) Error!void {
        const pool_info: vk.VkCommandPoolCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
            .flags = vk.VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,
            .queueFamilyIndex = self.queue_family,
        };
        if (vk.vkCreateCommandPool(self.device, &pool_info, null, &self.command_pool) != vk.VK_SUCCESS) return error.NoDevice;
        for (&self.frames) |*frame| {
            var buffers: [2]vk.VkCommandBuffer = undefined;
            const allocate: vk.VkCommandBufferAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = self.command_pool, .level = vk.VK_COMMAND_BUFFER_LEVEL_PRIMARY, .commandBufferCount = 2 };
            if (vk.vkAllocateCommandBuffers(self.device, &allocate, &buffers) != vk.VK_SUCCESS) return error.NoDevice;
            frame.prepare = buffers[0];
            frame.draw = buffers[1];
            const fence_info: vk.VkFenceCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };
            if (vk.vkCreateFence(self.device, &fence_info, null, &frame.fence) != vk.VK_SUCCESS) return error.NoDevice;
            if (self.sync_files) {
                const export_info: vk.VkExportSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO, .handleTypes = vk.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT };
                const done_info: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &export_info };
                if (vk.vkCreateSemaphore(self.device, &done_info, null, &frame.done) != vk.VK_SUCCESS) return error.NoDevice;
                const wait_info: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
                if (vk.vkCreateSemaphore(self.device, &wait_info, null, &frame.wait) != vk.VK_SUCCESS) return error.NoDevice;
            }
        }
    }

    // -------------------------------------------------------------- memory

    fn memoryType(self: *const Renderer, bits: u32, wanted: vk.VkMemoryPropertyFlags) ?u32 {
        for (0..self.memory.memoryTypeCount) |index| {
            const flags = self.memory.memoryTypes[index].propertyFlags;
            if (bits & (@as(u32, 1) << @intCast(index)) != 0 and flags & wanted == wanted) return @intCast(index);
        }
        return null;
    }

    fn createBuffer(self: *Renderer, size: usize, usage: vk.VkBufferUsageFlags) ?Buffer {
        var buffer: Buffer = .{ .size = size };
        const info: vk.VkBufferCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .size = size, .usage = usage, .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE };
        if (vk.vkCreateBuffer(self.device, &info, null, &buffer.buffer) != vk.VK_SUCCESS) return null;
        var requirements: vk.VkMemoryRequirements = undefined;
        vk.vkGetBufferMemoryRequirements(self.device, buffer.buffer, &requirements);
        const coherent = vk.VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | vk.VK_MEMORY_PROPERTY_HOST_COHERENT_BIT;
        // Readback is faster from cached memory.
        const kind = self.memoryType(requirements.memoryTypeBits, coherent | vk.VK_MEMORY_PROPERTY_HOST_CACHED_BIT) orelse self.memoryType(requirements.memoryTypeBits, coherent) orelse {
            vk.vkDestroyBuffer(self.device, buffer.buffer, null);
            return null;
        };
        const allocate: vk.VkMemoryAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = requirements.size, .memoryTypeIndex = kind };
        var mapped: ?*anyopaque = null;
        if (vk.vkAllocateMemory(self.device, &allocate, null, &buffer.memory) != vk.VK_SUCCESS or
            vk.vkBindBufferMemory(self.device, buffer.buffer, buffer.memory, 0) != vk.VK_SUCCESS or
            vk.vkMapMemory(self.device, buffer.memory, 0, vk.VK_WHOLE_SIZE, 0, &mapped) != vk.VK_SUCCESS)
        {
            self.destroyBuffer(&buffer);
            return null;
        }
        buffer.mapped = @ptrCast(mapped.?);
        return buffer;
    }

    fn destroyBuffer(self: *Renderer, buffer: *Buffer) void {
        if (buffer.buffer != null) vk.vkDestroyBuffer(self.device, buffer.buffer, null);
        if (buffer.memory != null) vk.vkFreeMemory(self.device, buffer.memory, null);
        buffer.* = .{};
    }

    /// A view of the image and, for sampled images, its descriptor.
    fn finishImage(self: *Renderer, image: *Image, format: vk.VkFormat, sampled: bool) bool {
        const view_info: vk.VkImageViewCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
            .image = image.image,
            .viewType = vk.VK_IMAGE_VIEW_TYPE_2D,
            .format = format,
            .subresourceRange = color_range,
        };
        if (vk.vkCreateImageView(self.device, &view_info, null, &image.view) != vk.VK_SUCCESS) return false;
        if (!sampled) return true;
        const allocate: vk.VkDescriptorSetAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO, .descriptorPool = self.descriptor_pool, .descriptorSetCount = 1, .pSetLayouts = &self.set_layout };
        if (vk.vkAllocateDescriptorSets(self.device, &allocate, &image.set) != vk.VK_SUCCESS) return false;
        const descriptor: vk.VkDescriptorImageInfo = .{ .imageView = image.view, .imageLayout = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL };
        const write: vk.VkWriteDescriptorSet = .{
            .sType = vk.VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
            .dstSet = image.set,
            .descriptorCount = 1,
            .descriptorType = vk.VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
            .pImageInfo = &descriptor,
        };
        vk.vkUpdateDescriptorSets(self.device, 1, &write, 0, null);
        return true;
    }

    fn imageCreateInfo(width: u32, height: u32, format: vk.VkFormat, tiling: vk.VkImageTiling, usage: vk.VkImageUsageFlags, layout: vk.VkImageLayout, next: ?*const anyopaque) vk.VkImageCreateInfo {
        return .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
            .pNext = next,
            .imageType = vk.VK_IMAGE_TYPE_2D,
            .format = format,
            .extent = .{ .width = width, .height = height, .depth = 1 },
            .mipLevels = 1,
            .arrayLayers = 1,
            .samples = vk.VK_SAMPLE_COUNT_1_BIT,
            .tiling = tiling,
            .usage = usage,
            .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
            .initialLayout = layout,
        };
    }

    /// An image in device memory, sampled and read back (or drawn into).
    fn createImage(self: *Renderer, width: u32, height: u32, usage: vk.VkImageUsageFlags) ?*Image {
        const image = self.allocator.create(Image) catch return null;
        image.* = .{ .width = width, .height = height };
        const info = imageCreateInfo(width, height, target_format, vk.VK_IMAGE_TILING_OPTIMAL, usage, vk.VK_IMAGE_LAYOUT_UNDEFINED, null);
        if (vk.vkCreateImage(self.device, &info, null, &image.image) != vk.VK_SUCCESS) return self.failImage(image);
        var requirements: vk.VkMemoryRequirements = undefined;
        vk.vkGetImageMemoryRequirements(self.device, image.image, &requirements);
        const kind = self.memoryType(requirements.memoryTypeBits, vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) orelse self.memoryType(requirements.memoryTypeBits, 0) orelse return self.failImage(image);
        const allocate: vk.VkMemoryAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = requirements.size, .memoryTypeIndex = kind };
        if (vk.vkAllocateMemory(self.device, &allocate, null, &image.memory) != vk.VK_SUCCESS) return self.failImage(image);
        if (vk.vkBindImageMemory(self.device, image.image, image.memory, 0) != vk.VK_SUCCESS) return self.failImage(image);
        if (!self.finishImage(image, target_format, usage & vk.VK_IMAGE_USAGE_SAMPLED_BIT != 0)) return self.failImage(image);
        return image;
    }

    fn failImage(self: *Renderer, image: *Image) ?*Image {
        self.destroyImage(image);
        return null;
    }

    fn destroyImage(self: *Renderer, image: *Image) void {
        if (image.set != null) _ = vk.vkFreeDescriptorSets(self.device, self.descriptor_pool, 1, &image.set);
        if (image.view != null) vk.vkDestroyImageView(self.device, image.view, null);
        if (image.image != null) vk.vkDestroyImage(self.device, image.image, null);
        if (image.memory != null) vk.vkFreeMemory(self.device, image.memory, null);
        self.allocator.destroy(image);
    }

    /// Destroys `image` once no frame in flight uses it.
    fn retire(self: *Renderer, image: *Image) void {
        if (image.last_use <= self.completed) return self.destroyImage(image);
        self.garbage.append(self.allocator, image) catch {
            // Without room to wait, wait for the device instead.
            _ = vk.vkDeviceWaitIdle(self.device);
            self.destroyImage(image);
        };
    }

    /// Destroys retired images that no frame in flight uses any more.
    fn collect(self: *Renderer) void {
        var index: usize = 0;
        while (index < self.garbage.items.len) {
            const image = self.garbage.items[index];
            if (image.last_use <= self.completed) {
                _ = self.garbage.swapRemove(index);
                self.destroyImage(image);
            } else index += 1;
        }
    }

    // -------------------------------------------------------------- frames

    /// The frame being recorded, starting the next one (once its resources
    /// are free) if none is.
    fn open(self: *Renderer) ?*Frame {
        if (self.current) |frame| return frame;
        const frame = &self.frames[self.next_frame];
        self.next_frame = (self.next_frame + 1) % frame_count;
        if (frame.submitted) {
            _ = vk.vkWaitForFences(self.device, 1, &frame.fence, vk.VK_TRUE, std.math.maxInt(u64));
            self.completed = @max(self.completed, frame.serial);
        }
        self.recycle(frame);
        self.collect();
        if (vk.vkResetFences(self.device, 1, &frame.fence) != vk.VK_SUCCESS) return null;
        const begin_info: vk.VkCommandBufferBeginInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO, .flags = vk.VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT };
        if (vk.vkBeginCommandBuffer(frame.prepare, &begin_info) != vk.VK_SUCCESS) return null;
        if (vk.vkBeginCommandBuffer(frame.draw, &begin_info) != vk.VK_SUCCESS) return null;
        self.serial += 1;
        frame.serial = self.serial;
        self.current = frame;
        return frame;
    }

    /// Frees a finished frame's per-submission resources.
    fn recycle(self: *Renderer, frame: *Frame) void {
        frame.submitted = false;
        frame.prepared = false;
        frame.staging_used = 0;
        // Keep only the largest staging buffer.
        while (frame.staging.items.len > 1) {
            var smaller = frame.staging.orderedRemove(0);
            self.destroyBuffer(&smaller);
        }
        if (frame.wait_fd >= 0) {
            _ = linux.close(frame.wait_fd);
            frame.wait_fd = -1;
        }
        for (frame.foreign.items) |texture| self.release(texture);
        frame.foreign.clearRetainingCapacity();
    }

    /// Submits the frame being recorded, after handing the client buffers it
    /// took over back to their queue; with `wait`, until the GPU is done.
    fn submit(self: *Renderer, wait: bool) bool {
        const frame = self.current orelse return true;
        self.current = null;
        if (self.rendering) {
            vk.vkCmdEndRendering(frame.draw);
            self.rendering = false;
        }
        for (frame.foreign.items) |texture| {
            const image = texture.image orelse continue;
            self.barrier(frame.draw, image, image.layout, vk.VK_IMAGE_LAYOUT_GENERAL, .{ .src_stage = vk.VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT, .dst_stage = vk.VK_PIPELINE_STAGE_2_NONE, .src_family = self.queue_family, .dst_family = self.foreign_family });
            image.layout = vk.VK_IMAGE_LAYOUT_GENERAL;
        }
        const ok = vk.vkEndCommandBuffer(frame.prepare) == vk.VK_SUCCESS and vk.vkEndCommandBuffer(frame.draw) == vk.VK_SUCCESS;
        var has_wait = false;
        if (ok and frame.wait_fd >= 0 and frame.wait != null) {
            const import: vk.VkImportSemaphoreFdInfoKHR = .{
                .sType = vk.VK_STRUCTURE_TYPE_IMPORT_SEMAPHORE_FD_INFO_KHR,
                .semaphore = frame.wait,
                .flags = vk.VK_SEMAPHORE_IMPORT_TEMPORARY_BIT,
                .handleType = vk.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
                .fd = frame.wait_fd,
            };
            if (self.functions.import_semaphore_fd.?(self.device, &import) == vk.VK_SUCCESS) {
                has_wait = true;
            } else {
                pollFence(frame.wait_fd, 50);
                _ = linux.close(frame.wait_fd);
            }
            frame.wait_fd = -1;
        }
        var commands: [2]vk.VkCommandBufferSubmitInfo = .{
            .{ .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO, .commandBuffer = frame.prepare },
            .{ .sType = vk.VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO, .commandBuffer = frame.draw },
        };
        const wait_info: vk.VkSemaphoreSubmitInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO, .semaphore = frame.wait, .stageMask = vk.VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT };
        const signal: vk.VkSemaphoreSubmitInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO, .semaphore = frame.done, .stageMask = vk.VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT };
        const info: vk.VkSubmitInfo2 = .{
            .sType = vk.VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
            .waitSemaphoreInfoCount = if (has_wait) 1 else 0,
            .pWaitSemaphoreInfos = &wait_info,
            .commandBufferInfoCount = if (frame.prepared) 2 else 1,
            .pCommandBufferInfos = if (frame.prepared) &commands else commands[1..].ptr,
            .signalSemaphoreInfoCount = if (frame.done != null) 1 else 0,
            .pSignalSemaphoreInfos = &signal,
        };
        if (!ok or vk.vkQueueSubmit2(self.queue, 1, &info, frame.fence) != vk.VK_SUCCESS) {
            // Nothing was submitted: finish the frame's bookkeeping now.
            _ = vk.vkDeviceWaitIdle(self.device);
            if (has_wait) {
                // The temporary wait payload was never consumed; recreate the semaphore.
                vk.vkDestroySemaphore(self.device, frame.wait, null);
                frame.wait = null;
                const semaphore_info: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
                _ = vk.vkCreateSemaphore(self.device, &semaphore_info, null, &frame.wait);
            }
            self.completed = @max(self.completed, frame.serial);
            self.recycle(frame);
            return false;
        }
        frame.submitted = true;
        var exported = false;
        if (frame.done != null) {
            const get: vk.VkSemaphoreGetFdInfoKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_GET_FD_INFO_KHR, .semaphore = frame.done, .handleType = vk.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT };
            var fence: c_int = -1;
            if (self.functions.semaphore_fd.?(self.device, &get, &fence) == vk.VK_SUCCESS and fence >= 0) {
                if (self.last_fence >= 0) _ = linux.close(self.last_fence);
                self.last_fence = fence;
                exported = true;
                // Clients' next writes into the buffers sampled wait for this frame.
                for (frame.foreign.items) |texture| if (texture.fd >= 0) importReadFence(texture.fd, fence);
            } else {
                // Export failed: don't hand out a stale fence or reuse a signalled semaphore.
                if (self.last_fence >= 0) _ = linux.close(self.last_fence);
                self.last_fence = -1;
            }
        }
        if (wait or !exported) {
            _ = vk.vkWaitForFences(self.device, 1, &frame.fence, vk.VK_TRUE, std.math.maxInt(u64));
            self.completed = @max(self.completed, frame.serial);
            if (frame.done != null and !exported) {
                vk.vkDestroySemaphore(self.device, frame.done, null);
                frame.done = null;
                const export_info: vk.VkExportSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO, .handleTypes = vk.VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT };
                const done_info: vk.VkSemaphoreCreateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &export_info };
                _ = vk.vkCreateSemaphore(self.device, &done_info, null, &frame.done);
            }
        }
        return true;
    }

    const Barrier = struct {
        src_stage: vk.VkPipelineStageFlags2 = vk.VK_PIPELINE_STAGE_2_NONE,
        src_access: vk.VkAccessFlags2 = 0,
        dst_stage: vk.VkPipelineStageFlags2 = vk.VK_PIPELINE_STAGE_2_NONE,
        dst_access: vk.VkAccessFlags2 = 0,
        src_family: u32 = vk.VK_QUEUE_FAMILY_IGNORED,
        dst_family: u32 = vk.VK_QUEUE_FAMILY_IGNORED,
    };

    fn barrier(_: *Renderer, command: vk.VkCommandBuffer, image: *Image, old: vk.VkImageLayout, new: vk.VkImageLayout, scope: Barrier) void {
        const image_barrier: vk.VkImageMemoryBarrier2 = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
            .srcStageMask = scope.src_stage,
            .srcAccessMask = scope.src_access,
            .dstStageMask = scope.dst_stage,
            .dstAccessMask = scope.dst_access,
            .oldLayout = old,
            .newLayout = new,
            .srcQueueFamilyIndex = scope.src_family,
            .dstQueueFamilyIndex = scope.dst_family,
            .image = image.image,
            .subresourceRange = color_range,
        };
        const dependency: vk.VkDependencyInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_DEPENDENCY_INFO, .imageMemoryBarrierCount = 1, .pImageMemoryBarriers = &image_barrier };
        vk.vkCmdPipelineBarrier2(command, &dependency);
    }

    /// Makes a texture ready to sample in the frame being recorded: a client's
    /// buffer is taken over from its queue once per frame, after its writes.
    fn use(self: *Renderer, frame: *Frame, texture: *Texture) ?*Image {
        const image = texture.image orelse return null;
        image.last_use = frame.serial;
        if (!texture.foreign or texture.acquired == frame.serial) return image;
        frame.foreign.append(self.allocator, self.retain(texture)) catch return null;
        texture.acquired = frame.serial;
        // Implicit sync: wait for the client's pending writes.
        if (texture.fd >= 0) {
            const fence = exportReadFence(texture.fd);
            if (fence >= 0) _ = self.waitFence(fence);
        }
        const old = if (image.layout == vk.VK_IMAGE_LAYOUT_PREINITIALIZED) image.layout else vk.VK_IMAGE_LAYOUT_GENERAL;
        self.barrier(frame.prepare, image, old, vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, .{
            .dst_stage = vk.VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
            .dst_access = vk.VK_ACCESS_2_SHADER_SAMPLED_READ_BIT | vk.VK_ACCESS_2_TRANSFER_READ_BIT,
            .src_family = self.foreign_family,
            .dst_family = self.queue_family,
        });
        frame.prepared = true;
        image.layout = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        return image;
    }

    // -------------------------------------------------------------- textures

    /// A texture for pixels uploaded later.
    pub fn createTexture(self: *Renderer) ?*Texture {
        const texture = self.allocator.create(Texture) catch return null;
        texture.* = .{};
        return texture;
    }

    pub fn retain(_: *Renderer, texture: *Texture) *Texture {
        texture.refs += 1;
        return texture;
    }

    /// Drops a reference; the last one destroys the texture once no frame uses it.
    pub fn release(self: *Renderer, texture: *Texture) void {
        texture.refs -= 1;
        if (texture.refs != 0) return;
        if (texture.image) |image| self.retire(image);
        if (texture.fd >= 0) _ = linux.close(texture.fd);
        self.allocator.destroy(texture);
    }

    /// Uploads premultiplied ARGB pixels (BGRA bytes) into `texture`.
    pub fn upload(self: *Renderer, texture: *Texture, pixels: []const u32, width: u32, height: u32) void {
        if (texture.foreign or width == 0 or height == 0) return;
        const frame = self.open() orelse return;
        const size = @as(usize, width) * height * 4;
        const staging = self.stage(frame, size) orelse return;
        @memcpy(staging.memory[0..size], std.mem.sliceAsBytes(pixels[0 .. @as(usize, width) * height]));
        if (texture.image) |old| if (old.width != width or old.height != height) {
            self.retire(old);
            texture.image = null;
        };
        const usage = vk.VK_IMAGE_USAGE_SAMPLED_BIT | vk.VK_IMAGE_USAGE_TRANSFER_DST_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT;
        const image = texture.image orelse self.createImage(width, height, usage) orelse return;
        texture.image = image;
        image.last_use = frame.serial;
        // Earlier frames' sampling (or readback) comes before the copy, in queue order.
        self.barrier(frame.prepare, image, image.layout, vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, .{
            .src_stage = vk.VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
            .dst_stage = vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
            .dst_access = vk.VK_ACCESS_2_TRANSFER_WRITE_BIT,
        });
        const region: vk.VkBufferImageCopy = .{
            .bufferOffset = staging.offset,
            .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
            .imageExtent = .{ .width = width, .height = height, .depth = 1 },
        };
        vk.vkCmdCopyBufferToImage(frame.prepare, staging.buffer, image.image, vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, 1, &region);
        self.barrier(frame.prepare, image, vk.VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL, vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, .{
            .src_stage = vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
            .src_access = vk.VK_ACCESS_2_TRANSFER_WRITE_BIT,
            .dst_stage = vk.VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
            .dst_access = vk.VK_ACCESS_2_SHADER_SAMPLED_READ_BIT | vk.VK_ACCESS_2_TRANSFER_READ_BIT,
        });
        image.layout = vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL;
        frame.prepared = true;
    }

    /// Room for `size` bytes in the frame's staging memory.
    fn stage(self: *Renderer, frame: *Frame, size: usize) ?struct { buffer: vk.VkBuffer, memory: []u8, offset: usize } {
        const offset = std.mem.alignForward(usize, frame.staging_used, 16);
        const last = if (frame.staging.items.len > 0) &frame.staging.items[frame.staging.items.len - 1] else null;
        if (last) |buffer| if (offset + size <= buffer.size) {
            frame.staging_used = offset + size;
            return .{ .buffer = buffer.buffer, .memory = buffer.mapped[offset..buffer.size], .offset = offset };
        };
        // A larger buffer; the earlier ones stay until the frame is done.
        const capacity = @max(size, if (last) |buffer| buffer.size * 2 else 4 << 20);
        const buffer = self.createBuffer(capacity, vk.VK_BUFFER_USAGE_TRANSFER_SRC_BIT) orelse return null;
        frame.staging.append(self.allocator, buffer) catch {
            var unused = buffer;
            self.destroyBuffer(&unused);
            return null;
        };
        frame.staging_used = size;
        return .{ .buffer = buffer.buffer, .memory = buffer.mapped[0..buffer.size], .offset = 0 };
    }

    /// Draws CPU pixels once, through a texture released after the frame.
    pub fn drawPixels(self: *Renderer, pixels: []const u32, width: u32, height: u32, rect: Rect, clip: ?Clip, opacity: f32) void {
        const texture = self.createTexture() orelse return;
        defer self.release(texture);
        self.upload(texture, pixels, width, height);
        self.draw(texture, rect, clip, opacity, false);
    }

    const ModifierInfo = struct { modifier: u64, planes: u32 };

    /// The formats and modifiers clients' GPU buffers may use: those Vulkan
    /// can import from a dmabuf and sample.
    pub fn dmabufFormats(self: *Renderer, allocator: std.mem.Allocator) ![]FormatModifier {
        var list: std.ArrayList(FormatModifier) = .empty;
        errdefer list.deinit(allocator);
        if (!self.dmabufs) return list.toOwnedSlice(allocator);
        for (client_formats) |entry| {
            const modifiers = try self.formatModifiers(allocator, entry.format, vk.VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_BIT | vk.VK_FORMAT_FEATURE_2_SAMPLED_IMAGE_FILTER_LINEAR_BIT, vk.VK_IMAGE_USAGE_SAMPLED_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT, vk.VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT);
            defer allocator.free(modifiers);
            for (modifiers) |entry_mod| try list.append(allocator, .{ .format = entry.fourcc, .modifier = entry_mod.modifier });
        }
        return list.toOwnedSlice(allocator);
    }

    /// The layout modifiers of `format` with `features` in which a dmabuf
    /// can be shared (`sharing`: imported or exported) for `usage`.
    fn formatModifiers(self: *Renderer, allocator: std.mem.Allocator, format: vk.VkFormat, features: vk.VkFormatFeatureFlags2, usage: vk.VkImageUsageFlags, sharing: vk.VkExternalMemoryFeatureFlags) ![]ModifierInfo {
        var result: std.ArrayList(ModifierInfo) = .empty;
        errdefer result.deinit(allocator);
        var modifier_list: vk.VkDrmFormatModifierPropertiesList2EXT = .{ .sType = vk.VK_STRUCTURE_TYPE_DRM_FORMAT_MODIFIER_PROPERTIES_LIST_2_EXT };
        var properties: vk.VkFormatProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_FORMAT_PROPERTIES_2, .pNext = &modifier_list };
        vk.vkGetPhysicalDeviceFormatProperties2(self.physical, format, &properties);
        if (modifier_list.drmFormatModifierCount == 0) return result.toOwnedSlice(allocator);
        const entries = try allocator.alloc(vk.VkDrmFormatModifierProperties2EXT, modifier_list.drmFormatModifierCount);
        defer allocator.free(entries);
        modifier_list.pDrmFormatModifierProperties = entries.ptr;
        vk.vkGetPhysicalDeviceFormatProperties2(self.physical, format, &properties);
        for (entries[0..modifier_list.drmFormatModifierCount]) |entry| {
            if (entry.drmFormatModifierTilingFeatures & features != features) continue;
            var modifier_info: vk.VkPhysicalDeviceImageDrmFormatModifierInfoEXT = .{
                .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT,
                .drmFormatModifier = entry.drmFormatModifier,
                .sharingMode = vk.VK_SHARING_MODE_EXCLUSIVE,
            };
            var external_info: vk.VkPhysicalDeviceExternalImageFormatInfo = .{
                .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,
                .pNext = &modifier_info,
                .handleType = vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
            };
            const info: vk.VkPhysicalDeviceImageFormatInfo2 = .{
                .sType = vk.VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
                .pNext = &external_info,
                .format = format,
                .type = vk.VK_IMAGE_TYPE_2D,
                .tiling = vk.VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
                .usage = usage,
            };
            var external: vk.VkExternalImageFormatProperties = .{ .sType = vk.VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES };
            var image_properties: vk.VkImageFormatProperties2 = .{ .sType = vk.VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2, .pNext = &external };
            if (vk.vkGetPhysicalDeviceImageFormatProperties2(self.physical, &info, &image_properties) != vk.VK_SUCCESS) continue;
            if (external.externalMemoryProperties.externalMemoryFeatures & sharing != sharing) continue;
            try result.append(allocator, .{ .modifier = entry.drmFormatModifier, .planes = @min(entry.drmFormatModifierPlaneCount, 4) });
        }
        return result.toOwnedSlice(allocator);
    }

    /// Imports a client's GPU buffer for sampling; null when the device rejects it.
    pub fn importDmabuf(self: *Renderer, width: u32, height: u32, format: u32, planes: []const Plane) ?*Texture {
        const vk_format = clientFormat(format) orelse return null;
        const image = self.importImage(width, height, vk_format, planes, vk.VK_IMAGE_USAGE_SAMPLED_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT) orelse return null;
        // Client contents are kept from the first use on.
        image.layout = vk.VK_IMAGE_LAYOUT_PREINITIALIZED;
        const texture = self.createTexture() orelse {
            self.destroyImage(image);
            return null;
        };
        const duplicate = linux.fcntl(planes[0].fd, linux.F.DUPFD_CLOEXEC, 0);
        texture.* = .{ .image = image, .foreign = true, .fd = if (linux.errno(duplicate) == .SUCCESS) @intCast(duplicate) else -1 };
        return texture;
    }

    /// A dmabuf as a Vulkan image, in its planes' layout; all planes must lie
    /// in one buffer.
    fn importImage(self: *Renderer, width: u32, height: u32, format: vk.VkFormat, planes: []const Plane, usage: vk.VkImageUsageFlags) ?*Image {
        if (!self.dmabufs or planes.len == 0 or planes.len > 4) return null;
        const modifier = planes[0].modifier;
        if (modifier == modifier_invalid) return null;
        for (planes[1..]) |plane| if (plane.modifier != modifier or !sameFile(plane.fd, planes[0].fd)) return null;
        const image = self.allocator.create(Image) catch return null;
        image.* = .{ .width = width, .height = height, .format = format };
        var layouts: [4]vk.VkSubresourceLayout = undefined;
        for (planes, layouts[0..planes.len]) |plane, *layout| layout.* = .{ .offset = plane.offset, .rowPitch = plane.stride };
        var explicit: vk.VkImageDrmFormatModifierExplicitCreateInfoEXT = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,
            .drmFormatModifier = modifier,
            .drmFormatModifierPlaneCount = @intCast(planes.len),
            .pPlaneLayouts = &layouts,
        };
        const external: vk.VkExternalMemoryImageCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
            .pNext = &explicit,
            .handleTypes = vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
        };
        const initial: vk.VkImageLayout = if (usage & vk.VK_IMAGE_USAGE_SAMPLED_BIT != 0) vk.VK_IMAGE_LAYOUT_PREINITIALIZED else vk.VK_IMAGE_LAYOUT_UNDEFINED;
        const info = imageCreateInfo(width, height, format, vk.VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT, usage, initial, &external);
        if (vk.vkCreateImage(self.device, &info, null, &image.image) != vk.VK_SUCCESS) return self.failImage(image);
        // Vulkan takes over the descriptor it imports: give it a copy.
        const rc = linux.fcntl(planes[0].fd, linux.F.DUPFD_CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return self.failImage(image);
        const fd: i32 = @intCast(rc);
        var fd_properties: vk.VkMemoryFdPropertiesKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR };
        if (self.functions.memory_fd_properties.?(self.device, vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT, fd, &fd_properties) != vk.VK_SUCCESS) {
            _ = linux.close(fd);
            return self.failImage(image);
        }
        var requirements: vk.VkMemoryRequirements = undefined;
        vk.vkGetImageMemoryRequirements(self.device, image.image, &requirements);
        const kind = self.memoryType(requirements.memoryTypeBits & fd_properties.memoryTypeBits, 0) orelse {
            _ = linux.close(fd);
            return self.failImage(image);
        };
        var dedicated: vk.VkMemoryDedicatedAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO, .image = image.image };
        const import: vk.VkImportMemoryFdInfoKHR = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR,
            .pNext = &dedicated,
            .handleType = vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
            .fd = fd,
        };
        const allocate: vk.VkMemoryAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .pNext = &import, .allocationSize = requirements.size, .memoryTypeIndex = kind };
        if (vk.vkAllocateMemory(self.device, &allocate, null, &image.memory) != vk.VK_SUCCESS) {
            _ = linux.close(fd);
            return self.failImage(image);
        }
        if (vk.vkBindImageMemory(self.device, image.image, image.memory, 0) != vk.VK_SUCCESS) return self.failImage(image);
        if (!self.finishImage(image, format, usage & vk.VK_IMAGE_USAGE_SAMPLED_BIT != 0)) return self.failImage(image);
        return image;
    }

    /// Reads a texture back as premultiplied ARGB, for captures and previews.
    pub fn readTexture(self: *Renderer, texture: *Texture, width: u32, height: u32, out: []u32) bool {
        const image = texture.image orelse return false;
        if (image.width != width or image.height != height or out.len < @as(usize, width) * height) return false;
        // Only 8-bit formats are copied out as pixels.
        const swap = image.format == vk.VK_FORMAT_R8G8B8A8_UNORM;
        if (!swap and image.format != vk.VK_FORMAT_B8G8R8A8_UNORM) return false;
        const resume_rendering = self.rendering;
        const frame = self.open() orelse return false;
        _ = self.use(frame, texture) orelse return false;
        const size = @as(usize, width) * height * 4;
        if (!self.copyOut(frame, image, vk.VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL, size)) return false;
        if (!self.submit(true)) return false;
        const bytes = std.mem.sliceAsBytes(out[0 .. @as(usize, width) * height]);
        @memcpy(bytes, self.readback.mapped[0..size]);
        // RGBA bytes to ARGB words.
        if (swap) for (out[0 .. @as(usize, width) * height]) |*pixel| {
            const value = pixel.*;
            pixel.* = (value & 0xff00ff00) | ((value & 0xff) << 16) | ((value >> 16) & 0xff);
        };
        if (resume_rendering) self.resumeRendering();
        return true;
    }

    /// Copies `image` (left in `layout` afterwards) into the readback buffer,
    /// ending the rendering open in the frame first.
    fn copyOut(self: *Renderer, frame: *Frame, image: *Image, layout: vk.VkImageLayout, size: usize) bool {
        if (self.readback.size < size) {
            self.destroyBuffer(&self.readback);
            self.readback = self.createBuffer(size, vk.VK_BUFFER_USAGE_TRANSFER_DST_BIT) orelse return false;
        }
        if (self.rendering) {
            vk.vkCmdEndRendering(frame.draw);
            self.rendering = false;
        }
        const scope: Barrier = .{
            .src_stage = vk.VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT | vk.VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT | vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
            .src_access = vk.VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT | vk.VK_ACCESS_2_TRANSFER_WRITE_BIT,
            .dst_stage = vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
            .dst_access = vk.VK_ACCESS_2_TRANSFER_READ_BIT,
        };
        self.barrier(frame.draw, image, image.layout, vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, scope);
        const region: vk.VkBufferImageCopy = .{
            .imageSubresource = .{ .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT, .layerCount = 1 },
            .imageExtent = .{ .width = image.width, .height = image.height, .depth = 1 },
        };
        vk.vkCmdCopyImageToBuffer(frame.draw, image.image, vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, self.readback.buffer, 1, &region);
        self.barrier(frame.draw, image, vk.VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, layout, .{
            .src_stage = vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
            .dst_stage = vk.VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT | vk.VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
            .dst_access = vk.VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | vk.VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT | vk.VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
        });
        image.layout = layout;
        // The host reads the buffer after the copy.
        const memory_barrier: vk.VkMemoryBarrier2 = .{
            .sType = vk.VK_STRUCTURE_TYPE_MEMORY_BARRIER_2,
            .srcStageMask = vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
            .srcAccessMask = vk.VK_ACCESS_2_TRANSFER_WRITE_BIT,
            .dstStageMask = vk.VK_PIPELINE_STAGE_2_HOST_BIT,
            .dstAccessMask = vk.VK_ACCESS_2_HOST_READ_BIT,
        };
        const dependency: vk.VkDependencyInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_DEPENDENCY_INFO, .memoryBarrierCount = 1, .pMemoryBarriers = &memory_barrier };
        vk.vkCmdPipelineBarrier2(frame.draw, &dependency);
        return true;
    }

    /// Makes the GPU wait for a client's fence (a sync_file, taken over)
    /// before the next submission, such as the frame sampling its buffer.
    pub fn waitFence(self: *Renderer, fd: i32) bool {
        const frame = self.open() orelse {
            _ = linux.close(fd);
            return false;
        };
        if (!self.sync_files or frame.wait == null) {
            // Without sync_file semaphores, the CPU waits, briefly.
            pollFence(fd, 50);
            _ = linux.close(fd);
            return true;
        }
        if (frame.wait_fd < 0) {
            frame.wait_fd = fd;
            return true;
        }
        const merged = mergeFences(frame.wait_fd, fd);
        if (merged >= 0) {
            _ = linux.close(frame.wait_fd);
            _ = linux.close(fd);
            frame.wait_fd = merged;
            return true;
        }
        pollFence(fd, 50);
        _ = linux.close(fd);
        return true;
    }

    // -------------------------------------------------------------- targets

    /// How many frames old the next buffer's content is: 0 when unknown.
    pub fn bufferAge(_: *Renderer, target: *Target) u32 {
        // An offscreen target is one image that keeps the last frame.
        if (target.offscreen()) return 1;
        const slot = target.nextSlot() orelse return 0;
        if (slot.drawn == 0) return 0;
        return @intCast(@min(target.frames - slot.drawn + 1, std.math.maxInt(u32)));
    }

    /// Starts drawing into `target`, cleared to opaque `background` (ARGB).
    /// With `damage`, only that part is cleared and drawn; the rest keeps
    /// the buffer's previous content.
    /// The scene is drawn upright and turned by `transform` (a wl_output
    /// transform) into the buffer; quarter turns swap the scene's sides.
    pub fn begin(self: *Renderer, target: *Target, background: u32, damage: ?Clip, transform: u32) bool {
        // A frame never finished (headless outputs aren't scanned out) goes now.
        if (self.target != null and self.current != null) _ = self.submit(false);
        self.target = null;
        self.image = null;
        const slot = target.nextSlot() orelse return false;
        const frame = self.open() orelse return false;
        const image = slot.image;
        image.last_use = frame.serial;
        if (!target.offscreen() and image.layout != vk.VK_IMAGE_LAYOUT_UNDEFINED) {
            // Scanout buffers come back from the display's queue.
            self.barrier(frame.draw, image, vk.VK_IMAGE_LAYOUT_GENERAL, vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .{
                .dst_stage = vk.VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
                .dst_access = vk.VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | vk.VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
                .src_family = self.foreign_family,
                .dst_family = self.queue_family,
            });
        } else if (image.layout != vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL) {
            self.barrier(frame.draw, image, image.layout, vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .{
                .src_stage = vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT | vk.VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
                .dst_stage = vk.VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
                .dst_access = vk.VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | vk.VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            });
        }
        image.layout = vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
        self.target = target;
        self.image = image;
        self.target_size = .{ @floatFromInt(target.width), @floatFromInt(target.height) };
        self.viewport = if (transform & 1 != 0) .{ self.target_size[1], self.target_size[0] } else self.target_size;
        const m = transformMatrix(transform);
        for (&self.transform, m) |*out, value| out.* = @floatCast(value);
        self.frame_clip = damage;
        self.resumeRendering();
        if (self.bufferBox(null)) |box| {
            const channel = struct {
                fn of(color: u32, shift: u5) f32 {
                    return @as(f32, @floatFromInt((color >> shift) & 0xff)) / 255.0;
                }
            };
            const attachment: vk.VkClearAttachment = .{
                .aspectMask = vk.VK_IMAGE_ASPECT_COLOR_BIT,
                .clearValue = .{ .color = .{ .float32 = .{ channel.of(background, 16), channel.of(background, 8), channel.of(background, 0), 1 } } },
            };
            const rect: vk.VkClearRect = .{ .rect = box, .layerCount = 1 };
            vk.vkCmdClearAttachments(frame.draw, 1, &attachment, 1, &rect);
        }
        return true;
    }

    /// Opens rendering into the current target again, keeping its content.
    fn resumeRendering(self: *Renderer) void {
        const image = self.image orelse return;
        const frame = self.open() orelse return;
        const command = frame.draw;
        const width: u32 = @intFromFloat(self.target_size[0]);
        const height: u32 = @intFromFloat(self.target_size[1]);
        if (image.layout != vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL) {
            self.barrier(command, image, image.layout, vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .{
                .src_stage = vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
                .dst_stage = vk.VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT,
                .dst_access = vk.VK_ACCESS_2_COLOR_ATTACHMENT_READ_BIT | vk.VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
            });
            image.layout = vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL;
        }
        image.last_use = frame.serial;
        const attachment: vk.VkRenderingAttachmentInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
            .imageView = image.view,
            .imageLayout = vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
            .loadOp = vk.VK_ATTACHMENT_LOAD_OP_LOAD,
            .storeOp = vk.VK_ATTACHMENT_STORE_OP_STORE,
        };
        const info: vk.VkRenderingInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_RENDERING_INFO,
            .renderArea = .{ .extent = .{ .width = width, .height = height } },
            .layerCount = 1,
            .colorAttachmentCount = 1,
            .pColorAttachments = &attachment,
        };
        vk.vkCmdBeginRendering(command, &info);
        self.rendering = true;
        const viewport: vk.VkViewport = .{ .width = self.target_size[0], .height = self.target_size[1], .maxDepth = 1 };
        vk.vkCmdSetViewport(command, 0, 1, &viewport);
        self.pipeline = null;
    }

    /// Draws `texture` stretched over `rect`, optionally clipped and faded.
    pub fn draw(self: *Renderer, texture: *Texture, rect: Rect, clip: ?Clip, opacity: f32, opaque_alpha: bool) void {
        self.drawMapped(texture, rect, UvMap.identity, clip, opacity, opaque_alpha);
    }

    /// Draws `texture` over `rect`, sampling it through `uv`.
    pub fn drawMapped(self: *Renderer, texture: *Texture, rect: Rect, uv: UvMap, clip: ?Clip, opacity: f32, opaque_alpha: bool) void {
        if (!self.rendering) return;
        const frame = self.current orelse return;
        const box = self.bufferBox(clip) orelse return;
        const image = self.use(frame, texture) orelse return;
        if (image.set == null) return;
        const command = frame.draw;
        const pipeline = self.pipelines[if (!opaque_alpha or opacity < 1.0) 0 else 1];
        if (pipeline != self.pipeline) {
            vk.vkCmdBindPipeline(command, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, pipeline);
            self.pipeline = pipeline;
        }
        vk.vkCmdSetScissor(command, 0, 1, &box);
        vk.vkCmdBindDescriptorSets(command, vk.VK_PIPELINE_BIND_POINT_GRAPHICS, self.pipeline_layout, 0, 1, &image.set, 0, null);
        const m = self.transform;
        const constants: Constants = .{
            .rect = .{ @floatCast(rect.x), @floatCast(rect.y), @floatCast(rect.width), @floatCast(rect.height) },
            .out_x = .{ m[0], m[1], m[2], 0 },
            .out_y = .{ m[3], m[4], m[5], 0 },
            .viewport = self.viewport,
            .uv_origin = uv.origin,
            .uv_x = uv.x,
            .uv_y = uv.y,
            .opacity = opacity,
            .opaque_alpha = if (opaque_alpha) 1 else 0,
        };
        vk.vkCmdPushConstants(command, self.pipeline_layout, vk.VK_SHADER_STAGE_VERTEX_BIT | vk.VK_SHADER_STAGE_FRAGMENT_BIT, 0, @sizeOf(Constants), &constants);
        vk.vkCmdDraw(command, 4, 1, 0, 0);
    }

    /// `clip` within the frame's damage, turned into buffer pixels; null when nothing is left.
    fn bufferBox(self: *Renderer, clip: ?Clip) ?vk.VkRect2D {
        const width: i32 = @intFromFloat(self.target_size[0]);
        const height: i32 = @intFromFloat(self.target_size[1]);
        var box = clip orelse self.frame_clip orelse return .{ .extent = .{ .width = @intCast(width), .height = @intCast(height) } };
        if (clip != null) if (self.frame_clip) |frame| {
            const left = @max(box.x, frame.x);
            const top = @max(box.y, frame.y);
            const right = @min(box.x + box.width, frame.x + frame.width);
            const bottom = @min(box.y + box.height, frame.y + frame.height);
            box = .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
        };
        if (box.width <= 0 or box.height <= 0) return null;
        // The scene box, turned into buffer pixels.
        const m = self.transform;
        var lo = [2]f32{ std.math.floatMax(f32), std.math.floatMax(f32) };
        var hi = [2]f32{ -std.math.floatMax(f32), -std.math.floatMax(f32) };
        for ([_][2]f32{ .{ @floatFromInt(box.x), @floatFromInt(box.y) }, .{ @floatFromInt(box.x + box.width), @floatFromInt(box.y + box.height) } }) |corner| {
            const qx = corner[0] / self.viewport[0];
            const qy = corner[1] / self.viewport[1];
            const bx = (m[0] * qx + m[1] * qy + m[2]) * self.target_size[0];
            const by = (m[3] * qx + m[4] * qy + m[5]) * self.target_size[1];
            lo = .{ @min(lo[0], bx), @min(lo[1], by) };
            hi = .{ @max(hi[0], bx), @max(hi[1], by) };
        }
        // Vulkan wants boxes inside the target.
        const x0: i32 = @max(0, @as(i32, @intFromFloat(@floor(lo[0]))));
        const y0: i32 = @max(0, @as(i32, @intFromFloat(@floor(lo[1]))));
        const x1: i32 = @min(width, @as(i32, @intFromFloat(@ceil(hi[0]))));
        const y1: i32 = @min(height, @as(i32, @intFromFloat(@ceil(hi[1]))));
        if (x1 <= x0 or y1 <= y0) return null;
        return .{ .offset = .{ .x = x0, .y = y0 }, .extent = .{ .width = @intCast(x1 - x0), .height = @intCast(y1 - y0) } };
    }

    /// Reads the frame just drawn into the current target, before `finish`,
    /// as opaque ARGB rows from the top, for captures.
    pub fn readFrame(self: *Renderer, width: u32, height: u32, out: []u32) bool {
        const w: usize = width;
        const h: usize = height;
        if (w == 0 or h == 0 or out.len < w * h) return false;
        const image = self.image orelse return false;
        if (image.width != width or image.height != height) return false;
        const frame = self.current orelse return false;
        if (!self.copyOut(frame, image, vk.VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, w * h * 4)) return false;
        if (!self.submit(true)) return false;
        // Targets hold BGRA bytes: ARGB words.
        const words: [*]const u32 = @ptrCast(@alignCast(self.readback.mapped));
        for (out[0 .. w * h], words[0 .. w * h]) |*pixel, value| pixel.* = 0xff000000 | value;
        return true;
    }

    /// Finishes the frame; returns the buffer to scan out, locked until
    /// released. `last_fence` then signals when the GPU has drawn it.
    pub fn finish(self: *Renderer, target: *Target) ?*Scanout {
        defer {
            self.target = null;
            self.image = null;
        }
        if (self.target != target) return null;
        const slot = target.slotOf(self.image orelse return null) orelse return null;
        const frame = self.open() orelse return null;
        if (self.rendering) {
            vk.vkCmdEndRendering(frame.draw);
            self.rendering = false;
        }
        const image = slot.image;
        image.last_use = frame.serial;
        if (!target.offscreen()) {
            // The display reads it next.
            self.barrier(frame.draw, image, image.layout, vk.VK_IMAGE_LAYOUT_GENERAL, .{
                .src_stage = vk.VK_PIPELINE_STAGE_2_COLOR_ATTACHMENT_OUTPUT_BIT | vk.VK_PIPELINE_STAGE_2_TRANSFER_BIT,
                .src_access = vk.VK_ACCESS_2_COLOR_ATTACHMENT_WRITE_BIT,
                .src_family = self.queue_family,
                .dst_family = self.foreign_family,
            });
            image.layout = vk.VK_IMAGE_LAYOUT_GENERAL;
        }
        if (!self.submit(false)) return null;
        target.frames += 1;
        slot.drawn = target.frames;
        const scanout = if (slot.scanout) |*scanout| scanout else return null;
        slot.busy = true;
        return scanout;
    }

    /// A scanout target in one of `modifiers`, the layouts the display takes
    /// that Vulkan can draw into; with none, linear buffers, which displays
    /// always take but are costly to scan out and to flip. `card_buffers`
    /// takes linear buffers the card allocates itself: some drivers (Intel's
    /// xe) only scan out buffers made for it, never ones Vulkan exports.
    pub fn createTarget(self: *Renderer, width: u32, height: u32, modifiers: []const u64, card_buffers: bool) Error!*Target {
        const card = self.card orelse return error.NoSurface;
        if (!self.dmabufs) return error.NoSurface;
        if (!self.card_device or card_buffers) {
            const target = try self.allocator.create(Target);
            errdefer self.allocator.destroy(target);
            target.* = .{ .renderer = self, .width = width, .height = height };
            errdefer target.destroySlots();
            for (&target.slots) |*slot| {
                try self.cardScanout(card, width, height, slot);
                target.count += 1;
            }
            return target;
        }
        const drawable = self.formatModifiers(self.allocator, target_format, vk.VK_FORMAT_FEATURE_2_COLOR_ATTACHMENT_BIT, vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT, vk.VK_EXTERNAL_MEMORY_FEATURE_EXPORTABLE_BIT) catch return error.OutOfMemory;
        defer self.allocator.free(drawable);
        var wanted: [64]u64 = undefined;
        var count: usize = 0;
        for (modifiers) |modifier| if (count < wanted.len) for (drawable) |entry| if (entry.modifier == modifier) {
            wanted[count] = modifier;
            count += 1;
            break;
        };
        const explicit = count > 0;
        if (!explicit) {
            // Linear where the device draws it; else whatever layout it picks.
            const linear = for (drawable) |entry| {
                if (entry.modifier == modifier_linear) break true;
            } else false;
            if (linear) {
                wanted[0] = modifier_linear;
                count = 1;
            } else {
                count = @min(drawable.len, wanted.len);
                for (wanted[0..count], drawable[0..count]) |*out, entry| out.* = entry.modifier;
            }
        }
        if (self.xe) if (self.xeTarget(card, width, height, wanted[0..count], drawable, explicit)) |target| return target;
        const target = try self.allocator.create(Target);
        errdefer self.allocator.destroy(target);
        target.* = .{ .renderer = self, .width = width, .height = height, .explicit = explicit };
        errdefer target.destroySlots();
        for (&target.slots) |*slot| {
            try self.allocateScanout(width, height, wanted[0..count], drawable, slot);
            target.count += 1;
        }
        return target;
    }

    /// A buffer the device allocates in one of `modifiers` and shares as a
    /// dmabuf for the display, drawn through its image.
    fn allocateScanout(self: *Renderer, width: u32, height: u32, modifiers: []const u64, drawable: []const ModifierInfo, slot: *Slot) Error!void {
        if (modifiers.len == 0) return error.NoSurface;
        const image = try self.allocator.create(Image);
        image.* = .{ .width = width, .height = height };
        errdefer self.destroyImage(image);
        var list: vk.VkImageDrmFormatModifierListCreateInfoEXT = .{
            .sType = vk.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_LIST_CREATE_INFO_EXT,
            .drmFormatModifierCount = @intCast(modifiers.len),
            .pDrmFormatModifiers = modifiers.ptr,
        };
        const external: vk.VkExternalMemoryImageCreateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
            .pNext = &list,
            .handleTypes = vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
        };
        const info = imageCreateInfo(width, height, target_format, vk.VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT, vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT, vk.VK_IMAGE_LAYOUT_UNDEFINED, &external);
        if (vk.vkCreateImage(self.device, &info, null, &image.image) != vk.VK_SUCCESS) return error.NoSurface;
        var requirements: vk.VkMemoryRequirements = undefined;
        vk.vkGetImageMemoryRequirements(self.device, image.image, &requirements);
        const kind = self.memoryType(requirements.memoryTypeBits, vk.VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT) orelse self.memoryType(requirements.memoryTypeBits, 0) orelse return error.NoSurface;
        var dedicated: vk.VkMemoryDedicatedAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO, .image = image.image };
        const export_info: vk.VkExportMemoryAllocateInfo = .{
            .sType = vk.VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO,
            .pNext = &dedicated,
            .handleTypes = vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
        };
        const allocate: vk.VkMemoryAllocateInfo = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .pNext = &export_info, .allocationSize = requirements.size, .memoryTypeIndex = kind };
        if (vk.vkAllocateMemory(self.device, &allocate, null, &image.memory) != vk.VK_SUCCESS) return error.NoSurface;
        if (vk.vkBindImageMemory(self.device, image.image, image.memory, 0) != vk.VK_SUCCESS) return error.NoSurface;
        if (!self.finishImage(image, target_format, false)) return error.NoSurface;
        // The layout the driver picked, and where its planes lie.
        var chosen: vk.VkImageDrmFormatModifierPropertiesEXT = .{ .sType = vk.VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_PROPERTIES_EXT };
        if (self.functions.modifier_properties.?(self.device, image.image, &chosen) != vk.VK_SUCCESS) return error.NoSurface;
        const plane_count: usize = for (drawable) |entry| {
            if (entry.modifier == chosen.drmFormatModifier) break entry.planes;
        } else return error.NoSurface;
        if (plane_count == 0) return error.NoSurface;
        var scanout: Scanout = .{ .width = width, .height = height, .modifier = chosen.drmFormatModifier, .plane_count = plane_count };
        const aspects = [_]vk.VkImageAspectFlags{ vk.VK_IMAGE_ASPECT_MEMORY_PLANE_0_BIT_EXT, vk.VK_IMAGE_ASPECT_MEMORY_PLANE_1_BIT_EXT, vk.VK_IMAGE_ASPECT_MEMORY_PLANE_2_BIT_EXT, vk.VK_IMAGE_ASPECT_MEMORY_PLANE_3_BIT_EXT };
        for (scanout.planes[0..plane_count], aspects[0..plane_count]) |*plane, aspect| {
            const subresource: vk.VkImageSubresource = .{ .aspectMask = aspect };
            var layout: vk.VkSubresourceLayout = undefined;
            vk.vkGetImageSubresourceLayout(self.device, image.image, &subresource, &layout);
            plane.* = .{ .offset = @intCast(layout.offset), .stride = @intCast(layout.rowPitch) };
        }
        const get: vk.VkMemoryGetFdInfoKHR = .{ .sType = vk.VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR, .memory = image.memory, .handleType = vk.VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT };
        if (self.functions.memory_fd.?(self.device, &get, &scanout.fd) != vk.VK_SUCCESS) return error.NoSurface;
        slot.image = image;
        slot.scanout = scanout;
    }

    /// A linear buffer of the card's own, which lavapipe draws into for a
    /// card without a Vulkan driver.
    fn cardScanout(self: *Renderer, card: i32, width: u32, height: u32, slot: *Slot) Error!void {
        const buffer = kms.sharedDumbBuffer(card, width, height) orelse return error.NoSurface;
        try self.adoptScanout(buffer.fd, width, height, buffer.stride, modifier_linear, slot);
    }

    /// Scanout buffers xe allocates for the display, in the best of
    /// `modifiers` whose layout is known; null where it allocates none.
    fn xeTarget(self: *Renderer, card: i32, width: u32, height: u32, modifiers: []const u64, drawable: []const ModifierInfo, explicit: bool) ?*Target {
        layouts: for (intel_layouts) |layout| {
            if (std.mem.indexOfScalar(u64, modifiers, layout.modifier) == null) continue;
            // Each layout here is one plane: Xe2 keeps compression out of the buffer.
            for (drawable) |entry| {
                if (entry.modifier == layout.modifier) {
                    if (entry.planes != 1) continue :layouts;
                    break;
                }
            } else continue;
            const target = self.allocator.create(Target) catch return null;
            target.* = .{ .renderer = self, .width = width, .height = height, .explicit = explicit };
            for (&target.slots) |*slot| {
                self.xeScanout(card, width, height, layout, slot) catch break;
                target.count += 1;
            }
            if (target.count == target.slots.len) return target;
            target.destroySlots();
            self.allocator.destroy(target);
        }
        return null;
    }

    fn xeScanout(self: *Renderer, card: i32, width: u32, height: u32, layout: IntelLayout, slot: *Slot) Error!void {
        const stride = std.mem.alignForward(u32, width * 4, layout.stride);
        const rows = std.mem.alignForward(u32, height, layout.rows);
        const fd = kms.xeScanoutBuffer(card, @as(u64, stride) * rows) orelse return error.NoSurface;
        try self.adoptScanout(fd, width, height, stride, layout.modifier, slot);
    }

    /// Makes `fd`, a one-plane buffer of the card's, the scanout buffer of
    /// `slot`, imported to draw into; on failure `fd` is closed.
    fn adoptScanout(self: *Renderer, fd: i32, width: u32, height: u32, stride: u32, modifier: u64, slot: *Slot) Error!void {
        var scanout: Scanout = .{ .fd = fd, .width = width, .height = height, .modifier = modifier, .plane_count = 1 };
        scanout.planes[0] = .{ .offset = 0, .stride = stride };
        const planes = [_]Plane{.{ .fd = fd, .offset = 0, .stride = stride, .modifier = modifier }};
        slot.image = self.importImage(width, height, target_format, &planes, vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT) orelse {
            scanout.deinit();
            return error.NoSurface;
        };
        slot.scanout = scanout;
    }

    /// An offscreen target: one image, for headless outputs and captures.
    /// Frames stay in it to be read back.
    pub fn createOffscreen(self: *Renderer, width: u32, height: u32) Error!*Target {
        const image = self.createImage(width, height, vk.VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | vk.VK_IMAGE_USAGE_TRANSFER_SRC_BIT) orelse return error.NoSurface;
        const target = self.allocator.create(Target) catch {
            self.destroyImage(image);
            return error.OutOfMemory;
        };
        target.* = .{ .renderer = self, .width = width, .height = height, .count = 1 };
        target.slots[0].image = image;
        return target;
    }
};

/// One buffer of a target: a scanout buffer and its image, or an offscreen image.
const Slot = struct {
    scanout: ?Scanout = null,
    image: *Image = undefined,
    /// The target's frame count when it was last drawn; 0 for never.
    drawn: u64 = 0,
    /// Locked by the display: on screen or waiting for its flip.
    busy: bool = false,
};

/// Where frames are drawn: buffers the display scans out, or one offscreen image.
pub const Target = struct {
    renderer: *Renderer,
    width: u32,
    height: u32,
    slots: [3]Slot = @splat(.{}),
    count: usize = 0,
    /// Frames finished so far, for buffer ages.
    frames: u64 = 0,
    /// The buffer on screen, and the one waiting for its flip.
    front: ?*Scanout = null,
    pending: ?*Scanout = null,
    /// Whether the buffers were allocated with explicit layout modifiers.
    explicit: bool = false,
    /// Whether any of its frames reached the screen.
    shown: bool = false,

    /// Whether it is an offscreen image, holding the upright scene.
    pub fn offscreen(self: *const Target) bool {
        return self.slots[0].scanout == null;
    }

    /// The buffer the next frame is drawn into: the free one drawn most recently.
    fn nextSlot(self: *Target) ?*Slot {
        var best: ?*Slot = null;
        for (self.slots[0..self.count]) |*slot| {
            if (slot.busy) continue;
            if (best == null or slot.drawn > best.?.drawn) best = slot;
        }
        return best;
    }

    fn slotOf(self: *Target, image: *Image) ?*Slot {
        for (self.slots[0..self.count]) |*slot| if (slot.image == image) return slot;
        return null;
    }

    /// The pending buffer reached the screen; the old front can be drawn again.
    pub fn flipped(self: *Target) void {
        if (self.pending != null) self.shown = true;
        if (self.front) |scanout| self.discard(scanout);
        self.front = self.pending;
        self.pending = null;
    }

    /// A buffer that could not be shown, or is no longer, can be drawn again.
    pub fn discard(self: *Target, scanout: *Scanout) void {
        for (self.slots[0..self.count]) |*slot| if (slot.scanout) |*candidate| if (candidate == scanout) {
            slot.busy = false;
        };
    }

    fn destroySlots(self: *Target) void {
        const renderer = self.renderer;
        for (&self.slots, 0..) |*slot, index| {
            if (index < self.count) renderer.retire(slot.image);
            if (slot.scanout) |*scanout| scanout.deinit();
            slot.* = .{};
        }
        self.count = 0;
    }

    pub fn destroy(self: *Target) void {
        const renderer = self.renderer;
        if (renderer.target == self) {
            if (renderer.current != null) _ = renderer.submit(false);
            renderer.target = null;
            renderer.image = null;
        }
        self.destroySlots();
        renderer.allocator.destroy(self);
    }
};

test "offscreen targets draw and read back without a GPU" {
    // Vulkan is linked on Linux only.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const renderer = try Renderer.init(allocator, null);
    defer renderer.deinit();
    const target = try renderer.createOffscreen(64, 32);
    defer target.destroy();
    try std.testing.expect(renderer.begin(target, 0xff336699, null, 0));
    const red: [4]u32 = @splat(0xffff0000);
    renderer.drawPixels(&red, 2, 2, .{ .x = 0, .y = 0, .width = 16, .height = 8 }, null, 1);
    var pixels: [64 * 32]u32 = undefined;
    try std.testing.expect(renderer.readFrame(64, 32, &pixels));
    // Rows come back top first: the red square is at the top-left.
    try std.testing.expectEqual(@as(u32, 0xffff0000), pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xffff0000), pixels[7 * 64 + 15]);
    try std.testing.expectEqual(@as(u32, 0xff336699), pixels[8 * 64 + 15]);
    try std.testing.expectEqual(@as(u32, 0xff336699), pixels[31 * 64 + 63]);
    // Damage-limited frames keep the rest of the last frame.
    try std.testing.expectEqual(@as(u32, 1), renderer.bufferAge(target));
    try std.testing.expect(renderer.begin(target, 0xff000000, .{ .x = 32, .y = 0, .width = 32, .height = 32 }, 0));
    try std.testing.expect(renderer.readFrame(64, 32, &pixels));
    try std.testing.expectEqual(@as(u32, 0xffff0000), pixels[0]);
    try std.testing.expectEqual(@as(u32, 0xff000000), pixels[40]);
    // Uploaded textures read back as they were given.
    const texture = renderer.createTexture() orelse return error.OutOfMemory;
    defer renderer.release(texture);
    const square = [_]u32{ 0xff102030, 0x80402010, 0x00000000, 0xffffffff };
    renderer.upload(texture, &square, 2, 2);
    var back: [4]u32 = undefined;
    try std.testing.expect(renderer.readTexture(texture, 2, 2, &back));
    try std.testing.expectEqualSlices(u32, &square, &back);
}

test "integration: Vulkan draws into scanout buffers on every GPU" {
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tested: usize = 0;
    var name_buffer: [32]u8 = undefined;
    for (128..136) |minor| {
        const path = std.fmt.bufPrintSentinel(&name_buffer, "/dev/dri/renderD{d}", .{minor}, 0) catch unreachable;
        const device = std.Io.Dir.cwd().openFile(std.testing.io, path, .{ .mode = .read_write }) catch continue;
        defer device.close(std.testing.io);
        const fd = device.handle;
        const renderer = Renderer.init(allocator, fd) catch |err| {
            std.debug.print("{s}: no renderer ({s})\n", .{ path, @errorName(err) });
            continue;
        };
        defer renderer.deinit();
        const target = try renderer.createTarget(256, 128, &.{}, false);
        defer target.destroy();
        try std.testing.expectEqual(@as(u32, 0), renderer.bufferAge(target));
        try std.testing.expect(renderer.begin(target, 0xff336699, null, 0));
        const pixels: [4]u32 = @splat(0xffff0000);
        renderer.drawPixels(&pixels, 2, 2, .{ .x = 10, .y = 10, .width = 50, .height = 50 }, null, 1);
        var frame: [256 * 128]u32 = undefined;
        try std.testing.expect(renderer.readFrame(256, 128, &frame));
        try std.testing.expectEqual(@as(u32, 0xff336699), frame[0]);
        try std.testing.expectEqual(@as(u32, 0xffff0000), frame[20 * 256 + 20]);
        const scanout = renderer.finish(target) orelse return error.NoBuffer;
        defer target.discard(scanout);
        // Explicit sync: a frame fence, and the GPU waiting on merged fences.
        std.debug.print("{s}: sync files {}, frame fence {d}\n", .{ path, renderer.sync_files, renderer.last_fence });
        if (renderer.sync_files) {
            try std.testing.expect(renderer.last_fence >= 0);
            for (0..2) |_| {
                const duplicate = linux.fcntl(renderer.last_fence, linux.F.DUPFD_CLOEXEC, 0);
                try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(duplicate));
                try std.testing.expect(renderer.waitFence(@intCast(duplicate)));
            }
        }
        try std.testing.expectEqual(@as(u32, 256), scanout.width);
        try std.testing.expect(scanout.fd >= 0 and scanout.plane_count > 0);
        // The next frame goes into another buffer, one frame old.
        try std.testing.expectEqual(@as(u32, 0), renderer.bufferAge(target));
        const formats = try renderer.dmabufFormats(allocator);
        defer allocator.free(formats);
        std.debug.print("{s}: {s}, layout {x} in {d} planes, {d} client formats\n", .{ path, renderer.name(), scanout.modifier, scanout.plane_count, formats.len });
        try std.testing.expect(formats.len > 0);
        tested += 1;
    }
    if (tested == 0) return error.SkipZigTest;
}

test "integration: displays take the scanout buffers Vulkan allocates" {
    if (!@import("options").integration_tests) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tested: usize = 0;
    var name_buffer: [32]u8 = undefined;
    for (0..8) |minor| {
        const path = std.fmt.bufPrintSentinel(&name_buffer, "/dev/dri/card{d}", .{minor}, 0) catch unreachable;
        const device = std.Io.Dir.cwd().openFile(std.testing.io, path, .{ .mode = .read_write }) catch continue;
        defer device.close(std.testing.io);
        const fd = device.handle;
        const renderer = Renderer.init(allocator, fd) catch |err| {
            std.debug.print("{s}: no renderer ({s})\n", .{ path, @errorName(err) });
            continue;
        };
        defer renderer.deinit();
        // Linear buffers, then each Intel layout where the GPU draws it.
        const layouts = [_]?u64{ null, 0x0100000000000010, 0x0100000000000011, 0x0100000000000009, 0x0100000000000001 };
        for (layouts) |layout| {
            const modifiers: []const u64 = if (layout) |*modifier| modifier[0..1] else &.{};
            const target = try renderer.createTarget(256, 128, modifiers, false);
            defer target.destroy();
            try std.testing.expect(renderer.begin(target, 0xff336699, null, 0));
            const scanout = renderer.finish(target) orelse return error.NoBuffer;
            defer target.discard(scanout);
            if (layout != null and !target.explicit) continue;
            // Registering it is what the display checks layouts and sizes at.
            var framebuffer = kms.dmabufFramebuffer(fd, true, scanout.shared()) orelse {
                std.debug.print("{s}: {s}: the display rejected layout {x}\n", .{ path, renderer.name(), scanout.modifier });
                return error.Rejected;
            };
            _ = linux.ioctl(fd, kms.ioctl.remove_fb, @intFromPtr(&framebuffer));
            std.debug.print("{s}: {s} buffers in layout {x} become framebuffers\n", .{ path, renderer.name(), scanout.modifier });
        }
        tested += 1;
    }
    if (tested == 0) return error.SkipZigTest;
}
