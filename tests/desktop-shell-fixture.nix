{ pkgs }:
let
  config = import ../desktop.nix {
    inherit pkgs;
    lib = pkgs.lib;
  };
  panelConfig =
    pkgs.writeText "desktop-panel-config.json"
      config.environment.etc."xdg/desktop-panel/config.json".text;
in
import ./fixture.nix { inherit pkgs; } {
  name = "desktop-shell-check";
  iconTheme = true;
  nativeBuildInputs = [
    pkgs.dbus
    pkgs.glib
    pkgs.pipewire
    pkgs.wireplumber
    pkgs.wtype
  ];
  script =
    { desktop, dbusRun, ... }:
    ''
      ${dbusRun} python3 - \
        --binary ${desktop}/bin/desktop-zig \
        --windows ${desktop.tests}/bin/desktop-switcher-fixture \
        --panel-config ${panelConfig} <<'PY'
      import argparse
      import json
      import os
      from pathlib import Path
      import re
      import signal
      import shutil
      import subprocess as sp
      import tempfile
      import time
      from audio_server import AudioServer
      from session_fixture import Processes, read_png, wait_until, wait_wayland, write_wallpaper

      parser = argparse.ArgumentParser()
      parser.add_argument("--binary", required=True, type=Path)
      parser.add_argument("--windows", required=True)
      parser.add_argument("--panel-config", type=Path)
      args = parser.parse_args()
      binary = str(args.binary.resolve())
      root = Path(tempfile.mkdtemp(prefix="desktop-shell-check-", dir="/tmp"))
      print(f"Artifacts: {root}", flush=True)
      (root / "runtime").mkdir(mode=0o700)
      write_wallpaper(root / "wallpaper.png")
      (root / "panel.json").write_text(json.dumps({
          "left": [{"kind": "activities"}],
          "center": [{"kind": "clock"}],
          "right": [
              {"kind": "monitors", "source": "monitors"},
              {"source": "codex"},
              {"source": "claude"},
              {"source": "disk"},
              {"source": "status"},
          ],
      }))
      env = dict(os.environ)
      for name in ("DISPLAY", "WAYLAND_DISPLAY"):
          env.pop(name, None)
      env.update(
          XDG_RUNTIME_DIR=str(root / "runtime"),
          XDG_CONFIG_HOME=str(root / "config-home"),
          XDG_CACHE_HOME=str(root / "cache"),
          GSETTINGS_BACKEND="memory", GDK_BACKEND="wayland",
          WLR_BACKENDS="headless", WLR_HEADLESS_OUTPUTS="2",
          NO_AT_BRIDGE="1", GTK_USE_PORTAL="0",
          GIO_USE_VFS="local", WB_PANEL_DEMO="1", G_DEBUG="fatal-criticals",
          WAYLAND_DEBUG="client",
          DBUS_SYSTEM_BUS_ADDRESS="unix:path=" + str(root / "no-system-bus"),
      )
      (root / "tools").mkdir()
      for name, body in {"nmcli": "exit 0"}.items():
          tool = root / "tools" / name
          tool.write_text(f"#!{shutil.which('sh')}\n" + body + "\n")
          tool.chmod(0o755)
      env["PATH"] = str(root / "tools") + os.pathsep + env["PATH"]
      processes = Processes(root, env)
      start = processes.start
      audio = AudioServer(root, env)


      def run(command, ok=True):
          result = sp.run(command, env=env, capture_output=True, text=True, timeout=15)
          if ok:
              assert result.returncode == 0, (command, result.stderr)
          return result


      def wait_for(check, description):
          wait_until(check, description, timeout=15, interval=0.05)


      def shell_log():
          return (root / "shell.log").read_text()


      def check_shell():
          assert shell.poll() is None, shell_log()[-8000:]
          assert not re.search(r"CRITICAL|assertion|panic:|Segmentation|backend failed", shell_log()), shell_log()[-8000:]


      def owner_pid(name):
          output = run(["gdbus", "call", "--session", "--dest", "org.freedesktop.DBus",
                        "--object-path", "/org/freedesktop/DBus", "--method",
                        "org.freedesktop.DBus.GetConnectionUnixProcessID", name]).stdout
          return int(re.search(r"uint32 (\d+)", output)[1])


      def screen_row(y):
          path = root / "screen.png"
          run([binary, "screenshot", "-o", "HEADLESS-1", str(path)])
          width, _, rows = read_png(path, max_rows=y + 1)
          bpp = len(rows[y]) // width
          return [bytes(rows[y][x * bpp:x * bpp + 3]) for x in range(width)]


      def panel_opaque():
          # The panel is black, and lets the overview show through while it is open.
          row = screen_row(28)
          return row.count(b"\0\0\0") > len(row) // 2


      def overview_shown(shown):
          wait_for(lambda: panel_opaque() != shown, "overview " + ("opens" if shown else "closes"))


      def focus_events():
          events = []
          for log in (root / "First.log", root / "Second.log"):
              for line in (log.read_text() if log.exists() else "").splitlines():
                  stamp, _, name = line.partition(" ")
                  if stamp.isdigit():
                      events.append((int(stamp), name))
          return sorted(events)


      def focused():
          return (focus_events() or [(0, "")])[-1][1]


      def keys(*chord):
          run(["wtype", "-s", "50", *chord])


      def workspace_checks():
          windows = []
          for title in ("First", "Second"):
              windows.append(start([args.windows, "com.dotfiles." + title, title], title + ".log"))
              wait_for(lambda: focused() == title, title + " focused")
          try:
              # The overview selects the front window, Second; Left selects
              # First, and Shift+Page Down moves it to the next workspace.
              seen = len(focus_events())
              keys("-k", "Super_L")
              overview_shown(True)
              keys("-k", "Left", "-M", "shift", "-k", "Page_Down", "-m", "shift", "-k", "Escape")
              overview_shown(False)
              wait_for(lambda: len(focus_events()) > seen, "focus back from the overview")
              assert focused() == "Second", "the window left on the first workspace keeps the focus"
              # Page Down goes to the next workspace, where First takes the focus.
              keys("-k", "Super_L")
              overview_shown(True)
              keys("-k", "Page_Down", "-k", "Escape")
              overview_shown(False)
              wait_for(lambda: focused() == "First", "First on the second workspace")
              keys("-k", "Super_L")
              overview_shown(True)
              keys("-k", "Page_Up", "-k", "Escape")
              overview_shown(False)
              wait_for(lambda: focused() == "Second", "Second on the first workspace")
          finally:
              for window in windows:
                  window.terminate()
                  window.wait(timeout=5)


      try:
          audio.start()
          assert run([binary, "ping"], ok=False).returncode != 0, "client must not start a desktop"
          serve = [binary, "serve", str(root / "wallpaper.png"),
                   str(args.panel_config or root / "panel.json")]
          # The session: the compositor and the shell in one process.
          command = [binary, "compositor", *serve[2:]]
          shell = start(command, "shell.log")
          env["WAYLAND_DISPLAY"] = wait_wayland(root / "runtime", shell, root / "shell.log")
          wait_for(lambda: run([binary, "ping"], ok=False).returncode == 0, "shell ready")
          wait_for(lambda: shell_log().count('"desktop-panel"') >= 2, "panel on both outputs")
          wait_for(lambda: shell_log().count('"desktop-wallpaper"') >= 2, "wallpaper on both outputs")
          wait_for(lambda: '.get_idle_notification(' in shell_log(), "native idle notification")
          assert owner_pid("org.dotfiles.Desktop") == shell.pid
          wait_for(lambda: "org.freedesktop.Notifications" in run([
              "gdbus", "call", "--session", "--dest", "org.freedesktop.DBus", "--object-path",
              "/org/freedesktop/DBus", "--method", "org.freedesktop.DBus.ListNames"]).stdout,
              "notification service")
          assert owner_pid("org.freedesktop.Notifications") == shell.pid
          assert run(serve, ok=False).returncode != 0, "second serve must not create another shell"
          assert run([binary, "invalid-command"], ok=False).returncode != 0
          run([binary, "refresh", "codex"])
          run([binary, "refresh", "claude"])
          run([binary, "refresh", "status"])
          def media_ready():
              run([binary, "volume", "up"])
              return '"desktop-osd"' in shell_log()
          wait_for(media_ready, "native audio and media overlay ready")
          for kind, action in (("volume", "up"), ("volume", "mute"),
                               ("microphone", "mute"), ("brightness", "down")):
              run([binary, kind, action])
          wait_for(lambda: '"desktop-osd"' in shell_log(), "media overlay")
          for mode in ("network", "sound", "network"):
              run([binary, "settings", mode])
              check_shell()
          for _ in range(4):
              run([binary, "overview"])
              check_shell()
          run(["gdbus", "call", "--session", "--dest", "org.freedesktop.Notifications",
               "--object-path", "/org/freedesktop/Notifications", "--method",
               "org.freedesktop.Notifications.Notify", "Shell test", "0", "", "One process",
               "Notifications share the shell", "[]", "{}", "1000"])
          time.sleep(1)
          check_shell()
          workspace_checks()
          check_shell()
          children = Path(f"/proc/{shell.pid}/task/{shell.pid}/children").read_text().split()
          for child in children:
              cmdline = Path(f"/proc/{child}/cmdline").read_bytes().replace(b"\0", b" ")
              assert b"desktop-zig" not in cmdline, cmdline
          shell.send_signal(signal.SIGTERM)
          assert shell.wait(timeout=15) == 0, shell_log()[-8000:]
          assert not re.search(r"CRITICAL|assertion|panic:|Segmentation|backend failed", shell_log()), shell_log()[-8000:]
          shell = start(command, "restart.log")
          def restarted():
              assert shell.poll() is None, (root / "restart.log").read_text()[-8000:]
              return run([binary, "ping"], ok=False).returncode == 0
          wait_for(restarted, "restarted shell ready")
          assert owner_pid("org.dotfiles.Desktop") == shell.pid
          shell.terminate()
          assert shell.wait(timeout=15) == 0, (root / "restart.log").read_text()[-8000:]
          print("desktop-zig: two outputs, shared services, command forwarding, settings, media keys, overview, workspaces, "
                "notifications, shutdown and restart passed")
      finally:
          audio.stop()
          processes.stop(timeout=10)
      PY
    '';
}
