{ pkgs }:
import ./fixture.nix { inherit pkgs; } {
  name = "desktop-native-screenshot-check";
  withDesktop = true;
  nativeBuildInputs = [
    pkgs.dbus
    pkgs.wlr-randr
    pkgs.wtype
  ];
  env.FONTCONFIG_FILE = "${pkgs.fontconfig.out}/etc/fonts/fonts.conf";
  script =
    { desktop, dbusRun, ... }:
    ''
      ${dbusRun} python3 - --bin-dir ${desktop}/bin \
        --pointer-fixture ${desktop.tests}/bin/desktop-pointer-fixture <<'PY'
      import argparse
      import os
      from pathlib import Path
      import subprocess as sp
      import tempfile
      import time
      from session_fixture import VirtualPointer, png_size as dimensions, terminate_processes, wait_until, wait_wayland, write_wallpaper

      parser = argparse.ArgumentParser()
      parser.add_argument("--bin-dir", required=True, type=Path)
      parser.add_argument("--pointer-fixture", type=Path)
      args = parser.parse_args()
      binary = str(args.bin_dir / "desktop-zig")
      root = Path(tempfile.mkdtemp(prefix="desktop-screenshot-check-"))
      print(f"Artifacts: {root}", flush=True)
      (root / "runtime").mkdir(mode=0o700)
      (root / "config").mkdir(parents=True)
      write_wallpaper(root / "wallpaper.png")
      env = dict(os.environ)
      for key in ("DISPLAY", "WAYLAND_DISPLAY"):
          env.pop(key, None)
      env.update(
          HOME=str(root),
          XDG_RUNTIME_DIR=str(root / "runtime"),
          XDG_CONFIG_HOME=str(root / "config"),
          XDG_CACHE_HOME=str(root / "cache"),
          WLR_BACKENDS="headless",
          WLR_HEADLESS_OUTPUTS="2",
      )
      processes = []


      def start(command, name, **kwargs):
          with (root / name).open("w") as log:
              process = sp.Popen(command, env=env, stderr=log, **kwargs)
          processes.append(process)
          return process


      def run(command, ok=True):
          return sp.run(command, env=env, capture_output=True, check=ok, timeout=10)


      def saved():
          return sorted((root / "Pictures/Screenshots").glob("*.png"), key=lambda path: path.stat().st_mtime_ns)


      try:
          shell = start([binary, "compositor", str(root / "wallpaper.png")], "shell.log", stdout=sp.DEVNULL)
          env["WAYLAND_DISPLAY"] = wait_wayland(root / "runtime", shell, root / "shell.log")
          wait_until(lambda: run([binary, "ping"], ok=False).returncode == 0, "shell ready", timeout=10)
          run(["wlr-randr", "--output", "HEADLESS-1", "--pos", "0,0"])
          run(["wlr-randr", "--output", "HEADLESS-2", "--pos", "1280,0"])

          pointer = VirtualPointer(
              args.pointer_fixture or args.bin_dir / "desktop-pointer-fixture",
              env=env,
              stderr=(root / "pointer.log").open("w"),
              delay=0.06,
          )
          processes.append(pointer.process)
          point = pointer.command

          point("size 2560 720")
          start(["wtype", "-s", "55000"], "keyboard.log", stdout=sp.DEVNULL)

          def choose(steps):
              run([binary, "screenshot"])
              time.sleep(0.3)
              for instruction in steps:
                  point(instruction)

          choose(("move 100 90", "button 1", "move 400 270", "button 0"))
          wait_until(lambda: len(saved()) == 1, "first screenshot saved", timeout=10)
          assert dimensions(saved()[-1]) == (300, 180)
          clipboard = run(["wl-paste", "--type", "image/png"]).stdout
          assert clipboard.startswith(b"\x89PNG\r\n\x1a\n"), "Clipboard image missing"
          print("PASS: in-process selection, default saving, and clipboard", flush=True)

          choose(("move 400 270", "button 1", "move 100 90", "button 0"))
          wait_until(lambda: len(saved()) == 2, "reverse drag screenshot saved", timeout=10)
          assert dimensions(saved()[-1]) == (300, 180)

          choose(("move 100 90", "button 1", "move 103 93", "button 0"))
          time.sleep(0.4)
          assert len(saved()) == 2, "a tiny selection was captured"

          run([binary, "screenshot"])
          time.sleep(0.3)
          point("move 100 90")
          point("button 1")
          point("move 400 270")
          run(["wtype", "-k", "Escape"])
          point("button 0")
          time.sleep(0.4)
          assert len(saved()) == 2, "Escape saved a screenshot"
          print("PASS: reverse drags, tiny selection rejection, and Escape cancellation", flush=True)

          choose(("move 1380 90", "button 1", "move 1680 270", "button 0"))
          wait_until(lambda: len(saved()) == 3, "second output screenshot saved", timeout=10)
          assert dimensions(saved()[-1]) == (300, 180)
          print("PASS: second output selection", flush=True)

          run(["wlr-randr", "--output", "HEADLESS-2", "--scale", "2"])
          time.sleep(0.2)
          point("size 1920 720")
          choose(("move 1440 90", "button 1", "move 1680 270", "button 0"))
          wait_until(lambda: len(saved()) == 4, "scaled screenshot saved", timeout=10)
          assert dimensions(saved()[-1]) == (480, 360)
          print("PASS: scaled selection uses logical input coordinates and physical capture pixels", flush=True)

      finally:
          terminate_processes(processes)
      PY
    '';
}
