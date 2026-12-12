//! Data that the parts of a desktop process share and load at most once, on
//! first use: the user's directories, the font catalog, the MIME database,
//! the local time zone and the icon theme. `main` creates one
//! with its allocator and `std.Io` and passes it to the components that need it.
const std = @import("std");
const paths = @import("desktop-paths.zig");
const icons = @import("desktop-icons.zig");
const fonts = @import("desktop-fonts.zig");
const mime = @import("desktop-mime.zig");
const datetime = @import("desktop-datetime.zig");

pub const Resources = struct {
    allocator: std.mem.Allocator,
    /// Page-granular memory for secrets that are locked with mlock; main
    /// passes std.heap.page_allocator.
    secret_pages: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loaded_dirs: Once(paths.Dirs) = .{},
    loaded_fonts: Once(fonts.Catalog) = .{},
    /// Null when the database could not be read.
    loaded_mime: Once(?*mime.Database) = .{},
    loaded_zone: Once(datetime.Zone) = .{},
    /// Shared by every icon lookup; like the theme data it caches, it is not
    /// guarded for concurrent use.
    icon_theme: ?icons.Resolver = null,

    pub fn init(allocator: std.mem.Allocator, secret_pages: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) Resources {
        return .{ .allocator = allocator, .secret_pages = secret_pages, .io = io, .environ = environ };
    }

    pub fn deinit(self: *Resources) void {
        if (self.icon_theme) |*theme| theme.deinit();
        if (self.loaded_fonts.loaded()) |value| value.deinit();
        if (self.loaded_zone.loaded()) |value| value.deinit();
        if (self.loaded_mime.loaded()) |value| if (value.*) |database| database.deinit();
        if (self.loaded_dirs.loaded()) |value| value.deinit();
        self.* = undefined;
    }

    /// The user's directories, read on first use.
    pub fn dirs(self: *Resources) *const paths.Dirs {
        return self.loaded_dirs.get(self, loadDirs);
    }

    fn loadDirs(self: *Resources) paths.Dirs {
        return paths.Dirs.load(self.allocator, self.io, self.environ) catch @panic("out of memory");
    }

    /// The installed fonts, scanned on first use.
    pub fn fontCatalog(self: *Resources) *const fonts.Catalog {
        return self.loaded_fonts.get(self, loadFonts);
    }

    fn loadFonts(self: *Resources) fonts.Catalog {
        return .load(self.allocator, self.io, self.environ, self.dirs());
    }

    /// The shared-mime-info database, read on first use; null if it cannot be.
    pub fn mimeDatabase(self: *Resources) ?*const mime.Database {
        return self.loaded_mime.get(self, loadMime).*;
    }

    fn loadMime(self: *Resources) ?*mime.Database {
        return mime.Database.load(self.allocator, self.io, self.environ, self.dirs()) catch null;
    }

    /// The zone libc would use for local time, loaded once like libc's and GLib's.
    pub fn localZone(self: *Resources) *const datetime.Zone {
        return self.loaded_zone.get(self, loadZone);
    }

    fn loadZone(self: *Resources) datetime.Zone {
        return .load(self.allocator, self.io, self.environ);
    }

    /// The icon theme, indexed on first use; null while it cannot be read.
    pub fn iconTheme(self: *Resources) ?*icons.Resolver {
        if (self.icon_theme == null) self.icon_theme = icons.userTheme(self.allocator, self.io, self.environ, self.dirs()) catch return null;
        return &self.icon_theme.?;
    }
};

/// A value computed once on first use, from any thread.
fn Once(comptime T: type) type {
    return struct {
        value: T = undefined,
        state: std.atomic.Value(u8) = .init(0),

        fn get(self: *@This(), resources: *Resources, comptime compute: fn (*Resources) T) *T {
            if (self.state.load(.acquire) == 2) return &self.value;
            if (self.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null) {
                self.value = compute(resources);
                self.state.store(2, .release);
                return &self.value;
            }
            while (self.state.load(.acquire) != 2) std.atomic.spinLoopHint();
            return &self.value;
        }

        fn loaded(self: *@This()) ?*T {
            return if (self.state.load(.acquire) == 2) &self.value else null;
        }
    };
}

test "directories load once and are freed with the resources" {
    var test_environment = try std.testing.environ.createMap(std.testing.allocator);
    defer test_environment.deinit();
    const environ = &test_environment;
    var resources: Resources = .init(std.testing.allocator, std.heap.page_allocator, std.testing.io, environ);
    defer resources.deinit();
    const first = resources.dirs();
    try std.testing.expect(first.home.len > 0);
    try std.testing.expectEqual(first, resources.dirs());
}
