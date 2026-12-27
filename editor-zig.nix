{ pkgs, src }:
pkgs.stdenv.mkDerivation {
  pname = "editor-zig";
  version = "0.1.0";
  inherit src;
  strictDeps = true;
  nativeBuildInputs = [
    pkgs.zig_0_17
    pkgs.copyDesktopItems
  ];
  desktopItems = [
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
    install -Dm644 ${src}/editor-zig.svg "$out/share/icons/hicolor/scalable/apps/editor-zig.svg"
    runHook postInstall
  '';
  meta = {
    description = "Small vim-like text editor written in Zig";
    homepage = "https://github.com/kirillrdy/editor-zig";
    mainProgram = "editor";
    platforms = pkgs.lib.platforms.linux;
  };
}
