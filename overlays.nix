final: prev:
{
  # Pin antigravity-cli to the latest upstream release until nixpkgs catches up.
  antigravity-cli = prev.antigravity-cli.overrideAttrs (old: rec {
    version = "1.6.6";
    src =
      let
        fetch =
          path: hash:
          prev.fetchurl {
            url = "https://storage.googleapis.com/antigravity-public/antigravity-cli/${version}-5246849309868032/${path}";
            inherit hash;
          };
      in
      {
        x86_64-linux = fetch "linux-x64/cli_linux_x64.tar.gz" "sha512-wJS8JvKOX+GAitncaDYssePTuqAt28dDHaha7naiQIh1Vss09BKBDMlThRsy5cuWZwE3ldV0sbz7tjfIn0nJag==";
        aarch64-linux = fetch "linux-arm/cli_linux_arm64.tar.gz" "sha512-ytvCCpQEPn/X0MVEG9uY+FRRcej5qk9s1oZWJ44S1qmxhTko4m4zQTO9bw7PJaqnRiLy92lg7pLzCMNC5kjpAA==";
        aarch64-darwin = fetch "darwin-arm/cli_mac_arm64.tar.gz" "sha512-ZkFxo5SXTK0/4GjMe7OziFr+Lk+vO7ZfHzwpa50tdkqYTXY8XXkgrRB+vTCkn5/lh2EiK40NW8nDgxXy62mvTA==";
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
