final: prev:
{
  # Pin antigravity-cli to the latest upstream release until nixpkgs catches up.
  antigravity-cli = prev.antigravity-cli.overrideAttrs (old: rec {
    version = "1.5.23";
    src =
      let
        fetch =
          path: hash:
          prev.fetchurl {
            url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-4790387785728000/${path}";
            inherit hash;
          };
      in
      {
        x86_64-linux = fetch "linux-x64/cli_linux_x64.tar.gz" "sha512-zE458bReqBD/67BhbQ1BEgJGJCkHj8lb1wypRPbZhFxVsHwqdoEHsZRgqot83YPsaJTQUNQ+ulbc7jZBTKiDlw==";
        aarch64-linux = fetch "linux-arm/cli_linux_arm64.tar.gz" "sha512-iMriVhE/MyYKa/8hjCPmlyTwfS5ipQY3sBlbUIKr1z59IYn95Y7X7o1gFLFyDnH+q1KfmjV53cJoNMPJ7uqk4w==";
        aarch64-darwin = fetch "darwin-arm/cli_mac_arm64.tar.gz" "sha512-y5CcuPPXLSaBt/Ak+32VtY73/f+8qPdiu4OWhbPxetU3wVtGM6o/sz+9QfNBT1nhTX1jdYKpGG6BfZAc8OH/kA==";
      }
      .${prev.stdenv.hostPlatform.system};
  });
}
// prev.lib.optionalAttrs prev.stdenv.hostPlatform.isDarwin {
  stats = prev.stats.overrideAttrs (old: {
    postPatch = (old.postPatch or "") + ''
      substituteInPlace Modules/Disk/main.swift \
        --replace-fail 'case "total": replacement = DiskSize(d.size).getReadableMemory()' \
                       'case "total": replacement = String(format: "%.0f GB", DiskSize(d.size).gigabytes)' \
        --replace-fail 'case "used": replacement = DiskSize(d.size - d.free).getReadableMemory()' \
                       'case "used": replacement = String(format: self.textValue.contains("$capacity.total") ? "%.0f" : "%.0f GB", DiskSize(d.size - d.free).gigabytes)' \
        --replace-fail 'case "free": replacement = DiskSize(d.free).getReadableMemory()' \
                       'case "free": replacement = String(format: self.textValue.contains("$capacity.total") ? "%.0f" : "%.0f GB", DiskSize(d.free).gigabytes)'
    '';
  });
}
