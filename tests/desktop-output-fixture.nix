{ pkgs }:
import ./fixture.nix { inherit pkgs; } {
  name = "desktop-output-check";
  nativeBuildInputs = [ pkgs.wlr-randr ];
  script =
    { desktop, ... }:
    ''
      python3 - --compositor ${desktop}/bin/desktop-zig <<'PY'
      import argparse
      import json
      import os
      from pathlib import Path
      import subprocess as sp
      import tempfile
      import time

      parser = argparse.ArgumentParser()
      parser.add_argument("--compositor", default="desktop-zig")
      args = parser.parse_args()
      root = Path(tempfile.mkdtemp(prefix="desktop-output-check-", dir="/tmp"))
      print(f"Artifacts: {root}", flush=True)
      (root / "runtime").mkdir(mode=0o700)
      env = dict(os.environ)
      for key in ("DISPLAY", "WAYLAND_DISPLAY"):
          env.pop(key, None)
      env.update(XDG_RUNTIME_DIR=str(root / "runtime"), WLR_BACKENDS="headless",
                 WLR_HEADLESS_OUTPUTS="2")


      def run(command, check=True):
          return sp.run(command, env=env, capture_output=True, text=True, check=check, timeout=9)


      def state():
          return {head["name"]: head for head in json.loads(run(["wlr-randr", "--json"]).stdout)}


      def scale(name, value):
          run(["wlr-randr", "--output", name, "--scale", value])


      with (root / "compositor.log").open("w") as log:
          compositor = sp.Popen([args.compositor, "compositor-only"], env=env, stdout=log, stderr=sp.STDOUT)
      try:
          deadline = time.monotonic() + 10
          while True:
              sockets = list((root / "runtime").glob("wayland-*"))
              sockets = [path for path in sockets if not path.name.endswith(".lock")]
              if sockets:
                  env["WAYLAND_DISPLAY"] = sockets[0].name
                  probe = run(["wlr-randr", "--json"], check=False)
                  if probe.returncode == 0 and len(json.loads(probe.stdout)) == 2:
                      break
              assert compositor.poll() is None, (root / "compositor.log").read_text()
              assert time.monotonic() < deadline, "compositor did not start"
              time.sleep(0.03)
          run(["wlr-randr", "--output", "HEADLESS-2", "--pos", "1400,70", "--transform", "90", "--scale", "1.25"])
          before = state()
          scale("HEADLESS-1", "1.625")
          after = state()
          assert after["HEADLESS-1"]["scale"] == 1.625, after
          assert before["HEADLESS-2"] == after["HEADLESS-2"], (before, after)
          expected = dict(before["HEADLESS-1"], scale=1.625)
          assert after["HEADLESS-1"] == expected, (expected, after)
          scale("HEADLESS-1", "1.625")
          assert state() == after
          run(["wlr-randr", "--output", "HEADLESS-2", "--off"])
          disabled = state()["HEADLESS-2"]
          scale("HEADLESS-1", "1.25")
          assert state()["HEADLESS-2"] == disabled
          assert state()["HEADLESS-1"]["scale"] == 1.25
          print("PASS fractional scaling, state preservation and disabled outputs", flush=True)
      finally:
          compositor.terminate()
          try:
              compositor.wait(timeout=5)
          except sp.TimeoutExpired:
              compositor.kill()
              compositor.wait()
      PY
    '';
}
