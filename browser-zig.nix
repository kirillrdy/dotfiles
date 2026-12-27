{ pkgs, src }:
pkgs.stdenv.mkDerivation {
  pname = "browser-zig";
  version = "0.1.0";
  inherit src;
  strictDeps = true;
  nativeBuildInputs = [
    pkgs.zig_0_17
    pkgs.copyDesktopItems
  ];
  desktopItems = [
    (pkgs.makeDesktopItem {
      name = "browser-zig";
      desktopName = "Browser";
      exec = "browser %u";
      icon = "browser-zig";
      categories = [
        "Network"
        "WebBrowser"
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
    install -Dm644 ${src}/browser-zig.svg "$out/share/icons/hicolor/scalable/apps/browser-zig.svg"
    runHook postInstall
  '';
  meta = {
    description = "Web browser written from scratch in Zig";
    homepage = "https://github.com/kirillrdy/browser-zig";
    mainProgram = "browser";
    platforms = pkgs.lib.platforms.linux;
  };
}
