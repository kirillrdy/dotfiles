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
      version = "2.1.354";
      platforms = {
        linux-x64 = {
          binary = "claude.zst";
          checksum = "0c55b4b22dc71e21a9083c3850a413c9659d820ef7fd56dd3faaacd463317b3b";
        };
        linux-arm64 = {
          binary = "claude.zst";
          checksum = "c7b5fbd26effa3ae3de5dfd302e590cba4e4fc334869b5010550899d2440512c";
        };
        darwin-arm64 = {
          binary = "claude.zst";
          checksum = "a1b0784bb7e33f44664f9d5017838ccd266b2d63264b9087eb4b24e790a58ec0";
        };
      };
    };
  };
}
