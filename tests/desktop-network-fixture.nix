{ pkgs }:
import ./fixture.nix { inherit pkgs; } {
  name = "desktop-network-check";
  pygobject = true;
  gtkEnv = true;
  fonts = true;
  noAtBridge = true;
  memorySettings = true;
  headless = true;
  nativeBuildInputs = [ pkgs.dbus ];
  script =
    { desktop, dbusConfig, ... }:
    ''
      G_DEBUG=fatal-criticals python3 - --binary ${desktop.tests}/bin/desktop-network-fixture --dbus-config ${dbusConfig} <<'PY'
      import argparse
      import json
      import os
      import subprocess
      import tempfile
      import select
      import threading
      import time
      from gi.repository import Gio, GLib
      from network_server import Server, IWD, NETWORKD, ADAPTER, DEVICE, NETWORK, KNOWN, LINK_ETH, V


      def main():
          parser = argparse.ArgumentParser()
          parser.add_argument('--binary', required=True)
          parser.add_argument('--dbus-config')
          opt = parser.parse_args()
          with tempfile.TemporaryDirectory(prefix='desktop-network-') as tmp:
              daemon = subprocess.Popen(['dbus-daemon', '--config-file='+opt.dbus_config if opt.dbus_config else '--session', '--nofork', '--print-address=1'], stdout=subprocess.PIPE, text=True)
              address = daemon.stdout.readline().strip()
              assert address, 'Private D-Bus daemon did not start'
              try:
                  os.environ['DBUS_SYSTEM_BUS_ADDRESS'] = address
                  server = Server(address)
                  loop = GLib.MainLoop()
                  thread = threading.Thread(target=loop.run, daemon=True)
                  thread.start()
                  def run(*args, fail=False):
                      try:
                          result = subprocess.run([opt.binary, *args], capture_output=True, text=True, timeout=15)
                      except subprocess.TimeoutExpired as e:
                          raise AssertionError(f"timeout {args}: stdout={e.stdout!r} stderr={e.stderr!r}") from e
                      assert (result.returncode != 0) == fail, (args, result.returncode, result.stdout, result.stderr)
                      return json.loads(result.stdout) if result.stdout else None
                  state = run('state')
                  assert state['aps'][0]['title'] == 'Cafe: Tokyo\\5G', state
                  assert state['aps'][0]['strength'] == 83, state
                  assert state['indicator'] == 'Wired', state
                  assert any(d['iface'] == 'eth0' and not d['is_wifi'] and d['connected'] for d in state['devices']), state
                  assert any(d['iface'] == 'wlan0' and d['is_wifi'] for d in state['devices']), state
                  assert not any(d['iface'] == 'tailscale0' for d in state['devices']), state

                  watcher = subprocess.Popen([opt.binary, 'events'], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, bufsize=1)
                  def event(predicate):
                      deadline = time.monotonic() + 5
                      while time.monotonic() < deadline:
                          ready, _, _ = select.select([watcher.stdout], [], [], max(0, deadline-time.monotonic()))
                          if ready:
                              line = watcher.stdout.readline()
                              assert line, watcher.stderr.read()
                              value = json.loads(line)
                              if predicate(value): return
                      raise AssertionError('Network state event timed out')
                  event(lambda s: s['available'] and s['profiles'] == 1)
                  server.rssi = -6000
                  server.change(NETWORK, IWD+'.Network', {'Name': V('s', 'Cafe: Tokyo\\5G')})
                  event(lambda s: s['strength'] == 50)
                  server.bus.call_sync('org.freedesktop.DBus', '/org/freedesktop/DBus', 'org.freedesktop.DBus', 'ReleaseName', V('(s)', (IWD,)), None, 0, -1, None)
                  server.bus.call_sync('org.freedesktop.DBus', '/org/freedesktop/DBus', 'org.freedesktop.DBus', 'ReleaseName', V('(s)', (NETWORKD,)), None, 0, -1, None)
                  event(lambda s: not s['available'])
                  server.own()
                  event(lambda s: s['available'] and s['profiles'] == 1)
                  watcher.terminate()
                  watcher.wait(timeout=5)

                  run('wifi', 'off')
                  assert not run('state')['wifi']
                  run('wifi', 'on')
                  assert run('state')['wifi']
                  run('scan')

                  run('connect-ap', NETWORK, 'secret:$()\\')
                  assert server.last_passphrase == 'secret:$()\\'
                  run('disconnect')
                  run('connect-hidden', 'Hidden-SSID', 'hidden-pass')
                  assert server.last_hidden == 'Hidden-SSID'
                  assert server.last_passphrase == 'hidden-pass'

                  server.connect_fail = True
                  run('connect-ap', NETWORK, 'bad-pass', fail=True)
                  server.connect_fail = False
                  server.deny = True
                  run('scan', fail=True)
                  server.deny = False
                  server.delay = True
                  run('cancel')
                  server.delay = False

                  run('ui')
                  assert server.last_passphrase == 'quick-native-secret'
                  run('forget', KNOWN)
                  assert run('state')['profiles'] == 0

                  loop.quit()
                  thread.join(timeout=2)
                  print('native network (networkd + iwd): events, daemon restarts, radio, scan, agent auth, hidden, failures, cancellation and UI teardown passed')
              finally:
                  daemon.terminate()
                  daemon.wait(timeout=5)

      if __name__ == '__main__': main()
      PY
    '';
}
