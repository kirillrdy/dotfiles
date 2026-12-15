{ pkgs }:
# The panel's indicators as macOS menu bar items: the desktop's source and
# runtime paths, built with the `macos` step alone.
(import ./desktop-zig.nix { inherit pkgs; }).overrideAttrs (old: {
  pname = "desktop-macos";
  outputs = [ "out" ];
  meta.mainProgram = "desktop-macos";
  buildPhase = ''
    cp -r ${old.passthru.zigGlobalCache} "$TMPDIR/zig-cache"
    chmod -R u+w "$TMPDIR/zig-cache"
    export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
    NIX_LDFLAGS= zig build macos --prefix "$out" --release=safe
  '';
  # The shared views are tested by the desktop-zig check.
  doCheck = false;
  installPhase = "true";
  postFixup = ''
    find "$out" -type f -exec remove-references-to -t ${pkgs.zig_0_17} {} +
  '';
})
