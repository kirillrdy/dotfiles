final: prev:
{
  # Pin antigravity-cli to the latest upstream release until nixpkgs catches up.
  antigravity-cli = prev.antigravity-cli.overrideAttrs (old: rec {
    version = "1.5.26";
    src =
      let
        fetch =
          path: hash:
          prev.fetchurl {
            url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-4979269173116928/${path}";
            inherit hash;
          };
      in
      {
        x86_64-linux = fetch "linux-x64/cli_linux_x64.tar.gz" "sha512-HxLjMiw8gn9/Rbea6ffaikcZj2Fl7B0Ykw//JxQ93uhAHJduCvITmov5fnCtsFJlS/8Z/TUGHspFQGUYAq1Pig==";
        aarch64-linux = fetch "linux-arm/cli_linux_arm64.tar.gz" "sha512-HjYt0fZl2IA0TAC8W7ihfDy8sMBg1itUUM/K61mQIxv6njLJmMr7ufg5gsEYUDKObP1Sb1gJ7+b0VIg4x+w4Iw==";
        aarch64-darwin = fetch "darwin-arm/cli_mac_arm64.tar.gz" "sha512-4Kui86EhWqkOomhkJcsc/4TUptBW5x0FiFMkNYyWaLo2Y4AuqWzy1p/GRIYrDDdgyn3dEVdEDARq/NtjDODMXA==";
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
