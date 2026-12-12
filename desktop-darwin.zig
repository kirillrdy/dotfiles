//! macOS system calls. Darwin's only stable system interface is libSystem,
//! so this binding module is where code outside Linux reaches the C library.
const std = @import("std");

/// A read-only shared mapping of `length` bytes of `fd`, or null.
pub fn mapReadOnly(fd: std.posix.fd_t, length: usize) ?[]const u8 {
    const mapping = std.c.mmap(null, length, .{ .READ = true }, .{ .TYPE = .SHARED }, fd, 0);
    if (mapping == std.c.MAP_FAILED) return null;
    return @as([*]const u8, @ptrCast(mapping))[0..length];
}

pub fn unmap(bytes: []const u8) void {
    _ = std.c.munmap(@ptrCast(@alignCast(bytes.ptr)), bytes.len);
}

pub fn getuid() std.posix.uid_t {
    return std.c.getuid();
}

/// The device and inode `path` resolves to.
pub fn identity(path: [*:0]const u8) ?u128 {
    var info: std.c.Stat = undefined;
    if (std.c.stat(path, &info) != 0) return null;
    return (@as(u128, @as(u32, @bitCast(info.dev))) << 64) | info.ino;
}

extern "c" fn host_statistics(host: std.c.mach_port_t, flavor: c_int, info: [*]c_int, count: *c_uint) c_int;
extern "c" fn host_statistics64(host: std.c.mach_port_t, flavor: c_int, info: [*]c_int, count: *c_uint) c_int;

/// mach_host_self() returns a new send right on every call; keep one.
var host_port: std.atomic.Value(std.c.mach_port_t) = .init(0);
fn host() std.c.mach_port_t {
    const port = host_port.load(.acquire);
    if (port != 0) return port;
    const fresh = std.c.mach_host_self();
    host_port.store(fresh, .release);
    return fresh;
}

/// Ticks since boot spent in user, system, idle and nice states, summed over CPUs.
pub const CpuTicks = struct { user: u64, system: u64, idle: u64, nice: u64 };
pub fn cpuTicks() ?CpuTicks {
    const HOST_CPU_LOAD_INFO = 3;
    var ticks: [4]c_uint = undefined;
    var count: c_uint = ticks.len;
    if (host_statistics(host(), HOST_CPU_LOAD_INFO, @ptrCast(&ticks), &count) != 0) return null;
    return .{ .user = ticks[0], .system = ticks[1], .idle = ticks[2], .nice = ticks[3] };
}

/// <mach/vm_statistics.h> struct vm_statistics64.
const VmStatistics64 = extern struct {
    free_count: u32,
    active_count: u32,
    inactive_count: u32,
    wire_count: u32,
    zero_fill_count: u64,
    reactivations: u64,
    pageins: u64,
    pageouts: u64,
    faults: u64,
    cow_faults: u64,
    lookups: u64,
    hits: u64,
    purges: u64,
    purgeable_count: u32,
    speculative_count: u32,
    decompressions: u64,
    compressions: u64,
    swapins: u64,
    swapouts: u64,
    compressor_page_count: u32,
    throttled_count: u32,
    external_page_count: u32,
    internal_page_count: u32,
    total_uncompressed_pages_in_compressor: u64,
};
comptime {
    std.debug.assert(@sizeOf(VmStatistics64) == 38 * 4);
}

/// Memory in bytes as Activity Monitor groups it: app memory, wired and
/// compressed pages are in use; file-backed and purgeable pages are cache.
pub const Memory = struct { total: u64, used: u64, cache: u64 };
pub fn memory() ?Memory {
    const HOST_VM_INFO64 = 4;
    var stats: VmStatistics64 = undefined;
    var count: c_uint = @sizeOf(VmStatistics64) / @sizeOf(c_int);
    if (host_statistics64(host(), HOST_VM_INFO64, @ptrCast(&stats), &count) != 0) return null;
    var total: u64 = 0;
    var length: usize = @sizeOf(u64);
    if (std.c.sysctlbyname("hw.memsize", &total, &length, null, 0) != 0) return null;
    var page: u64 = 0;
    length = @sizeOf(u64);
    if (std.c.sysctlbyname("hw.pagesize", &page, &length, null, 0) != 0) return null;
    const app = @as(u64, stats.internal_page_count) -| stats.purgeable_count;
    return .{
        .total = total,
        .used = (app + stats.wire_count + stats.compressor_page_count) * page,
        .cache = (@as(u64, stats.external_page_count) + stats.purgeable_count) * page,
    };
}

