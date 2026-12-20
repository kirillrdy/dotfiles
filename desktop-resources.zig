//! Data that the parts of a desktop process share and load at most once, on
//! first use: the user's directories, the MIME database,
//! the local time zone and the icon theme. `main` creates one
//! with its allocator and `std.Io` and passes it to the components that need it.
const std = @import("std");
const oom = @import("desktop-loop").oom;
const paths = @import("desktop-paths.zig");
const icons = @import("desktop-icons.zig");
const mime = @import("desktop-mime.zig");
const datetime = @import("desktop-datetime.zig");
const appinfo = @import("desktop-appinfo.zig");

pub const Resources = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    loaded_dirs: Once(paths.Dirs) = .{},
    loaded_mime: Once(?mime.Database) = .{},
    loaded_zone: Once(datetime.Zone) = .{},
    loaded_apps: Once([]*appinfo.App) = .{},
    icon_theme: ?icons.Resolver = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, environ: *const std.process.Environ.Map) Resources {
        return .{ .allocator = allocator, .io = io, .environ = environ };
    }

    pub fn deinit(self: *Resources) void {
        if (self.icon_theme) |*theme| theme.deinit();
        if (self.loaded_apps.loaded()) |value| appinfo.freeAll(self.allocator, value.*);
        if (self.loaded_zone.loaded()) |value| value.deinit();
        if (self.loaded_mime.loaded()) |value| if (value.*) |*database| database.deinit(self.allocator);
        if (self.loaded_dirs.loaded()) |value| value.deinit();
        self.* = undefined;
    }

    pub fn dirs(self: *Resources) *const paths.Dirs {
        return self.loaded_dirs.get(self, loadDirs);
    }

    fn loadDirs(self: *Resources) paths.Dirs {
        return paths.Dirs.load(self.allocator, self.io, self.environ) catch |err| oom(err);
    }

    pub fn mimeDatabase(self: *Resources) ?*const mime.Database {
        const database = self.loaded_mime.get(self, loadMime);
        return if (database.*) |*value| value else null;
    }

    fn loadMime(self: *Resources) ?mime.Database {
        return mime.Database.load(self.allocator, self.io, self.environ, self.dirs()) catch null;
    }

    pub fn localZone(self: *Resources) *const datetime.Zone {
        return self.loaded_zone.get(self, loadZone);
    }

    fn loadZone(self: *Resources) datetime.Zone {
        return .load(self.allocator, self.io, self.environ);
    }

    pub fn iconTheme(self: *Resources) ?*icons.Resolver {
        if (self.icon_theme == null) self.icon_theme = icons.userTheme(self.allocator, self.io, self.environ, self.dirs()) catch return null;
        return &self.icon_theme.?;
    }

    pub fn apps(self: *Resources) []*appinfo.App {
        return self.loaded_apps.get(self, loadApps).*;
    }

    fn loadApps(self: *Resources) []*appinfo.App {
        return appinfo.loadAll(self.allocator, self) catch &.{};
    }
};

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
