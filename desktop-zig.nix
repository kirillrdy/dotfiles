{ pkgs }:
let
  # Compose tables are text data, independent of the X11 client libraries.
  composeData =
    pkgs.runCommand "desktop-compose-data"
      {
        disallowedReferences = [ pkgs.libx11 ];
      }
      ''
        mkdir -p $out/share/X11
        cp -rL ${pkgs.libx11}/share/X11/locale $out/share/X11/locale
        chmod -R u+w $out/share/X11/locale
        # Several locale tables include the common UTF-8 table by absolute path.
        find $out/share/X11/locale -type f -exec sed -i \
          "s@${pkgs.libx11}/share/X11/locale@$out/share/X11/locale@g" {} +
      '';
  codexIcon = pkgs.fetchurl {
    url = "https://raw.githubusercontent.com/kevinpita/codex-usage-extension/b88a5d0b02b37e9a06b8266bd5f29fa6a5f16213/codex-icon-22.png";
    hash = "sha256-kI1mut3KtZNahi8btZNSdogSrF+Z44yXqaZ4Jxf5L+E=";
  };
  feedbackSound =
    pkgs.runCommand "desktop-volume-feedback.wav"
      {
        nativeBuildInputs = [ pkgs.sox ];
      }
      ''
        sox ${pkgs.sound-theme-freedesktop}/share/sounds/freedesktop/stereo/audio-volume-change.oga -t wav -e signed-integer -b 16 "$out"
      '';
  # Names, search keywords and pictures for the emoji picker.
  emojiData =
    pkgs.runCommand "desktop-emoji-data"
      {
        nativeBuildInputs = [
          (pkgs.python3.withPackages (python: [
            python.fonttools
            python.pillow
            python.uharfbuzz
          ]))
        ];
      }
      ''
        annotations=${pkgs.cldr-annotations}/share/unicode/cldr/common
        python3 ${./tools/emoji-data.py} \
          ${pkgs.unicode-emoji}/share/unicode/emoji/emoji-test.txt \
          ${pkgs.noto-fonts-color-emoji}/share/fonts/noto/NotoColorEmoji.ttf "$out" \
          $annotations/annotations/en.xml $annotations/annotationsDerived/en.xml
      '';
  # Pre-build Zig's compiler_rt, build_runner and maker once per toolchain.
  zigGlobalCache =
    pkgs.runCommand "zig-0.17-global-cache"
      {
        nativeBuildInputs = [ pkgs.zig_0_17 ];
      }
      ''
        mkdir -p src "$out"
        cat > src/main.zig <<'EOF'
        const std = @import("std");
        pub fn main() void {
            std.debug.print("{d}\n", .{@as(u64, 1)});
        }
        EOF
        cat > build.zig <<'EOF'
        const std = @import("std");
        pub fn build(b: *std.Build) void {
            const target = b.standardTargetOptions(.{});
            const optimize = b.standardOptimizeOption(.{});
            const exe = b.addExecutable(.{
                .name = "warmup",
                .root_module = b.createModule(.{
                    .root_source_file = b.path("src/main.zig"),
                    .target = target,
                    .optimize = optimize,
                    .link_libc = true,
                }),
            });
            b.installArtifact(exe);
        }
        EOF
        export ZIG_GLOBAL_CACHE_DIR="$out"
        zig build --prefix "$TMPDIR/out-safe" -Doptimize=ReleaseSafe
        zig build --prefix "$TMPDIR/out-debug" -Doptimize=Debug
        rm -rf "$out/tmp"
      '';
