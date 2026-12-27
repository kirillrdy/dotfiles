{ pkgs, ... }:
{
  environment.systemPackages = with pkgs; [
    antigravity-cli
    awscli2
    claude-code
    ncdu
    gh
    jq
    nil
    nix-tree
    nix-update
    nixfmt
    nixpkgs-review
    nvd
    ripgrep
    tig
    zig
    zls
  ];

  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    trusted-users = [ "kirillvr" ];
  };
  nixpkgs.config.allowUnfree = true;
  nixpkgs.overlays = [ (import ./overlays.nix) ];

  programs.git = {
    enable = true;
    config = {
      user.name = "Kirill Radzikhovskyy";
      user.email = "kirillrdy@gmail.com";
    };
  };
}
