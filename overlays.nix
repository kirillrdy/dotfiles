final: prev:
{
  # Pin antigravity-cli to the latest upstream release until nixpkgs catches up.
  antigravity-cli = prev.antigravity-cli.overrideAttrs (old: rec {
    version = "1.5.31";
    src =
      let
        fetch =
          path: hash:
          prev.fetchurl {
            url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-6137101020954624/${path}";
            inherit hash;
          };
      in
      {
        x86_64-linux = fetch "linux-x64/cli_linux_x64.tar.gz" "sha512-A5G0EwIpuhrAOS+eLI5pnp+JG836I+j5a3pqmWnLGEGYG+PkKJV2OeHFPMRoEIkfHbgpol7PLk1Qn0qPSLEljg==";
        aarch64-linux = fetch "linux-arm/cli_linux_arm64.tar.gz" "sha512-uIGKHBvO/Sc1/COJQcY+LMEItUYlq+CzND1KZLjM+PM6OtRCH+MFGmg8KX2A0iPaNCbWVC6osoD2U85KdCipWg==";
        aarch64-darwin = fetch "darwin-arm/cli_mac_arm64.tar.gz" "sha512-R3eM7BD10ExZR03ZplGtd4N14t92mAb8R3T9EE3+1ieUaQztod3941WWSLk4FJh29DBjPTPeTQxzjqRXmpVrjA==";
      }
      .${prev.stdenv.hostPlatform.system};
  });

  # Pin claude-code to the latest upstream release until nixpkgs catches up.
  claude-code = prev.claude-code.override {
    manifest = {
      version = "2.1.346";
      platforms = {
        linux-x64 = {
          binary = "claude.zst";
          checksum = "1f7663578db0a763a9cc295f4176fdcf9c680c019345f4925a77e35f43a3553e";
        };
        linux-arm64 = {
          binary = "claude.zst";
          checksum = "051e9b4128d7d97658950b0a9d0f86d9dafdfa202c2c2cd9442cae1dbbfa9b1a";
        };
        darwin-arm64 = {
          binary = "claude.zst";
          checksum = "c9458c623c8ed12e01f97fd75e7bacb5e401a624b7da2ede0c346e44d30541a3";
        };
      };
    };
  };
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
