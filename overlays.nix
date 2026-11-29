final: prev:
{
  # Pin antigravity-cli to the latest upstream release until nixpkgs catches up.
  antigravity-cli = prev.antigravity-cli.overrideAttrs (old: rec {
    version = "1.5.21";
    src =
      let
        fetch =
          path: hash:
          prev.fetchurl {
            url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-5042421164277760/${path}";
            inherit hash;
          };
      in
      {
        x86_64-linux = fetch "linux-x64/cli_linux_x64.tar.gz" "sha512-pR6DiOoreRy+My+H9P7m1y0jr0Vo+Rg/0blBC+i0KLed4uQWSMb09Q485dCQFhYJURreR8lGfDc6uEUp3jvc7w==";
        aarch64-linux = fetch "linux-arm/cli_linux_arm64.tar.gz" "sha512-bmishpmzrMSXbRa1W69XryMuPtgIMlbZOX0J/baGY3zLZ9rhObbc2Ma/nKU7732zzhXqw7rKaoskfDHNZgD6Ow==";
        aarch64-darwin = fetch "darwin-arm/cli_mac_arm64.tar.gz" "sha512-nJ5xQakJsns87sGG76sBhsPksY+TCdmvWTAmtGNg9Ud94CzZ/X59uXHzXtpuDdvGXRhI9iTNscl0FM0RaiAi7w==";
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
