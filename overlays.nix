final: prev:
{
  # Pin antigravity-cli to the latest upstream release until nixpkgs catches up.
  antigravity-cli = prev.antigravity-cli.overrideAttrs (old: rec {
    version = "1.6.1";
    src =
      let
        fetch =
          path: hash:
          prev.fetchurl {
            url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-6741038971355136/${path}";
            inherit hash;
          };
      in
      {
        x86_64-linux = fetch "linux-x64/cli_linux_x64.tar.gz" "sha512-uOe0CEkkwtBZn/3fL4ZiTq5iT02vv9gd002+HnFRYwVBJ+akNUeqgJpYuslng51ywx9o8tajgTfQNXvZGoprrQ==";
        aarch64-linux = fetch "linux-arm/cli_linux_arm64.tar.gz" "sha512-0QLJv3H/yVfqMui8kovVVu6TCjsUxNVPeikqo8yDaNANM1joEhS28fC+lnsWLVFg+jxSfsKeBigQSpK5lWDkvw==";
        aarch64-darwin = fetch "darwin-arm/cli_mac_arm64.tar.gz" "sha512-bNQjpN8qU8SpvjBBKpsspNJlLJ7UwNYg6hpCFn4F2uWmzd0uMYNmGaO0TwDUMrE1+kNmiHcig8r0UQF9h+Klqw==";
      }
      .${prev.stdenv.hostPlatform.system};
  });

  # Pin claude-code to the latest upstream release until nixpkgs catches up.
  claude-code = prev.claude-code.override {
    manifest = {
      version = "2.1.352";
      platforms = {
        linux-x64 = {
          binary = "claude.zst";
          checksum = "300b913d935ff95808859086b1e9c5649cc1218ff62ec6922085f005719eb5db";
        };
        linux-arm64 = {
          binary = "claude.zst";
          checksum = "1f3b1201fc96e87f68cb2653db49673242c8b1035b24847db9e0db0354316a2b";
        };
        darwin-arm64 = {
          binary = "claude.zst";
          checksum = "04078d14d71f7b91cac2d3b219c3b0cb2cb0e43e28e720d0655a689bd1b31a70";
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
