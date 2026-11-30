{
  pkgs,
  lib,
  hostName,
  enableNvidia ? false,
  enableLightDesktop ? false,
  ...
}:
{
  imports = [
    ./common.nix
    ./desktop.nix
  ];
  #boot.kernelPackages = pkgs.linuxPackages_7_2;
  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];
  boot.loader.efi.canTouchEfiVariables = true;
  boot.loader.systemd-boot.enable = true;
  fileSystems."/" = {
    device = "zroot/root";
    fsType = "zfs";
  };
  fileSystems."/boot" = {
    device = "/dev/nvme0n1p3";
    fsType = "vfat";
  };
  hardware.nvidia.open = true;
  hardware.cpu.intel.updateMicrocode = true;
  # The SoundWire speaker amp's mute control is not bound to the speaker mute
  # LED by the kernel or UCM (UCM's sysw runs unprivileged in WirePlumber), so
  # the F4 LED never lights. Bind the amp DAC switch, which PipeWire toggles on mute.
  boot.kernelModules = [ "snd_ctl_led" ];
  services.udev.extraRules = ''
    ACTION=="add", SUBSYSTEM=="sound", KERNEL=="controlC*", ATTRS{id}=="sofsoundwire", RUN+="${pkgs.writeShellScript "speaker-mute-led" ''
      echo "name='rt1318-1 DAC Switch'" > "/sys/class/sound/ctl-led/speaker/card$1/attach" || true
    ''} %n"
  '';
  i18n.defaultLocale = "en_AU.UTF-8";
  networking.firewall.enable = false;
  networking.hostId = "00000000";
  networking.networkmanager.plugins = lib.mkForce [ ];
  # No machine has a cellular modem.
  networking.modemmanager.enable = false;
  networking.networkmanager.package = pkgs.networkmanager.overrideAttrs (old: {
    mesonFlags = map (
      flag: if flag == "-Dmodem_manager=true" then "-Dmodem_manager=false" else flag
    ) old.mesonFlags;
    buildInputs = lib.remove pkgs.modemmanager old.buildInputs;
    disallowedRequisites = [ pkgs.modemmanager ];
  });
  networking.hostName = hostName;
  nix.settings = {
    allow-import-from-derivation = false;
    trusted-public-keys = [
      "silverpond:DvvEdyKZvc86cR1o/a+iJxnb7JxMCBzvSTjjEQIY8+g="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
    ];
  };
  services.desktopManager.gnome.enable = !enableLightDesktop;
  environment.gnome.excludePackages = lib.mkIf (!enableLightDesktop) (
    with pkgs;
    [
      epiphany
      gnome-tour
      gnome-user-docs
      yelp
    ]
  );
  services.displayManager.gdm.enable = !enableLightDesktop;
  services.displayManager.gdm.autoSuspend = lib.mkIf (!enableLightDesktop) false;
  # The light desktop serves these through its settings portal instead.
  programs.dconf.profiles.user.databases = lib.mkIf (!enableLightDesktop) [
    {
      settings = {
        "org/gnome/desktop/interface" = {
          gtk-enable-primary-paste = true;
        };
      };
    }
  ];
  hardware.enableRedistributableFirmware = true;
  hardware.firmwareCompression = "xz";
  hardware.bluetooth.enable = false;
  programs.bash.interactiveShellInit = ''
    # tss            -> toggle to the other logged-in tailscale account
    # tss <name|id>  -> switch to a specific account
    tss() {
      if [ -n "$1" ]; then
        tailscale switch "$1"
        return
      fi
      local target
      target=$(tailscale switch --list | awk 'NR>1 && $NF !~ /\*$/ {print $1; exit}')
      if [ -z "$target" ]; then
        echo "tss: no other tailscale account to switch to" >&2
        tailscale switch --list >&2
        return 1
      fi
      tailscale switch "$target"
    }
  '';
  services.avahi.enable = true;
  services.avahi.nssmdns4 = true;
  services.avahi.settings.publish = {
    disable-publishing = false;
    publish-addresses = true;
  };
  services.gnome.tinysparql.enable = false;
  services.gnome.localsearch.enable = false;
  services.orca.enable = false;
  services.speechd.enable = false;
  services.openssh.enable = true;
  services.tailscale.enable = true;
  services.xserver.videoDrivers = lib.optional enableNvidia "nvidia";
  services.xserver.xkb.options = "caps:none";
  swapDevices = [ { device = "/dev/nvme0n1p2"; } ];
  zramSwap.enable = true;
  system.stateVersion = "29.11"; # I come from the future
  time.timeZone = "Australia/Melbourne";
  users.users.kirillvr = {
    isNormalUser = true;
    initialPassword = "password";
    extraGroups = [
      "wheel"
      "networkmanager"
    ];
  };
  system.activationScripts.ghosttyConfig = ''
    install -d -o kirillvr -g users /home/kirillvr/.config/ghostty
    install -m 644 -o kirillvr -g users ${pkgs.writeText "config.ghostty" ''
      gtk-titlebar-style = tabs
    ''} /home/kirillvr/.config/ghostty/config.ghostty
  '';
  # Work around NVIDIA EGL/GskGLRenderer tab-title text color flips in Ghostty.
  systemd.user.services."app-com.mitchellh.ghostty" = lib.mkIf enableNvidia {
    overrideStrategy = "asDropin";
    environment = {
      GSK_DEBUG = "full-redraw";
      __GL_THREADED_OPTIMIZATIONS = "0";
      PATH = lib.mkForce null;
    };
  };
  hardware.nvidia-container-toolkit.enable = enableNvidia;
  hardware.graphics.extraPackages = lib.optional (!enableNvidia) pkgs.intel-compute-runtime;
  environment.systemPackages =
    (with pkgs; [
      (if enableNvidia then btop-cuda else btop)
      nvtop
      file
      firefox-bin
      ghostty
      slack
      wl-clipboard
    ])
    ++ lib.optionals (!enableLightDesktop) (
      with pkgs;
      [
        gnomeExtensions.battery-time
        gnomeExtensions.codex-usage
        gnomeExtensions.freon
        gnomeExtensions.maximize-new-windows
        gnomeExtensions.executor
        gnomeExtensions.system-monitor-next
      ]
    );
}