/// Bytes received and sent by Ethernet-like interfaces (Ethernet and Wi-Fi),
/// leaving out loopback and tunnels as Linux leaves out virtual devices.
pub fn networkBytes(allocator: std.mem.Allocator) ?[2]u64 {
    // <sys/socket.h> CTL_NET, PF_ROUTE and NET_RT_IFLIST2.
    var mib = [_]c_int{ 4, 17, 0, 0, 6, 0 };
    var length: usize = 0;
    if (std.c.sysctl(&mib, mib.len, null, &length, null, 0) != 0) return null;
    const buffer = allocator.alloc(u8, length) catch return null;
    defer allocator.free(buffer);
    if (std.c.sysctl(&mib, mib.len, buffer.ptr, &length, null, 0) != 0) return null;
    return parseInterfaces(buffer[0..length]);
}

/// Sums if_msghdr2 records: the 32-byte header, then a 4-byte-packed if_data64.
fn parseInterfaces(bytes: []const u8) [2]u64 {
    const RTM_IFINFO2 = 0x12;
    const IFF_LOOPBACK = 0x8;
    const IFT_ETHER = 0x6;
    var result: [2]u64 = .{ 0, 0 };
    var at: usize = 0;
    while (at + 4 <= bytes.len) {
        const size = std.mem.readInt(u16, bytes[at..][0..2], .native);
        if (size == 0 or at + size > bytes.len) break;
        defer at += size;
        if (bytes[at + 3] != RTM_IFINFO2 or size < 112) continue;
        const message = bytes[at..][0..112];
        const flags = std.mem.readInt(i32, message[8..12], .native);
        if (flags & IFF_LOOPBACK != 0 or message[32] != IFT_ETHER) continue;
        result[0] += std.mem.readInt(u64, message[96..104], .native);
        result[1] += std.mem.readInt(u64, message[104..112], .native);
    }
    return result;
}

test "interface records sum Ethernet traffic and skip loopback and tunnels" {
    var records: [3][112]u8 = @splat(@splat(0));
    for (&records, [_]u8{ 0x6, 0x6, 0x18 }, [_]i32{ 0, 0x8, 0x8 }, [_]u64{ 1000, 50, 7 }) |*record, kind, flags, bytes| {
        std.mem.writeInt(u16, record[0..2], 112, .native);
        record[3] = 0x12;
        std.mem.writeInt(i32, record[8..12], flags, .native);
        record[32] = kind;
        std.mem.writeInt(u64, record[96..104], bytes, .native);
        std.mem.writeInt(u64, record[104..112], bytes / 2, .native);
    }
    try std.testing.expectEqual([2]u64{ 1000, 500 }, parseInterfaces(std.mem.asBytes(&records)));
}

/// <sys/mount.h> struct statfs with 64-bit inodes, the arm64 and default x86_64 layout.
const Statfs = extern struct {
    bsize: u32,
    iosize: i32,
    blocks: u64,
    bfree: u64,
    bavail: u64,
    files: u64,
    ffree: u64,
    fsid: [2]i32,
    owner: u32,
    type: u32,
    flags: u32,
    fssubtype: u32,
    fstypename: [16]u8,
    mntonname: [1024]u8,
    mntfromname: [1024]u8,
    flags_ext: u32,
    reserved: [7]u32,
};
extern "c" fn statfs(path: [*:0]const u8, buf: *Statfs) c_int;

pub const Disk = struct { blocks: u64, free: u64, block_size: u64 };
/// The volume holding `path`; on macOS user data lives on /System/Volumes/Data.
pub fn disk(path: [*:0]const u8) ?Disk {
    var info: Statfs = undefined;
    if (statfs(path, &info) != 0) return null;
    return .{ .blocks = info.blocks, .free = info.bfree, .block_size = info.bsize };
}
