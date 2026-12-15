//! The desktop's fonts: Adwaita Sans for everything and Adwaita Mono for
//! `monospace`, read from the adwaita-fonts directory that the build compiles
//! in (DESKTOP_RUNTIME_FONT_DIR). Adwaita Sans is one variable-weight file
//! upright and one italic; Adwaita Mono has static regular, bold and italic
//! files. Each request falls back to the other family for glyphs it lacks, then
//! to Noto Color Emoji (DESKTOP_RUNTIME_EMOJI_FONT).
const std = @import("std");

pub const directory: []const u8 = @import("options").FONT_DIR orelse "/usr/share/fonts/Adwaita";

pub const emoji_file: []const u8 = @import("options").EMOJI_FONT orelse "/usr/share/fonts/noto/NotoColorEmoji.ttf";

/// The fonts, named by their file in `directory` except `emoji`, which is `emoji_file`.
pub const File = enum {
    @"AdwaitaSans-Regular.ttf",
    @"AdwaitaSans-Italic.ttf",
    @"AdwaitaMono-Regular.ttf",
    @"AdwaitaMono-Italic.ttf",
    @"AdwaitaMono-Bold.ttf",
    @"AdwaitaMono-BoldItalic.ttf",
    emoji,
};

/// Adwaita Mono or Sans in the given style, then the other as its fallback, then emoji.
pub fn select(mono: bool, bold: bool, italic: bool) [3]File {
    const sans: File = if (italic) .@"AdwaitaSans-Italic.ttf" else .@"AdwaitaSans-Regular.ttf";
    const fixed: File = if (bold)
        (if (italic) .@"AdwaitaMono-BoldItalic.ttf" else .@"AdwaitaMono-Bold.ttf")
    else if (italic) .@"AdwaitaMono-Italic.ttf" else .@"AdwaitaMono-Regular.ttf";
    return if (mono) .{ fixed, sans, .emoji } else .{ sans, fixed, .emoji };
}

/// Characters shown as emoji unless a text variation selector follows: the
/// Emoji_Presentation ones below U+1F000 and every pictograph above it.
pub fn isEmoji(c: u21) bool {
    return switch (c) {
        0x231A, 0x231B, 0x23E9...0x23EC, 0x23F0, 0x23F3, 0x25FD, 0x25FE, 0x2614, 0x2615, 0x2648...0x2653, 0x267F, 0x2693, 0x26A1, 0x26AA, 0x26AB, 0x26BD, 0x26BE, 0x26C4, 0x26C5, 0x26CE, 0x26D4, 0x26EA, 0x26F2, 0x26F3, 0x26F5, 0x26FA, 0x26FD, 0x2705, 0x270A, 0x270B, 0x2728, 0x274C, 0x274E, 0x2753...0x2755, 0x2757, 0x2795...0x2797, 0x27B0, 0x27BF, 0x2B1B, 0x2B1C, 0x2B50, 0x2B55, 0x1F000...0x1FAFF => true,
        else => false,
    };
}

/// Whether a markup font family asks for the monospace font.
pub fn isMonospace(family: []const u8) bool {
    var names = std.mem.splitScalar(u8, family, ',');
    const first = std.mem.trim(u8, names.first(), " ");
    return std.ascii.eqlIgnoreCase(first, "monospace") or std.ascii.startsWithIgnoreCase(first, "adwaita mono");
}

test "families map to Adwaita Sans or Adwaita Mono files" {
    try std.testing.expectEqual(File.@"AdwaitaSans-Regular.ttf", select(false, true, false)[0]);
    try std.testing.expectEqual(File.@"AdwaitaSans-Italic.ttf", select(false, false, true)[0]);
    try std.testing.expectEqual(File.@"AdwaitaMono-Regular.ttf", select(false, false, false)[1]);
    try std.testing.expectEqual(File.@"AdwaitaMono-Bold.ttf", select(true, true, false)[0]);
    try std.testing.expectEqual(File.@"AdwaitaSans-Regular.ttf", select(true, false, false)[1]);
    try std.testing.expect(isMonospace("Adwaita Mono") and isMonospace("monospace, Sans") and !isMonospace("Sans"));
}
