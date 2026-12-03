{
  lib,
  pkgs,
  config ? null,
  ...
}:
let
  cursorTheme = "Adwaita";
  cursorSize = 24;
  # Use the same default as the NixOS GNOME desktop module.
  gnomeWallpaper = pkgs.nixos-artwork.wallpapers.simple-blue.gnomeFilePath;
  shell = "${desktopZig}/bin/desktop-zig";
  gtkCursorSettings = ''
    [Settings]
    gtk-cursor-theme-name=${cursorTheme}
    gtk-cursor-theme-size=${toString cursorSize}
  '';
  desktopZig = import ./desktop-zig.nix { inherit pkgs; };

in
{
  # The shell owns org.freedesktop.portal.Desktop while it runs, so no portal
  # broker, backend or activation file is installed.
  xdg.portal.enable = lib.mkForce false;
  services.graphical-desktop.enable = true;
  services.xserver.desktopManager.runXdgAutostartIfNone = lib.mkDefault true;
  systemd.defaultUnit = "graphical.target";
  users.users.greeter = {
    isSystemUser = true;
    group = "greeter";
    home = "/var/lib/greeter";
    createHome = true;
  };
  users.groups.greeter = { };
  systemd.services.desktop-display-manager = {
    description = "Native GDM-like display manager";
    wantedBy = [ "graphical.target" ];
    # Like upstream display-manager.service: restarting it on switch would kill
    # the logged-in session. The new build is used from the next login/boot.
    restartIfChanged = false;
    conflicts = [ "getty@tty1.service" ];
    after = [
      "systemd-user-sessions.service"
      "plymouth-quit-wait.service"
      "systemd-logind.service"
      "dbus.service"
    ];
    serviceConfig = {
      ExecStart = "${shell} dm";
      Restart = "always";
      RestartSec = 1;
      TTYPath = "/dev/tty1";
      StandardInput = "tty";
      StandardOutput = "journal";
      StandardError = "journal";
      TTYReset = true;
      TTYVHangup = true;
      TTYVTDisallocate = true;
    };
  };
  # Mesa's EGL and GBM drivers, for the native compositor and GL clients.
  hardware.graphics.enable = true;
  # A switch re-activates getty.target; a getty on tty1 would conflict with and
  # stop the display manager. NixOS' display-manager module disables it the same way.
  systemd.services."autovt@tty1".enable = false;
  systemd.services."getty@tty1".enable = false;
  # systemd-logind checks polkit for active-session VT switching, sleep inhibition, and power actions.
  security.polkit.enable = true;
  networking.useDHCP = false;
  systemd.network = {
    enable = true;
    wait-online.enable = false;
    networks = {
      "10-wired" = {
        matchConfig.Type = "ether";
        networkConfig = {
          DHCP = "yes";
          MulticastDNS = true;
        };
        dhcpV4Config.RouteMetric = 100;
      };
      "20-wireless" = {
        matchConfig.Type = "wlan";
        networkConfig = {
          DHCP = "yes";
          MulticastDNS = true;
        };
        dhcpV4Config.RouteMetric = 600;
      };
    };
  };
  networking.wireless.iwd = {
    enable = true;
    settings.General.EnableNetworkConfiguration = false;
  };
  services.power-profiles-daemon.enable = false;
  systemd.tmpfiles.rules = [
    "d /var/lib/desktop-power 0775 root wheel -"
    "f /var/lib/desktop-power/profile 0664 root wheel -"
  ];
  systemd.services.desktop-power-restore = {
    description = "Restore the selected desktop power profile";
    wantedBy = [ "multi-user.target" ];
    after = [ "systemd-modules-load.service" ];
    before = [ "systemd-user-sessions.service" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStartPre = "${pkgs.writeShellScript "desktop-power-perms" ''
        for path in /sys/firmware/acpi/platform_profile /sys/devices/system/cpu/cpufreq/policy*/energy_performance_preference; do
          [ -e "$path" ] && chgrp wheel "$path" && chmod g+w "$path" || true
        done
      ''}";
      ExecStart = "${shell} power restore";
      StateDirectory = "desktop-power";
      StateDirectoryMode = "0775";
      UMask = "0002";
    };
  };
  powerManagement.resumeCommands = ''
    ${shell} power restore
  '';
  services.upower.enable = lib.mkForce false;
  # desktop-audio-session (below) is the PipeWire session manager.
  services.pipewire.wireplumber.enable = false;
  services.dbus.packages = [ desktopZig ];
  programs.ssh = {
    startAgent = true;
    enableAskPassword = true;
    askPassword = lib.getExe' desktopZig "desktop-askpass";
    extraConfig = "AddKeysToAgent yes";
  };
  fonts.packages = [ pkgs.adwaita-fonts ];
  systemd.user.services = {
    desktop-zig = {
      description = "Desktop compositor and shell";
      # The session's main service, as systemd.special describes: graphical-session.target
      # starts once the shell reports ready and stops before the compositor does.
      bindsTo = [ "graphical-session.target" ];
      before = [ "graphical-session.target" ];
      wants = [ "graphical-session-pre.target" ];
      after = [ "graphical-session-pre.target" ];
      # Only the display manager starts the compositor; a switch must not restart it.
      restartIfChanged = false;
      environment = {
        XDG_CURRENT_DESKTOP = "desktop:wlroots";
        XDG_SESSION_DESKTOP = "desktop";
        XDG_SESSION_TYPE = "wayland";
        XCURSOR_THEME = cursorTheme;
        XCURSOR_SIZE = toString cursorSize;
        # NixOS gives units a coreutils-only PATH; the compositor imports PATH into
        # the user manager, which hides every app whose Exec= is not absolute.
        PATH = lib.mkForce null;
      };
      serviceConfig = {
        Type = "notify";
        # Match the former tty1 login session: environment.variables (GIO_EXTRA_MODULES,
        # XCURSOR_PATH, GTK_PATH, ...) and the full user PATH only come from /etc/profile.
        ExecStart = "${pkgs.writeShellScript "desktop-zig-session" ''
          . /etc/profile
          # Drop any stale display variables inherited from the user manager.
          unset WAYLAND_DISPLAY DISPLAY
          exec ${shell} session ${gnomeWallpaper}
        ''}";
        Slice = "session.slice";
        Restart = "no";
      };
    };
    desktop-secrets = {
      description = "Native desktop Secret Service";
      wantedBy = [ "default.target" ];
      partOf = [ "graphical-session.target" ];
      serviceConfig = {
        Type = "dbus";
        BusName = "org.freedesktop.secrets";
        ExecStart = "${shell} secrets";
        Restart = "on-failure";
        UMask = "0077";
        NoNewPrivileges = true;
        RestrictAddressFamilies = [ "AF_UNIX" ];
        LimitCORE = 0;
        Environment = "WAYLAND_DISPLAY=wayland-0";
      };
    };
    # Replaces WirePlumber: opens the sound cards, owns the default devices
    # and links streams. pipewire-pulse wants it under this alias.
    desktop-audio-session = {
      description = "Desktop audio session manager";
      after = [ "pipewire.service" ];
      bindsTo = [ "pipewire.service" ];
      wantedBy = [ "pipewire.service" ];
      aliases = [ "pipewire-session-manager.service" ];
      serviceConfig = {
        ExecStart = "${shell} audio-session";
        Restart = "on-failure";
        Slice = "session.slice";
        NoNewPrivileges = true;
        LockPersonality = true;
        MemoryDenyWriteExecute = true;
        SystemCallArchitectures = "native";
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_NETLINK"
        ];
      };
    };

  };

  environment.systemPackages = with pkgs; [
    adwaita-icon-theme
    desktopZig
  ];

  environment.etc = {
    # Physical keyboards on the native compositor use the system's XKB layout,
    # compiled here so the compositor needs no XKB compiler at runtime.
    "xdg/desktop-keymap.xkb".source =
      let
        xkb =
          if config != null then
            config.services.xserver.xkb
          else
            {
              layout = "us";
              variant = "";
              options = "";
              model = "";
            };
        flag = name: value: lib.optionalString (value != "") "--${name} ${lib.escapeShellArg value}";
      in
      pkgs.runCommand "desktop-keymap.xkb" { nativeBuildInputs = [ pkgs.libxkbcommon ]; } ''
        xkbcli compile-keymap ${flag "model" xkb.model} ${flag "layout" xkb.layout} ${flag "variant" xkb.variant} ${flag "options" xkb.options} > $out
      '';
    # Keep GTK clients and compositor-rendered Wayland cursors consistent.
    "xdg/gtk-3.0/settings.ini".text = gtkCursorSettings;
    "xdg/gtk-4.0/settings.ini".text = gtkCursorSettings;
    "xdg/desktop-panel/config.json".text = builtins.toJSON {
      height = 32;
      left = [
        {
          kind = "activities";
        }
        {
          source = "codex";
        }
        {
          source = "claude";
        }
        {
          source = "antigravity";
        }
      ];
      center = [
        {
          kind = "clock";
        }
      ];
      right = [
        {
          kind = "monitors";
          source = "monitors";
        }
        {
          source = "disk";
        }
        {
          source = "status";
        }
      ];
    };
  };
}
