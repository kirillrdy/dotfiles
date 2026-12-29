{ pkgs, src }:
let
  inherit (pkgs.stdenv.hostPlatform) isDarwin;
  infoPlist = pkgs.writeText "Info.plist" (
    pkgs.lib.generators.toPlist { escape = true; } {
      CFBundleExecutable = "editor";
      CFBundleIconFile = "editor-zig";
      CFBundleIdentifier = "com.github.kirillrdy.editor-zig";
      CFBundleName = "Editor Zig";
      CFBundlePackageType = "APPL";
      CFBundleShortVersionString = "0.1.0";
      CFBundleVersion = "0.1.0";
      NSHighResolutionCapable = true;
      # Offered in "Open With", without becoming the default.
      CFBundleDocumentTypes = [
        {
          CFBundleTypeRole = "Editor";
          LSHandlerRank = "Alternate";
          LSItemContentTypes = [
            "public.text"
            "public.data"
          ];
        }
      ];
      # Finder's PATH lacks the language servers and ripgrep.
      LSEnvironment.PATH = "/run/current-system/sw/bin:/nix/var/nix/profiles/default/bin:/usr/bin:/bin:/usr/sbin:/sbin";
    }
  );
in
pkgs.stdenv.mkDerivation {
  pname = "editor-zig";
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
      name = "editor";
      desktopName = "Editor";
      exec = "editor --gui %f";
      icon = "editor-zig";
      categories = [
        "Utility"
        "TextEditor"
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
        app="$out/Applications/Editor Zig.app/Contents"
        mkdir -p "$app/MacOS" "$app/Resources"
        mv "$out/bin/editor" "$app/MacOS/editor"
        ln -s "$app/MacOS/editor" "$out/bin/editor"
        for size in 128 256 512; do
          rsvg-convert --width $size --height $size ${src}/editor-zig.svg --output "icon_$size.png"
        done
        png2icns "$app/Resources/editor-zig.icns" icon_*.png
        cp ${infoPlist} "$app/Info.plist"
      ''
    else
      ''
        install -Dm644 ${src}/editor-zig.svg "$out/share/icons/hicolor/scalable/apps/editor-zig.svg"
      ''
  )
  + ''
    runHook postInstall
  '';
  meta = {
    description = "Small vim-like text editor written in Zig";
    homepage = "https://github.com/kirillrdy/editor-zig";
    mainProgram = "editor";
    platforms = pkgs.lib.platforms.linux ++ pkgs.lib.platforms.darwin;
  };
}
