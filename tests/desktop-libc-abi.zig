//! Compare the checked-in C ABIs against independently translated system headers.
const abi = @import("abi-check.zig");

test "explicit PAM declarations match the installed Linux-PAM headers" {
    abi.checkDeclarations(@import("../desktop-pam.zig"), @import("pam-reference"));
}

test "explicit SPA and PipeWire constants match the installed PipeWire headers" {
    abi.checkDeclarations(@import("../desktop-spa.zig"), @import("pipewire"));
}

test "explicit ALSA kernel ABI matches Linux sound/asound.h" {
    abi.checkDeclarations(@import("../desktop-alsa.zig").abi, @import("alsa-reference"));
}
