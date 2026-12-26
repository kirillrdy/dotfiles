{
  pkgs,
  lib,
  desktop-zig,
  ...
}:
{
  imports = [ ./common.nix ];

  environment.systemPackages = with pkgs; [
    btop
  ];

  networking.hostName = "shirahama";

  nix.settings = {
    sandbox = "relaxed";
  };

  # The panel's indicators in the menu bar, started at login.
  launchd.user.agents.desktop-macos.serviceConfig = {
    ProgramArguments = [ (lib.getExe (import "${desktop-zig}/desktop-macos.nix" { inherit pkgs; })) ];
    RunAtLoad = true;
    KeepAlive = true;
    ProcessType = "Interactive";
    StandardErrorPath = "/tmp/desktop-macos.log";
  };

  environment.variables.GIT_CONFIG_SYSTEM = "/etc/gitconfig";

  programs.bash.completion.enable = true;
  programs.bash.interactiveShellInit = ''PS1='\[\e[32m\]\u@\h:\w> \[\e[0m\]' '';
  environment.shells = [ pkgs.bash ];

  # Set system-wide settings
  system.primaryUser = "kirillvr";
  users.users.kirillvr.shell = pkgs.bash;
  security.pam.services.sudo_local.touchIdAuth = true;
  system.defaults = {
    dock.autohide = true;
    NSGlobalDomain.AppleShowAllExtensions = true;
  };

  system.activationScripts.postActivation.text = ''
    /usr/bin/pmset -c sleep 0
    /usr/bin/dscl . -create /Users/kirillvr UserShell /run/current-system/sw/bin/bash
    # Leave menu bar room for the desktop-macos indicators.
    sudo -u kirillvr /usr/bin/defaults -currentHost write com.apple.Spotlight MenuItemHidden -int 1
    install -d -o kirillvr -g staff "/Users/kirillvr/Library/Application Support/com.mitchellh.ghostty"
    install -m 644 -o kirillvr -g staff ${pkgs.writeText "config.ghostty" ''
      font-size = 16
    ''} "/Users/kirillvr/Library/Application Support/com.mitchellh.ghostty/config.ghostty"
  '';

  system.keyboard.enableKeyMapping = true;
  system.keyboard.userKeyMapping = [
    {
      HIDKeyboardModifierMappingSrc = 30064771129; # Caps Lock
      HIDKeyboardModifierMappingDst = -1; # Disable
    }
  ];

  fonts.packages = [ pkgs.nerd-fonts.jetbrains-mono ];

  # Used for backwards compatibility, please read the changelog before changing.
  # $ darwin-rebuild changelog
  system.stateVersion = 5;

  # The platform the configuration will be used on.
  nixpkgs.hostPlatform = "aarch64-darwin";
}
