final: prev:
{
  # Pin antigravity-cli to the latest upstream release until nixpkgs catches up.
  antigravity-cli = prev.antigravity-cli.overrideAttrs (old: rec {
    version = "1.6.5";
    src =
      let
        fetch =
          path: hash:
          prev.fetchurl {
            url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-6454823827144704/${path}";
            inherit hash;
          };
      in
      {
        x86_64-linux = fetch "linux-x64/cli_linux_x64.tar.gz" "sha512-LL1BbtlRjPbhH7qnIih7fW4aP43q+SQdyGgSYmI3mWPATnKO0g1UzCPacMa5jxoUwopb7qOOYMnm4xMHxeF+QQ==";
        aarch64-linux = fetch "linux-arm/cli_linux_arm64.tar.gz" "sha512-108E3vZ7upNk1MlejkbpUwzPTAHAohMA4ln89+bvJTkjVTflC9yRGdYcqep1xrDSxEo2X12fqXLkj0CyZDFUyw==";
        aarch64-darwin = fetch "darwin-arm/cli_mac_arm64.tar.gz" "sha512-ubOI0i3/z8XKJ5dwtGz7bwhYjQyT1SXPD1SfCHKHWCGG2xcM79Grl/d4sob7XmsePSOKAjcF1e1PpAvqXzc9vw==";
      }
      .${prev.stdenv.hostPlatform.system};
  });

  # Pin claude-code to the latest upstream release until nixpkgs catches up.
  claude-code = prev.claude-code.override {
    manifest = {
      version = "2.1.358";
      platforms = {
        linux-x64 = {
          binary = "claude.zst";
          checksum = "b6c7bb2d1f4e027908d26d995486368c4e28b394a9f2534d3dadfbc1660b3612";
        };
        linux-arm64 = {
          binary = "claude.zst";
          checksum = "06b31a022bdd171be6f45e47456ef284a6f0219c697a7ca806373a8c97e5d3fa";
        };
        darwin-arm64 = {
          binary = "claude.zst";
          checksum = "10d701d71c8f1905ae74e59ce61f726a2a2e728f4759c0d3d8e700e15ea6d817";
        };
      };
    };
  };
}
