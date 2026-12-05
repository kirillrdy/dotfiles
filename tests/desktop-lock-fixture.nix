{ pkgs }:
import ./fixture.nix { inherit pkgs; } {
  name = "desktop-lock-check";
  nativeBuildInputs = [
    pkgs.dbus
    pkgs.wtype
    pkgs.wlr-randr
  ];
  script =
    { desktop, dbusRun, ... }:
    ''
      ${dbusRun} python3 - \
        --fixture ${desktop.tests}/bin/desktop-lock-fixture \
        --window ${desktop.tests}/bin/desktop-switcher-fixture <<'PY'
      import argparse
      import os
      from pathlib import Path
      import signal
      import subprocess as sp
      import tempfile
      import time
      from session_fixture import wait_until, wait_wayland

      parser = argparse.ArgumentParser()
      parser.add_argument("--fixture", required=True)
      parser.add_argument("--window", required=True)
      parser.add_argument("--wtype", default="wtype")
      parser.add_argument("--randr", default="wlr-randr")
      args = parser.parse_args()
      root = Path(tempfile.mkdtemp(prefix="desktop-lock-check-", dir="/tmp"))
      print(f"Artifacts: {root}", flush=True)
      (root / "runtime").mkdir(mode=0o700)
      env = dict(os.environ)
      for name in ("DISPLAY", "WAYLAND_DISPLAY"):
          env.pop(name, None)
      env.update(
          XDG_RUNTIME_DIR=str(root / "runtime"),
          XDG_CONFIG_HOME=str(root / "config-home"),
          XDG_CACHE_HOME=str(root / "cache"),
          WLR_BACKENDS="headless", WLR_HEADLESS_OUTPUTS="2",
          WAYLAND_DEBUG="client",
          DBUS_SYSTEM_BUS_ADDRESS="unix:path=" + str(root / "no-system-bus"),
      )
      processes = []

      def start(command, name):
          with (root / name).open("w") as log:
              process = sp.Popen(command, env=env, stdout=log, stderr=log)
          processes.append(process)
          return process

      def text(name):
          return (root / name).read_text(errors="replace")

      def run(command):
          return sp.run(command, env=env, capture_output=True, timeout=10, check=True)

      def type_password(password):
          run([args.wtype, "-s", "200", "-d", "10", password, "-k", "Return"])

      try:
          locker = start([args.fixture], "lock.log")
          env["WAYLAND_DISPLAY"] = wait_wayland(root / "runtime", locker, root / "lock.log")
          behind = start([args.window, "com.dotfiles.Behind", "Behind"], "behind.log")
          wait_until(lambda: "Behind" in text("behind.log"), "Window behind lock did not map")
          locker.send_signal(signal.SIGUSR1)
          wait_until(lambda: "lock: locked" in text("lock.log"), "Lock not acquired")
          wait_until(lambda: "duplicate-lock: rejected" in text("lock.log"), "Duplicate lock was not rejected")
          wait_until(lambda: text("lock.log").count(".ack_configure(") >= 2, "Both outputs were not configured")
          run([args.randr, "--output", "HEADLESS-2", "--off"])
          run([args.randr, "--output", "HEADLESS-2", "--on"])
          wait_until(lambda: text("lock.log").count(".ack_configure(") >= 3, "Re-enabled output was not locked")
          run([args.wtype, "-s", "100", "-M", "alt", "-k", "F4", "-m", "alt"])
          assert behind.poll() is None, "Shortcut escaped lock"
          type_password("incorrect")
          wait_until(lambda: "fixture-auth: rejected" in text("lock.log"), "Wrong password did not reach authenticator")
          assert "lock: unlocked" not in text("lock.log")
          type_password("fixture-password")
          time.sleep(0.1)
          assert "lock: unlocked" not in text("lock.log"), "Retry delay accepted input too early"
          time.sleep(1.7)
          type_password("fixture-password")
          wait_until(lambda: "lock: unlocked" in text("lock.log"), "Correct password did not unlock")
          run([args.wtype, "-s", "100", "-M", "alt", "-k", "F4", "-m", "alt"])
          behind.wait(timeout=5)
          locker.terminate()
          assert locker.wait(timeout=10) == 0, text("lock.log")
          print("PASS: multiple outputs, output disable/enable, shortcut isolation, wrong password, retry delay, duplicate rejection and unlock")
      finally:
          for process in reversed(processes):
              if process.poll() is None:
                  process.terminate()
                  try:
                      process.wait(timeout=5)
                  except sp.TimeoutExpired:
                      process.kill()
                      process.wait()
      PY
    '';
}
