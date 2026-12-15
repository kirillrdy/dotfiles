//! The desktop's fonts: Adwaita Sans for everything and Adwaita Mono for
//! `monospace`, read from the adwaita-fonts directory that the build compiles
//! in (DESKTOP_RUNTIME_FONT_DIR). Adwaita Sans is one variable-weight file
//! upright and one italic; Adwaita Mono has static regular, bold and italic
//! files. Each request falls back to the other family for glyphs it lacks.
const std = @import("std");

pub const directory: []const u8 = @import("options").FONT_DIR orelse "/usr/share/fonts/Adwaita";

pub const File = enum {
    @"AdwaitaSans-Regular.ttf",
    @"AdwaitaSans-Italic.ttf",
    @"AdwaitaMono-Regular.ttf",
    @"AdwaitaMono-Italic.ttf",
    @"AdwaitaMono-Bold.ttf",
    @"AdwaitaMono-BoldItalic.ttf",
};

/// The face for `family` at `weight` and `italic`, then its fallback.
pub fn select(family: []const u8, weight: f64, italic: bool) [2]File {
    const sans: File = if (italic) .@"AdwaitaSans-Italic.ttf" else .@"AdwaitaSans-Regular.ttf";
    const mono: File = if (weight > 550)
        (if (italic) .@"AdwaitaMono-BoldItalic.ttf" else .@"AdwaitaMono-Bold.ttf")
    else if (italic) .@"AdwaitaMono-Italic.ttf" else .@"AdwaitaMono-Regular.ttf";
    return if (isMonospace(family)) .{ mono, sans } else .{ sans, mono };
}

fn isMonospace(family: []const u8) bool {
    var names = std.mem.splitScalar(u8, family, ',');
    const first = std.mem.trim(u8, names.first(), " ");
    return std.ascii.eqlIgnoreCase(first, "monospace") or std.ascii.startsWithIgnoreCase(first, "adwaita mono");
}

test "families map to Adwaita Sans or Adwaita Mono files" {
    try std.testing.expectEqual(File.@"AdwaitaSans-Regular.ttf", select("Adwaita Sans", 700, false)[0]);
    try std.testing.expectEqual(File.@"AdwaitaSans-Italic.ttf", select("Sans", 400, true)[0]);
    try std.testing.expectEqual(File.@"AdwaitaMono-Regular.ttf", select("Adwaita Sans", 400, false)[1]);
    try std.testing.expectEqual(File.@"AdwaitaMono-Bold.ttf", select("monospace", 700, false)[0]);
    try std.testing.expectEqual(File.@"AdwaitaMono-Italic.ttf", select("Adwaita Mono", 400, true)[0]);
    try std.testing.expectEqual(File.@"AdwaitaSans-Regular.ttf", select("monospace", 400, false)[1]);
}