in
pkgs.stdenv.mkDerivation {
  pname = "desktop-zig";
  version = "0.1.0";
  # Keep build-tool libraries out of Zig's host linker search paths and RPATH.
  strictDeps = true;
  meta.mainProgram = "desktop-zig";
  src = ./.;
  nativeBuildInputs = [
    pkgs.zig_0_17
    pkgs.pkg-config
    # xkbcli compiles the reference keymap for the native XKB tests.
    pkgs.libxkbcommon
    pkgs.removeReferencesTo
    # glslangValidator compiles the compositor's shaders to SPIR-V.
    pkgs.glslang
  ];
  passthru = {
    inherit emojiData zigGlobalCache;
  };
  WAYLAND_PROTOCOLS_DIR = "${pkgs.wayland-protocols}/share/wayland-protocols";
  # Only protocol XML; nixpkgs lists it for Linux alone.
  WLR_PROTOCOLS_DIR = "${
    pkgs.wlr-protocols.overrideAttrs { meta.platforms = pkgs.lib.platforms.all; }
  }/share/wlr-protocols";
  WAYLAND_XML = "${pkgs.wayland-scanner}/share/wayland/wayland.xml";
  # Keysym names and characters are generated from xkbcommon's keysym header.
  XKB_KEYSYMS_HEADER = "${pkgs.libxkbcommon.dev}/include/xkbcommon/xkbcommon-keysyms.h";
  # The only C libraries linked; text, Wayland, D-Bus, PipeWire and input are native.
  # The native compositor composites with Vulkan.
  buildInputs = pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [
    pkgs.vulkan-loader
  ];
  # The Vulkan API, translated from its C header on every platform.
  VULKAN_INCLUDE_DIR = "${pkgs.vulkan-headers}/include";
  # Runtime asset paths, compiled into the executable.
  DESKTOP_RUNTIME_SOUND_FILE = "${feedbackSound}";
  DESKTOP_RUNTIME_CODEX_ICON = "${codexIcon}";
  DESKTOP_RUNTIME_XLOCALE_DIR = "${composeData}/share/X11/locale";
  # The desktop draws with Adwaita Sans and Adwaita Mono, and emoji with Noto.
  DESKTOP_RUNTIME_EMOJI_FONT = "${pkgs.noto-fonts-color-emoji}/share/fonts/noto/NotoColorEmoji.ttf";
  DESKTOP_RUNTIME_FONT_DIR = "${pkgs.adwaita-fonts}/share/fonts/Adwaita";
  # The emoji picker's list and pictures.
  DESKTOP_RUNTIME_EMOJI_DIR = "${emojiData}";
  DESKTOP_RUNTIME_DATA_DIRS = "${placeholder "out"}/share:${pkgs.adwaita-icon-theme}/share";
  buildPhase = ''
    cp -r ${zigGlobalCache} "$TMPDIR/zig-cache"
    chmod -R u+w "$TMPDIR/zig-cache"
    export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
    # pkg-config supplies the declared libraries. Zig also turns every -L in
    # NIX_LDFLAGS into an RPATH, including unused propagated dependencies.
    NIX_LDFLAGS= zig build install --prefix "$out" --release=safe
    # Executable interfaces required by SSH, xdg-open and clipboard clients.
    for name in desktop-askpass wl-copy wl-paste xdg-open; do
      ln -s desktop-zig "$out/bin/$name"
    done
  '';
  doCheck = true;
  checkPhase =
    # Headless compositors draw with Vulkan offscreen: Mesa's lavapipe needs no GPU.
    pkgs.lib.optionalString pkgs.stdenv.hostPlatform.isLinux ''
      export VK_DRIVER_FILES=${pkgs.mesa}/share/vulkan/icd.d/lvp_icd.${pkgs.stdenv.hostPlatform.parsed.cpu.name}.json
    ''
    + ''
      export XDG_CACHE_HOME="$TMPDIR/cache"
      mkdir -p "$XDG_CACHE_HOME"
      # Unit and ABI checks run without a display or a D-Bus session.
      NIX_LDFLAGS= zig build test --release=safe --summary all
    '';
  # Keep debug information without retaining the compiler through source paths.
  postFixup = ''
    find "$out" -type f -exec remove-references-to -t ${pkgs.zig_0_17} {} +
  '';
  installPhase = ''
    mkdir -p "$out/share/applications"
    cat > "$out/share/applications/org.dotfiles.Settings.desktop" <<EOF_SETTINGS
    [Desktop Entry]
    Type=Application
    Name=Settings
    Comment=Manage networks and sound
    Exec=$out/bin/desktop-zig settings
    Icon=preferences-system
    Categories=Settings;System;
    StartupWMClass=org.dotfiles.Settings
    Terminal=false
    EOF_SETTINGS
    mkdir -p "$out/share/dbus-1/services"
    cat > "$out/share/dbus-1/services/org.freedesktop.secrets.service" <<EOF_SECRETS_SERVICE
    [D-BUS Service]
    Name=org.freedesktop.secrets
    Exec=$out/bin/desktop-zig secrets
    SystemdService=desktop-secrets.service
    EOF_SECRETS_SERVICE
  '';
}
