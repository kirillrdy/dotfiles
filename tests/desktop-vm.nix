{ pkgs }:
let
  desktop = import ../desktop-zig.nix { inherit pkgs; };
  # The checks marked `integration:` beside the code they cover.
  integrationTests = desktop.overrideAttrs {
    pname = "desktop-tests";
    buildPhase = ''
      cp -r ${desktop.zigGlobalCache} "$TMPDIR/zig-cache"
      chmod -R u+w "$TMPDIR/zig-cache"
      export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
      NIX_LDFLAGS= zig build test-binary -Dintegration-tests=true --prefix "$out" --release=safe
    '';
    doCheck = false;
    installPhase = "true";
  };
  # An application asking the desktop portal for things, as a browser would.
  portalClient =
    pkgs.writers.writePython3Bin "portal-client"
      {
        libraries = [ pkgs.python3Packages.pygobject3 ];
        flakeIgnore = [ "E" ];
        makeWrapperArgs = [
          "--prefix"
          "GI_TYPELIB_PATH"
          ":"
          "${pkgs.lib.getLib pkgs.glib}/lib/girepository-1.0"
          "--prefix"
          "PATH"
          ":"
          "${pkgs.lib.makeBinPath [ pkgs.gst_all_1.gstreamer ]}"
          "--prefix"
          "GST_PLUGIN_SYSTEM_PATH_1_0"
          ":"
          (pkgs.lib.makeSearchPathOutput "lib" "lib/gstreamer-1.0" (
            with pkgs.gst_all_1;
            [
              gstreamer
              gst-plugins-base
              gst-plugins-good
              pkgs.pipewire
            ]
          ))
        ];
      }
      (builtins.readFile ./portal-client.py);
  reader = pkgs.writeText "reader.desktop" ''
    [Desktop Entry]
    Type=Application
    Name=Reader
    Exec=cp %f /tmp/read
    MimeType=text/plain;
  '';
