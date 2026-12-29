{ pkgs, src }:
let
  inherit (pkgs.stdenv.hostPlatform) isDarwin;
  infoPlist = pkgs.writeText "Info.plist" (
    pkgs.lib.generators.toPlist { escape = true; } {
      CFBundleExecutable = "terminal";
      CFBundleIconFile = "terminal-zig";
      CFBundleIdentifier = "com.github.kirillrdy.terminal-zig";
      CFBundleName = "Terminal Zig";
      CFBundlePackageType = "APPL";
      CFBundleShortVersionString = "0.1.0";
      CFBundleVersion = "0.1.0";
      NSHighResolutionCapable = true;
    }
  );
in
pkgs.stdenv.mkDerivation {
  pname = "terminal-zig";
  version = "0.1.0";
  inherit src;
  strictDeps = true;
  nativeBuildInputs = [
    pkgs.zig_0_17
    pkgs.copyDesktopItems
  ]
  ++ pkgs.lib.optionals isDarwin [
    pkgs.librsvg
    pkgs.libicns
  ];
  desktopItems = pkgs.lib.optionals (!isDarwin) [
    (pkgs.makeDesktopItem {
      name = "terminal";
      desktopName = "Terminal";
      exec = "terminal";
      icon = "terminal-zig";
      categories = [
        "System"
        "TerminalEmulator"
      ];
    })
  ];
  dontConfigure = true;
  buildPhase = ''
    runHook preBuild
    export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-cache"
    # A baseline CPU keeps the build independent of the machine that ran it.
    zig build install --prefix "$out" -Doptimize=safe -Dcpu=baseline
    runHook postBuild
  '';
  doCheck = true;
  checkPhase = ''
    runHook preCheck
    zig build test -Doptimize=safe -Dcpu=baseline --summary all
    runHook postCheck
  '';
  installPhase = ''
    runHook preInstall
  ''
  + (
    if isDarwin then
      ''
        app="$out/Applications/Terminal Zig.app/Contents"
        mkdir -p "$app/MacOS" "$app/Resources"
        mv "$out/bin/terminal" "$app/MacOS/terminal"
        ln -s "$app/MacOS/terminal" "$out/bin/terminal"
        for size in 128 256 512; do
          rsvg-convert --width $size --height $size ${src}/terminal-zig.svg --output "icon_$size.png"
        done
        png2icns "$app/Resources/terminal-zig.icns" icon_*.png
        cp ${infoPlist} "$app/Info.plist"
      ''
    else
      ''
        install -Dm644 ${src}/terminal-zig.svg "$out/share/icons/hicolor/scalable/apps/terminal-zig.svg"
      ''
  )
  + ''
    runHook postInstall
  '';
  meta = {
    description = "Small terminal emulator written in Zig";
    homepage = "https://github.com/kirillrdy/terminal-zig";
    mainProgram = "terminal";
    platforms = pkgs.lib.platforms.linux ++ pkgs.lib.platforms.darwin;
  };
}
