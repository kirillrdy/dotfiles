{
  description = "my computers in flakes";
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs";
    darwin.url = "github:nix-darwin/nix-darwin";
    darwin.inputs.nixpkgs.follows = "nixpkgs";
    desktop-zig = {
      url = "github:kirillrdy/desktop-zig";
      flake = false;
    };
    browser-zig = {
      url = "github:kirillrdy/browser-zig";
      flake = false;
    };
    editor-zig = {
      url = "github:kirillrdy/editor-zig";
      flake = false;
    };
    terminal-zig = {
      url = "github:kirillrdy/terminal-zig";
      flake = false;
    };
  };
  outputs =
    {
      nixpkgs,
      darwin,
      desktop-zig,
      browser-zig,
      editor-zig,
      terminal-zig,
      ...
    }:
    let
      inherit (nixpkgs) lib;
      pkgs = nixpkgs.legacyPackages.x86_64-linux;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      mkSystem =
        hostName:
        {
          enableNvidia ? false,
        }:
        lib.nixosSystem {
          system = "x86_64-linux";
          specialArgs = {
            inherit
              hostName
              enableNvidia
              desktop-zig
              browser-zig
              editor-zig
              terminal-zig
              ;
          };
          modules = [ ./nixos.nix ];
        };
    in
    {
      packages = lib.genAttrs systems (
        system:
        lib.optionalAttrs (system == "x86_64-linux") {
          default = import "${desktop-zig}/desktop-zig.nix" { inherit pkgs; };
          browser-zig = import ./browser-zig.nix {
            inherit pkgs;
            src = browser-zig;
          };
          editor-zig = import ./editor-zig.nix {
            inherit pkgs;
            src = editor-zig;
          };
          terminal-zig = import ./terminal-zig.nix {
            inherit pkgs;
            src = terminal-zig;
          };
          update = pkgs.writeShellApplication {
            name = "update";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.git
              pkgs.nix
              pkgs.nvd
            ];
            text = ''
              if [[ $# -gt 2 ]]; then
                echo "Usage: nix run .#update -- [hostname [baseline-system-path]]" >&2
                exit 1
              fi

              host=''${1:-$(uname -n)}
              baseline=$(readlink -e "''${2:-/run/current-system}")
              cd "$(git rev-parse --show-toplevel)"

              if [[ -n $(git status --porcelain --untracked-files=no) ]]; then
                echo "Commit or stash existing changes before updating." >&2
                exit 1
              fi

              work_dir=$(mktemp -d)
              trap 'rm -rf "$work_dir"' EXIT

              nix flake update
              nix build ".#nixosConfigurations.\"''${host}\".config.system.build.toplevel" \
                --out-link "$work_dir/result"
              nvd diff "$baseline" "$(readlink -e "$work_dir/result")" | tee "$work_dir/diff"

              if git diff --quiet -- flake.lock; then
                echo "Flake inputs are already up to date; no commit needed."
                exit 0
              fi

              git add -- flake.lock
              git commit -m "flake.lock: update inputs" -m "$(cat "$work_dir/diff")" --only -- flake.lock
            '';
          };
        }
      );

      darwinConfigurations."shirahama" = darwin.lib.darwinSystem {
        specialArgs = {
          inherit desktop-zig editor-zig terminal-zig;
        };
        modules = [
          ./darwin.nix
          "${nixpkgs}/nixos/modules/programs/git.nix"
        ];
      };

      devShells = lib.genAttrs [ "x86_64-linux" "aarch64-darwin" ] (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          desktop = import "${desktop-zig}/desktop-zig.nix" { inherit pkgs; };
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.zig_0_17
              pkgs.pkg-config
              pkgs.libxkbcommon
              pkgs.glslang
            ]
            ++ lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.vulkan-loader ];
            inherit (desktop)
              WAYLAND_PROTOCOLS_DIR
              WLR_PROTOCOLS_DIR
              WAYLAND_XML
              XKB_KEYSYMS_HEADER
              VULKAN_INCLUDE_DIR
              DESKTOP_RUNTIME_SOUND_FILE
              DESKTOP_RUNTIME_XLOCALE_DIR
              DESKTOP_RUNTIME_EMOJI_FONT
              DESKTOP_RUNTIME_FONT_DIR
              ;
            # Development builds install into the checkout's zig-out.
            shellHook = ''
              export DESKTOP_RUNTIME_DATA_DIRS="${
                builtins.replaceStrings [ (builtins.placeholder "out") ] [ "$PWD/zig-out" ]
                  desktop.DESKTOP_RUNTIME_DATA_DIRS
              }"
            '';
          };
        }
      );

      checks.x86_64-linux = import "${desktop-zig}/tests" { inherit pkgs; };

      nixosConfigurations = builtins.mapAttrs mkSystem {
        # Lenovo X1 gen13, lunarlake
        hagi = { };
        # i7-13700K, raptorlake
        tsutenkaku = {
          enableNvidia = true;
        };
        # legacy, osaka: Lenovo X1 gen9, alderlake
        # legacy, yao: T460s
      };
    };
}