in
pkgs.testers.runNixOSTest {
  name = "desktop";
  node.pkgsReadOnly = false;

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    {
      imports = [ ../desktop.nix ];
      virtualisation = {
        memorySize = 2048;
        cores = 2;
        resolution = {
          x = 1280;
          y = 800;
        };
        # The tablet gives the test an absolute mouse.
        qemu.options = [ "-vga none -device virtio-gpu-pci -device virtio-tablet-pci" ];
      };
      users.users.alice = {
        isNormalUser = true;
        uid = 1000;
        password = "vm-password";
        extraGroups = [
          "wheel"
          "video"
        ];
      };
      environment.systemPackages = with pkgs; [
        foot
        integrationTests
        libnotify
        libsecret
        mesa-demos
        portalClient
        pulseaudio
        wayland-utils
        wlr-randr
      ];
      fonts.packages = [ pkgs.dejavu_fonts ];
      # A virtual ALSA card for the audio session to open.
      boot.kernelModules = [
        "snd-dummy"
        "mac80211_hwsim"
      ];
      # Screenshots leave out the cursor plane; draw the cursor into frames.
      environment.sessionVariables.DESKTOP_CURSOR = "software";

      # One simulated radio is the machine's own Wi-Fi card, the other an access
      # point in its own network namespace, out of iwd's sight.
      systemd.services.test-access-point = {
        path = with pkgs; [
          dnsmasq
          hostapd
          iproute2
          iw
        ];
        before = [ "iwd.service" ];
        after = [ "systemd-modules-load.service" ];
        requiredBy = [ "iwd.service" ];
        serviceConfig.Type = "forking";
        script = ''
          card=$(basename /sys/class/ieee80211/phy1/device/net/*)
          ip netns add ap
          iw phy phy1 set netns name ap
          ip -n ap addr add 10.9.0.1/24 dev "$card"
          ip netns exec ap hostapd -B -i "$card" ${pkgs.writeText "hostapd.conf" ''
            ssid=Test Wi-Fi
            hw_mode=g
            channel=1
            wpa=2
            wpa_key_mgmt=WPA-PSK
            rsn_pairwise=CCMP
            wpa_passphrase=wifi-password
          ''}
          ip netns exec ap dnsmasq --conf-file=/dev/null --interface="$card" --port=0 --dhcp-leasefile=/run/test-access-point.leases --dhcp-range=10.9.0.10,10.9.0.50
        '';
      };

      # Mount controlled readings at the real kernel path inside the VM.
      # The production reader and its systemd sandbox remain unchanged.
      systemd.services.test-power-supply = {
        path = [ pkgs.util-linux ];
        before = [ "desktop-display-manager.service" ];
        requiredBy = [ "desktop-display-manager.service" ];
        serviceConfig.Type = "oneshot";
        serviceConfig.RemainAfterExit = true;
        script = ''
          mkdir -p /run/test-power/BAT0 /run/test-power/AC
          echo Battery > /run/test-power/BAT0/type
          echo System > /run/test-power/BAT0/scope
          echo 1 > /run/test-power/BAT0/present
          echo Full > /run/test-power/BAT0/status
          echo 99880000 > /run/test-power/BAT0/energy_now
          echo 100000000 > /run/test-power/BAT0/energy_full
          echo 0 > /run/test-power/BAT0/power_now
          echo Mains > /run/test-power/AC/type
          echo 1 > /run/test-power/AC/online
          mount --bind /run/test-power /sys/class/power_supply
        '';
      };
    };

  testScript = ''
    import shlex
    from datetime import timedelta

    def user(command):
        return "su - alice -c " + shlex.quote(
            "env XDG_RUNTIME_DIR=/run/user/1000 "
            "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus "
            "WAYLAND_DISPLAY=wayland-0 " + command
        )

    def window(title, state):
        # The shell logs its own windows as a person sees them come and go.
        return (
            "journalctl --no-pager -o cat _SYSTEMD_USER_UNIT=desktop-zig.service"
            f" | grep -F '“{title}”' | tail -n 1 | grep -qF 'window: {state}'"
        )

    def settings(state):
        return window("Settings", state)

    def journal(text):
        return "journalctl --no-pager -b | grep -F " + shlex.quote(text)

    def background(name, command):
        """Runs an application in the session, its output in /tmp/name."""
        machine.succeed(user(
            f"systemd-run --user --quiet --unit={name} -E WAYLAND_DISPLAY=wayland-0"
            f" -p StandardOutput=truncate:/tmp/{name} {command}"
        ))

    def printed(name, text):
        machine.wait_until_succeeds(f"grep -F {shlex.quote(text)} /tmp/{name}", timeout=timedelta(seconds=30))

    def pause(seconds):
        machine.sleep(timedelta(seconds=seconds))

    def mouse(*events):
        assert machine.qmp_client
        machine.qmp_client.send("input-send-event", {"events": list(events)})  # type: ignore
        pause(0.1)

    def move(x, y):
        mouse(
            {"type": "abs", "data": {"axis": "x", "value": round(x * 32767 / 1280)}},
            {"type": "abs", "data": {"axis": "y", "value": round(y * 32767 / 800)}},
        )

    def button(down):
        mouse({"type": "btn", "data": {"button": "left", "down": down}})

    def click(x, y):
        move(x, y)
        button(True)
        button(False)
        machine.sleep(1)

    def launch_terminal():
        machine.send_key("meta_l")
        machine.sleep(1)
        machine.send_chars("foot", delay=timedelta(milliseconds=50))
        machine.sleep(1)
        machine.send_key("ret")
        machine.sleep(2)

    def typed(command, expected):
        """Types a command that writes ~/typed into whichever window has the focus."""
        machine.succeed("rm -f /home/alice/typed")
        machine.send_chars(command + " > ~/typed\n")
        machine.wait_until_succeeds(f"grep -x {shlex.quote(expected)} /home/alice/typed", timeout=timedelta(seconds=10))

    def log_in():
        machine.send_key("ret")
        machine.sleep(1)
        machine.send_chars("vm-password\n")
        machine.wait_until_succeeds(user("desktop-zig ping"), timeout=timedelta(seconds=60))

    machine.start()
    machine.wait_for_unit("desktop-display-manager.service")
    machine.wait_until_succeeds(
        "journalctl --no-pager | grep -F 'greeter: keyboard focus ready'",
        timeout=timedelta(seconds=60),
    )

    with subtest("GDM-like greeter authenticates and starts desktop-zig.service"):
        machine.screenshot("desktop-greeter-users")
        # Select pre-highlighted Alice user and open password prompt.
        machine.send_key("ret")
        machine.sleep(1)
        machine.screenshot("desktop-greeter-password")
        machine.send_chars("wrong-password\n")
        machine.wait_until_succeeds(
            "journalctl --no-pager | grep -F 'auth: authentication failure for alice'",
            timeout=timedelta(seconds=60),
        )
        machine.sleep(4)
        machine.send_chars("vm-password\n")
        machine.wait_for_file("/run/user/1000/wayland-0")
        machine.wait_until_succeeds(user("desktop-zig ping"))
        machine.wait_until_succeeds(user("systemctl --user is-active desktop-zig.service"))
        machine.wait_until_succeeds("journalctl --no-pager _SYSTEMD_USER_UNIT=desktop-zig.service | grep -q .")

    with subtest("production services and D-Bus activation"):
        for service in ("desktop-zig.service", "graphical-session.target", "desktop-secrets.service"):
            machine.wait_until_succeeds(user("systemctl --user is-active " + service))
        machine.succeed(user("busctl --user introspect org.freedesktop.Notifications /org/freedesktop/Notifications"))
        machine.succeed(user("busctl --user introspect org.freedesktop.portal.Desktop /org/freedesktop/portal/desktop"))
        machine.succeed(user("busctl --user introspect org.freedesktop.secrets /org/freedesktop/secrets"))
        # The shell hands its display to the user manager before graphical-session.target starts.
        machine.succeed(user("systemctl --user show-environment | grep -x WAYLAND_DISPLAY=wayland-0"))

    with subtest("the audio session opens ALSA cards, picks the default sink and links streams"):
        machine.wait_until_succeeds(user("systemctl --user is-active desktop-audio-session.service"))
        machine.wait_until_succeeds(user("pw-dump | grep -F '\"node.name\": \"alsa_output.platform-snd_dummy'"), timeout=30)
        machine.wait_until_succeeds(user("pw-metadata 0 default.audio.sink | grep -F alsa_output.platform-snd_dummy"))
        machine.succeed(user("pw-dump | grep -F '\"media.class\": \"Audio/Device\"'"))
        machine.succeed(user("systemd-run --user --unit=test-playback pw-cat --playback --raw /dev/zero"))
        machine.wait_until_succeeds(user("pw-link -l | grep -F -e '-> alsa_output.platform-snd_dummy'"))
        machine.succeed(user("systemctl --user stop test-playback.service"))
        print(machine.succeed("journalctl --no-pager _SYSTEMD_USER_UNIT=desktop-audio-session.service"))

    with subtest("media keys change the volume of the default sink"):
        machine.succeed(user("pactl set-sink-volume @DEFAULT_SINK@ 40%"))
        machine.send_key("volumeup")
        pause(0.3)
        machine.screenshot("desktop-osd")
        machine.wait_until_succeeds(user("pactl get-sink-volume @DEFAULT_SINK@ | grep -F 45%"), timeout=timedelta(seconds=10))
        machine.send_key("audiomute")
        machine.wait_until_succeeds(user("pactl get-sink-mute @DEFAULT_SINK@ | grep yes"), timeout=timedelta(seconds=10))

    with subtest("quick settings unmute and set the volume"):
        click(1250, 15)
        machine.screenshot("desktop-quick-settings")
        click(896, 121)
        machine.wait_until_succeeds(user("pactl get-sink-mute @DEFAULT_SINK@ | grep no"), timeout=timedelta(seconds=10))
        click(1180, 121)
        machine.fail(user("pactl get-sink-volume @DEFAULT_SINK@ | grep -F 45%"))
        machine.send_key("esc")

    with subtest("notifications expand, report their action and stay in the history"):
        background("invitation", "notify-send -A yes=Accept 'Dinner is ready' 'Come to the table'")
        machine.sleep(1)
        click(837, 60)
        machine.screenshot("desktop-notification")
        click(640, 150)
        printed("invitation", "yes")
        background("parcel", "notify-send --wait Parcel 'Waiting at the door'")
        machine.sleep(1)
        click(640, 15)
        machine.screenshot("desktop-date-menu")
        # Clear closes everything in the history.
        machine.succeed(user("systemctl --user is-active parcel"))
        click(325, 422)
        machine.wait_until_fails(user("systemctl --user is-active parcel"), timeout=timedelta(seconds=10))
        machine.send_key("esc")
        machine.sleep(1)

    with subtest("a command that cannot start is reported"):
        # Super+Return runs a terminal this machine does not have.
        machine.send_key("meta_l-ret")
        machine.wait_until_succeeds(journal("Terminal: Failed to execute child process “ghostty”"), timeout=timedelta(seconds=10))
        machine.sleep(1)
        machine.screenshot("desktop-command-failed")

    with subtest("applications launch from the overview, tile and take the focus in turn"):
        launch_terminal()
        machine.send_chars("window=one\n")
        typed("stty size | cut -d' ' -f2", "213")
        machine.send_key("meta_l-left")
        pause(0.5)
        typed("stty size | cut -d' ' -f2", "106")
        background("terminal", "foot")
        machine.sleep(2)
        machine.send_chars("window=two\n")
        typed("echo $window", "two")
        machine.send_key("alt-grave_accent")
        pause(0.5)
        typed("echo $window", "one")
        # Launching an open application goes to its last used window.
        machine.succeed(user("desktop-zig settings"))
        machine.wait_until_succeeds(settings("shown"))
        machine.sleep(1)
        launch_terminal()
        typed("echo $window", "one")
        machine.send_key("alt-tab")
        pause(0.5)
        machine.send_key("alt-tab")
        pause(0.5)
        typed("echo $window", "one")
        machine.screenshot("desktop-windows")

    with subtest("Super+. picks an emoji and types it into the focused window"):
        machine.succeed("rm -f /home/alice/typed")
        machine.send_chars("echo ")
        machine.send_key("meta_l-dot")
        machine.sleep(1)
        machine.screenshot("desktop-emoji")
        machine.send_chars("heart fire")
        pause(0.5)
        machine.screenshot("desktop-emoji-search")
        machine.send_key("ret")
        machine.sleep(1)
        machine.send_chars(" > ~/typed\n")
        machine.wait_until_succeeds("grep -x '❤️‍🔥' /home/alice/typed", timeout=timedelta(seconds=10))
        # Escape, or the shortcut again, leaves the window as it was.
        machine.send_key("meta_l-dot")
        machine.sleep(1)
        machine.send_key("meta_l-dot")
        machine.sleep(1)
        machine.send_key("meta_l-dot")
        machine.sleep(1)
        machine.send_key("esc")
        pause(0.5)
        typed("echo $window", "one")

    with subtest("the mouse selects a region to save and copy"):
        machine.send_key("print")
        machine.sleep(1)
        machine.send_key("esc")
        pause(0.5)
        machine.fail("ls /home/alice/Pictures/Screenshots")
        machine.send_key("print")
        machine.sleep(1)
        move(400, 300)
        button(True)
        move(250, 260)
        move(100, 200)
        machine.screenshot("desktop-selection")
        button(False)
        machine.wait_until_succeeds("ls /home/alice/Pictures/Screenshots/*.png", timeout=timedelta(seconds=10))
        machine.sleep(1)
        size = machine.succeed("od -An -tu1 -j16 -N8 /home/alice/Pictures/Screenshots/*.png").split()
        assert size == "0 0 1 44 0 0 0 100".split(), size
        machine.succeed(user("sh -c 'wl-paste -t image/png | cmp - ~/Pictures/Screenshots/*.png'"))

    with subtest("text is copied between programs"):
        machine.succeed(user("sh -c 'echo copied text | wl-copy'"))
        machine.succeed(user("sh -c 'wl-paste | grep -x \"copied text\"'"))

    with subtest("portal screenshots need consent"):
        background("refused", "portal-client screenshot")
        machine.wait_until_succeeds(window("Share a screenshot", "shown"))
        machine.sleep(1)
        # Cancel has the focus.
        machine.send_key("ret")
        printed("refused", '{"code": 1}')
        background("granted", "portal-client screenshot")
        machine.wait_until_succeeds(window("Share a screenshot", "shown"))
        machine.sleep(1)
        machine.screenshot("desktop-portal-consent")
        machine.send_key("alt-s")
        printed("granted", "file:///run/user/1000/desktop-screenshot-")

    with subtest("the portal shares the screen over PipeWire"):
        background("screencast", "portal-client screencast /tmp/frame.png")
        machine.wait_until_succeeds(window("Share your screen", "shown"))
        machine.sleep(1)
        machine.send_key("alt-s")
        printed("screencast", '"node"')
        size = machine.succeed("od -An -tu1 -j16 -N8 /tmp/frame.png").split()
        assert size == "0 0 5 0 0 0 3 32".split(), size

    with subtest("the portal opens and saves files"):
        background("open", "portal-client open Pick")
        machine.wait_until_succeeds(window("Pick", "shown"))
        machine.sleep(1)
        machine.screenshot("desktop-file-chooser")
        machine.send_key("ctrl-l")
        machine.send_chars("/home/alice/typed\n")
        printed("open", "file:///home/alice/typed")
        background("save", "portal-client save Keep letter.txt")
        machine.wait_until_succeeds(window("Keep", "shown"))
        machine.sleep(1)
        machine.send_key("alt-s")
        printed("save", "file:///home/alice/letter.txt")

    with subtest("the portal inhibits idle and refuses sandboxed applications"):
        background("film", "portal-client inhibit")
        machine.wait_until_succeeds("systemd-inhibit --list | grep 'sleep:idle *playing a film'", timeout=timedelta(seconds=10))
        machine.succeed(journal("portal: idle inhibited"))
        machine.succeed(user("systemctl --user stop film"))
        machine.wait_until_succeeds(journal("portal: idle released"), timeout=timedelta(seconds=10))
        machine.fail("systemd-inhibit --list | grep 'playing a film'")
        read = "busctl --user call org.freedesktop.portal.Desktop /org/freedesktop/portal/desktop org.freedesktop.portal.Settings ReadOne ss org.freedesktop.appearance color-scheme"
        machine.succeed(user(read + " | grep -x 'v u 0'"))
        machine.fail(user("SNAP=/snap/app " + read))

    with subtest("files open in their default application"):
        machine.succeed(user("mkdir -p /home/alice/.local/share/applications"))
        machine.succeed("cp ${reader} /home/alice/.local/share/applications/reader.desktop")
        machine.succeed(user("sh -c 'echo dear alice > ~/letter.txt; xdg-open ~/letter.txt'"))
        machine.wait_until_succeeds("grep -x 'dear alice' /tmp/read", timeout=timedelta(seconds=10))

    with subtest("secrets are encrypted, opened by the login and lock again"):
        machine.succeed(user("sh -c 'printf hunter2 | secret-tool store --label=Mail account mail'"))
        machine.succeed(user("secret-tool lookup account mail | grep -x hunter2"))
        machine.succeed("test -s /home/alice/.local/share/desktop-secrets/secrets.json")
        machine.fail("grep -r hunter2 /home/alice/.local")
        machine.succeed(user("secret-tool lock"))
        background("lookup", "secret-tool lookup account mail")
        machine.sleep(2)
        machine.screenshot("desktop-unlock-passwords")
        machine.send_chars("wrong-password\n")
        machine.sleep(2)
        machine.fail("grep hunter2 /tmp/lookup")
        machine.send_chars("vm-password\n")
        printed("lookup", "hunter2")

    with subtest("ssh-add asks for a passphrase"):
        machine.succeed(user("ssh-keygen -q -t ed25519 -N key-passphrase -f /home/alice/key"))
        background("ssh-add", "sh -c 'SSH_AUTH_SOCK=/run/user/1000/ssh-agent SSH_ASKPASS_REQUIRE=force SSH_ASKPASS=$(command -v desktop-askpass) ssh-add /home/alice/key'")
        machine.sleep(2)
        machine.screenshot("desktop-askpass")
        machine.send_chars("key-passphrase\n")
        machine.wait_until_succeeds(user("SSH_AUTH_SOCK=/run/user/1000/ssh-agent ssh-add -l | grep ED25519"), timeout=timedelta(seconds=10))

    with subtest("settings join a Wi-Fi network"):
        machine.succeed(user("desktop-zig settings network"))
        machine.wait_until_succeeds("iwctl station wlan0 get-networks | grep 'Test Wi-Fi'", timeout=timedelta(seconds=30))
        machine.sleep(2)
        click(577, 347)
        machine.screenshot("desktop-wifi-password")
        machine.send_chars("wifi-password\n")
        machine.wait_until_succeeds("ip addr show wlan0 | grep 'inet 10.9.0.'", timeout=timedelta(seconds=60))
        machine.sleep(1)
        machine.screenshot("desktop-wifi-connected")
        machine.send_key("alt-f4")
        machine.wait_until_succeeds(settings("closed"))
        # Close both terminals.
        for _ in range(2):
            machine.send_key("alt-f4")
            pause(0.5)
        machine.wait_until_fails("pgrep foot", timeout=timedelta(seconds=10))

    with subtest("system checks of the shell's own code pass on this session"):
        print(machine.succeed(user("desktop-tests 2>&1")))

    with subtest("the session reads the battery and guards against a critical level"):
        # Icon names are unit-tested; here the production panel renders them.
        machine.succeed("test -s ${pkgs.adwaita-icon-theme}/share/icons/Adwaita/symbolic/status/battery-level-100-charged-symbolic.svg")
        machine.screenshot("desktop-charged-battery")
        machine.succeed("echo Discharging > /run/test-power/BAT0/status; echo 0 > /run/test-power/AC/online; echo 72000000 > /run/test-power/BAT0/energy_now")
        machine.sleep(1)
        machine.screenshot("desktop-discharging-battery")
        # The guard reaches logind on the system bus from the user session.
        machine.fail("journalctl -b | grep -F 'critical battery:'")

    with subtest("settings opens through the production session"):
        machine.succeed(user("desktop-zig settings"))
        machine.wait_until_succeeds(settings("shown"))
        machine.succeed(user("desktop-zig settings sound"))
        machine.wait_until_succeeds(settings("shown"))
        machine.screenshot("desktop-sound-settings")
        machine.send_key("alt-f4")
        machine.wait_until_succeeds(settings("closed"))

    with subtest("the compositor composites on the GPU"):
        machine.succeed("journalctl -b | grep -F 'compositor: rendering with Vulkan'")
        machine.fail("journalctl -b | grep -F 'compositor: no cursor'")
    with subtest("GL clients get the linux-dmabuf format table"):
        print(machine.succeed(user("wayland-info -i zwp_linux_dmabuf_v1 | head -40")))
        machine.succeed(user("wayland-info -i zwp_linux_dmabuf_v1 | grep -i 'main device'"))
        machine.succeed(user("systemd-run --user --unit=gears es2gears_wayland"))
        machine.sleep(4)
        machine.succeed(user("systemctl --user is-active gears.service"))
        machine.screenshot("desktop-gl-client")
        machine.fail("journalctl -b | grep -F 'could not import'")
        machine.succeed(user("systemctl --user stop gears.service"))
    with subtest("displays offer their modes and switch between them"):
        print(machine.succeed(user("wlr-randr")))
        machine.succeed(user("wlr-randr --output Virtual-1 --mode 1024x768"))
        machine.wait_until_succeeds("journalctl -b | grep -F 'compositor: Virtual-1 now 1024x768'")
        machine.sleep(1)
        machine.screenshot("desktop-mode-1024x768")
        machine.succeed(user("wlr-randr | grep -F '1024x768' | grep -F current"))
        machine.succeed(user("wlr-randr --output Virtual-1 --mode 1280x800"))
        machine.wait_until_succeeds("journalctl -b | grep -F 'compositor: Virtual-1 now 1280x800'")
        # Turned a quarter: the scene is portrait, drawn upright into the landscape mode.
        machine.succeed(user("wlr-randr --output Virtual-1 --transform 90"))
        machine.succeed(user("wlr-randr | grep -F 'Transform: 90'"))
        machine.sleep(1)
        machine.screenshot("desktop-transform-90")
        machine.succeed(user("wlr-randr --output Virtual-1 --transform normal"))
        machine.sleep(1)
        machine.succeed(user("wlr-randr --output Virtual-1 --scale 2"))
        machine.succeed(user("wlr-randr | grep -F 'Scale: 2'"))
        machine.sleep(1)
        machine.screenshot("desktop-scale-2")
        machine.succeed(user("wlr-randr --output Virtual-1 --scale 1"))
        # virtio-gpu cannot vary its refresh rate, so turning it on is refused.
        machine.fail(user("wlr-randr --output Virtual-1 --adaptive-sync enabled"))
        machine.succeed(user("wlr-randr | grep -F 'Adaptive Sync: disabled'"))
        machine.sleep(1)

    with subtest("overview previews draw on the GPU and the panel turns opaque again"):
        machine.succeed(user("desktop-zig settings"))
        machine.wait_until_succeeds(settings("shown"))
        machine.succeed(user("desktop-zig overview"))
        machine.sleep(2)
        machine.screenshot("desktop-overview-open")
        machine.send_key("esc")
        machine.sleep(2)
        machine.screenshot("desktop-overview-closed")
        machine.send_key("alt-f4")
        machine.wait_until_succeeds(settings("closed"))
    with subtest("the session survives switching to another VT and back"):
        machine.send_key("ctrl-alt-f2")
        machine.wait_until_succeeds("test \"$(cat /sys/class/tty/tty0/active)\" = tty2")
        machine.send_key("ctrl-alt-f1")
        machine.wait_until_succeeds("test \"$(cat /sys/class/tty/tty0/active)\" = tty1")
        machine.succeed(user("desktop-zig ping"))
        machine.sleep(1)
        machine.screenshot("desktop-after-vt-switch")
        machine.succeed(user("systemctl --user is-active desktop-zig.service"))

    with subtest("a configuration switch re-activating getty.target leaves the session running"):
        machine.succeed("systemctl start getty.target")
        machine.sleep(2)
        machine.succeed("systemctl is-active desktop-display-manager.service")
        machine.succeed(user("systemctl --user is-active desktop-zig.service"))

    with subtest("production lock authenticates against the VM's shadow password"):
        machine.send_key("meta_l-l")
        machine.wait_until_succeeds("journalctl --no-pager _SYSTEMD_USER_UNIT=desktop-zig.service | grep -F 'lock: locked'")
        # Displays turn off 10 s after the lock screen shows, and input wakes them.
        machine.wait_until_succeeds("journalctl -b | grep -F 'compositor: displays off on the lock screen'", timeout=30)
        machine.screenshot("desktop-lock-blanked")
        machine.send_key("shift")
        machine.wait_until_succeeds("journalctl -b | grep -F 'compositor: displays on'", timeout=10)
        machine.sleep(1)
        machine.screenshot("desktop-lock-woken")
        machine.send_chars("incorrect\n")
        machine.wait_until_succeeds("journalctl --no-pager _SYSTEMD_USER_UNIT=desktop-zig.service | grep -F 'auth: authentication failure for alice'")
        machine.fail("journalctl --no-pager _SYSTEMD_USER_UNIT=desktop-zig.service | grep -F 'lock: unlocked'")
        # PAM's randomized failure delay precedes the lock client's own retry delay.
        machine.sleep(5)
        # The physical keyboard still reaches clients after the VT round trip.
        machine.send_chars("vm-password\n")
        machine.wait_until_succeeds("journalctl --no-pager _SYSTEMD_USER_UNIT=desktop-zig.service | grep -F 'lock: unlocked'")
        machine.succeed(user("desktop-zig ping"))

    with subtest("the session locks before the machine sleeps"):
        # The test GPU and shared folders cannot be suspended, so the kernel only
        # freezes every process and thaws them five seconds later.
        machine.succeed("echo freezer > /sys/power/pm_test; systemctl suspend")
        machine.wait_until_succeeds(journal("PM: suspend exit"), timeout=timedelta(seconds=30))
        events = machine.succeed("journalctl --no-pager -b -o cat | grep -E 'lock: locked|PM: suspend entry'").splitlines()
        assert "lock: locked" in events[-2] and "suspend entry" in events[-1], events
        machine.send_key("shift")
        machine.sleep(1)
        machine.send_chars("vm-password\n")
        machine.wait_until_succeeds(f"test $({journal('lock: unlocked')} | wc -l) = 2", timeout=timedelta(seconds=20))
        machine.sleep(1)

    with subtest("logging out returns to the greeter"):
        click(1250, 15)
        click(1227, 75)
        click(940, 298)
        machine.screenshot("desktop-log-out")
        machine.send_key("ret")
        machine.wait_until_fails(user("systemctl --user is-active desktop-zig.service"), timeout=timedelta(seconds=30))
        machine.wait_until_succeeds(f"test $({journal('greeter: keyboard focus ready')} | wc -l) = 2", timeout=timedelta(seconds=30))
        machine.sleep(1)
        log_in()

    with subtest("stopping the display manager ends the session instead of orphaning it"):
        # Well under systemd's 90 s stop timeout, which used to expire.
        machine.succeed("timeout 30 systemctl stop desktop-display-manager.service")
        machine.wait_until_fails(user("systemctl --user is-active desktop-zig.service"), timeout=30)
        machine.wait_until_fails("loginctl list-sessions --no-legend | grep -w tty1", timeout=30)

    with subtest("a critical battery powers the machine off"):
        machine.succeed("systemctl start desktop-display-manager.service")
        machine.wait_until_succeeds(f"test $({journal('greeter: keyboard focus ready')} | wc -l) = 3", timeout=timedelta(seconds=30))
        machine.sleep(1)
        log_in()
        machine.succeed("echo 1000000 > /run/test-power/BAT0/energy_now")
        # After 20 seconds at this level.
        machine.wait_for_shutdown(timeout=timedelta(seconds=60))
  '';
}
