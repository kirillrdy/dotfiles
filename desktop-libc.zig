//! C and kernel ABI declarations that the Zig standard library does not expose.
//! System headers are used as references by tests only.
const std = @import("std");

// The kernel's statfs(2) result on the desktop's 64-bit targets, which glibc
// passes through unchanged as its own struct statfs.
pub const struct_statfs = extern struct {
    f_type: c_long = 0,
    f_bsize: c_long = 0,
    f_blocks: c_ulong = 0,
    f_bfree: c_ulong = 0,
    f_bavail: c_ulong = 0,
    f_files: c_ulong = 0,
    f_ffree: c_ulong = 0,
    f_fsid: [8]u8 = @splat(0),
    f_namelen: c_long = 0,
    f_frsize: c_long = 0,
    f_flags: c_long = 0,
    f_spare: [4]c_long = @splat(0),
};

pub extern fn setenv(__name: [*c]const u8, __value: [*c]const u8, __replace: c_int) c_int;

// Used as a reference by the native timezone tests.
pub const time_t = std.c.time_t;
pub const struct_tm = extern struct {
    tm_sec: c_int = 0,
    tm_min: c_int = 0,
    tm_hour: c_int = 0,
    tm_mday: c_int = 0,
    tm_mon: c_int = 0,
    tm_year: c_int = 0,
    tm_wday: c_int = 0,
    tm_yday: c_int = 0,
    tm_isdst: c_int = 0,
    tm_gmtoff: c_long = 0,
    tm_zone: [*c]const u8 = null,
};
pub extern fn localtime_r(noalias __timer: [*c]const time_t, noalias __tp: [*c]struct_tm) [*c]struct_tm;

// Use libc's group database, including configured NSS providers.
pub extern fn initgroups(__user: [*c]const u8, __group: c_uint) c_int;

// Use libc fork for its at-fork handlers in processes that call C libraries.
pub extern fn fork() c_int;
