{ pkgs }:
import ./fixture.nix { inherit pkgs; } {
  name = "desktop-portal-check";
  pygobject = true;
  withDesktop = true;
  gtkEnv = true;
  fonts = true;
  cacheDir = true;
  nativeBuildInputs = [
    pkgs.dbus
    pkgs.wtype
  ];
  script =
    {
      desktop,
      dbusRun,
      headlessScript,
      ...
    }:
    ''
      export XDG_CONFIG_HOME="$TMPDIR/config"
      export XDG_DATA_HOME="$TMPDIR/data"
      mkdir -p "$XDG_CONFIG_HOME" "$XDG_DATA_HOME"
      ${dbusRun} python3 - --binary ${desktop.tests}/bin/desktop-portal-fixture <<'PY'
      import argparse
      import os
      from pathlib import Path
      import select
      import signal
      import socket
      import subprocess
      import sys
      import struct
      import zlib
      import tempfile
      import threading
      import time
      import gi

      gi.require_version("Gio", "2.0")
      from gi.repository import Gio, GLib

      parser = argparse.ArgumentParser()
      parser.add_argument("--binary", required=True)
      args = parser.parse_args()
      root = Path(tempfile.mkdtemp(prefix="desktop-portal-check-", dir="/tmp"))
      print(f"Artifacts: {root}", flush=True)
      P = "/org/freedesktop/portal/desktop"
      PUB = "org.freedesktop.portal."
      IMP = "org.freedesktop.impl.portal."
      GTK = IMP + "desktop.gtk"
      WLR = IMP + "desktop.wlr"
      BUS = "org.freedesktop.DBus"
      context = GLib.MainContext.default()


      def wait(check, description, timeout=8):
          until = time.monotonic() + timeout
          while not check():
              while context.pending():
                  context.iteration(False)
              assert time.monotonic() < until, description
              time.sleep(0.002)


      def connection():
          return Gio.DBusConnection.new_for_address_sync(
              os.environ["DBUS_SESSION_BUS_ADDRESS"],
              Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
              None, None,
          )


      def call(conn, interface, method, params=None, path=P, fds=None, destination=PUB + "Desktop"):
          result = []
          def done(source, task):
              try:
                  result.append(source.call_with_unix_fd_list_finish(task))
              except GLib.Error as error:
                  result.append(error)
          conn.call_with_unix_fd_list(destination, path, interface, method, params, None, Gio.DBusCallFlags.NONE, 5000, fds, None, done)
          wait(lambda: result, f"{interface}.{method} reply")
          if isinstance(result[0], GLib.Error):
              raise result[0]
          return result[0]


      def rejected(function, description):
          try:
              function()
          except GLib.Error:
              return
          raise AssertionError(description)


      backend = connection()
      for name in (GTK, WLR, "org.freedesktop.login1", "org.freedesktop.Notifications", "org.freedesktop.ScreenSaver", "org.dotfiles.PortalFixture"):
          backend.call_sync(BUS, "/org/freedesktop/DBus", BUS, "RequestName", GLib.Variant("(su)", (name, 4)), None, 0, 1000, None)
      registrations = []
      log = []
      held = {}
      sessions = {}
      notifications = []
      closed_notices = []
      notice_ids = []
      held_notifications = []
      application_actions = []
      next_notice = 10
      inhibitor_reads = []
      # The shell's idle service, as the portal sees it: True per Inhibit, False per UnInhibit.
      screensaver_events = []
      screensaver_cookies = set()
      inhibitor_whats = []


      def signature_types(signature):
          def end(index):
              char = signature[index]
              if char == "a":
                  return end(index + 1)
              if char in "({":
                  close = ")" if char == "(" else "}"
                  index += 1
                  while signature[index] != close:
                      index = end(index)
              return index + 1
          index = 0
          while index < len(signature):
              stop = end(index)
              yield signature[index:stop]
              index = stop


      def interface_xml(name, methods, properties=()):
          xml = f'<node><interface name="{IMP}{name}">'
          for method, signature, result in methods:
              xml += f'<method name="{method}">'
              for typ in signature_types(signature):
                  xml += f'<arg type="{typ}" direction="in"/>'
              for typ in signature_types(result):
                  xml += f'<arg type="{typ}" direction="out"/>'
              xml += '</method>'
          for prop in properties:
              xml += f'<property name="{prop}" type="u" access="read"/>'
          return xml + '</interface></node>'


      def register(name, methods, properties=(), object_path=P):
          info = Gio.DBusNodeInfo.new_for_xml(interface_xml(name, methods, properties)).interfaces[0]
          identifier = backend.register_object(object_path, info, backend_call, lambda *_: GLib.Variant("u", 3), None)
          registrations.append(identifier)
          return identifier


      def backend_call(conn, sender, object_path, interface, method, params, invocation):
          values = params.unpack()
          log.append((interface, method, values))
          if interface == "org.freedesktop.Application":
              application_actions.append((method, values))
              invocation.return_value(None)
              return
          if interface == "org.freedesktop.ScreenSaver":
              if method == "Inhibit":
                  cookie = 100 + len(screensaver_events)
                  screensaver_cookies.add(cookie)
                  screensaver_events.append(True)
                  invocation.return_value(GLib.Variant("(u)", (cookie,)))
              else:
                  screensaver_cookies.discard(values[0])
                  screensaver_events.append(False)
                  invocation.return_value(None)
              return
          if interface == "org.freedesktop.Notifications":
              global next_notice
              if method == "Notify":
                  notifications.append(values)
                  native_id = values[1] or next_notice
                  if not values[1]: next_notice += 1
                  notice_ids.append(native_id)
                  if values[3] == "Slow notification":
                      held_notifications.append((invocation, native_id))
                  else:
                      invocation.return_value(GLib.Variant("(u)", (native_id,)))
              else:
                  closed_notices.append(values[0])
                  invocation.return_value(None)
              return
          if interface == "org.freedesktop.login1.Manager":
              assert values[0] in ("sleep", "sleep:idle"), values
              inhibitor_whats.append(values[0])
              read_fd, write_fd = os.pipe()
              inhibitor_reads.append(read_fd)
              descriptors = Gio.UnixFDList.new()
              index = descriptors.append(write_fd)
              os.close(write_fd)
              invocation.return_value_with_unix_fd_list(GLib.Variant("(h)", (index,)), descriptors)
              return
          if interface == IMP + "Request":
              old = held.pop(object_path, None)
              if old:
                  old.return_value(GLib.Variant("(ua{sv})", (1, {})))
              invocation.return_value(None)
              return
          if interface == IMP + "Session":
              sessions.pop(object_path, None)
              invocation.return_value(None)
              return
          if interface == IMP + "Settings":
              if method == "ReadAll":
                  invocation.return_value(GLib.Variant("(a{sa{sv}})", ({"org.freedesktop.appearance": {"color-scheme": GLib.Variant("u", 1)}},)))
              else:
                  invocation.return_value(GLib.Variant("(v)", (GLib.Variant("u", 1),)))
              return
          if interface == IMP + "Notification":
              notifications.append(values)
              invocation.return_value(None)
              return
          handle = values[0]
          register("Request", [("Close", "", "")], object_path=handle)
          if values[-1].get("hold"):
              held[handle] = invocation
              return
          if values[-1].get("fail"):
              invocation.return_dbus_error("org.freedesktop.portal.Error.Failed", "fixture backend failure")
              return
          results = {}
          if interface == IMP + "Screenshot":
              results = {"uri": GLib.Variant("s", "file:///tmp/screenshot.png")}
          elif interface == IMP + "ScreenCast":
              handle = values[1]
              if method == "CreateSession":
                  sessions[handle] = register("Session", [("Close", "", "")], object_path=handle)
              elif method == "Start":
                  results = {"streams": GLib.Variant("a(ua{sv})", [(777, {"size": GLib.Variant("(ii)", (1920, 1080))})])}
          invocation.return_value(GLib.Variant("(ua{sv})", (0, results)))


      register("Screenshot", [("Screenshot", "ossa{sv}", "ua{sv}")])
      register("ScreenCast", [("CreateSession", "oosa{sv}", "ua{sv}"), ("SelectSources", "oosa{sv}", "ua{sv}"), ("Start", "oossa{sv}", "ua{sv}")], ["AvailableSourceTypes", "AvailableCursorModes"])
      register("Settings", [("Read", "ss", "v"), ("ReadAll", "as", "a{sa{sv}}")])
      register("Notification", [("AddNotification", "ssa{sv}", ""), ("RemoveNotification", "ss", "")])
      inhibit_info = Gio.DBusNodeInfo.new_for_xml('<node><interface name="org.freedesktop.login1.Manager"><method name="Inhibit"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="h" direction="out"/></method></interface></node>').interfaces[0]
      registrations.append(backend.register_object("/org/freedesktop/login1", inhibit_info, backend_call, None, None))
      screensaver_info = Gio.DBusNodeInfo.new_for_xml('<node><interface name="org.freedesktop.ScreenSaver"><method name="Inhibit"><arg type="s" direction="in"/><arg type="s" direction="in"/><arg type="u" direction="out"/></method><method name="UnInhibit"><arg type="u" direction="in"/></method></interface></node>').interfaces[0]
      registrations.append(backend.register_object("/org/freedesktop/ScreenSaver", screensaver_info, backend_call, None, None))
      notice_xml = interface_xml("Placeholder", [("Notify", "susssasa{sv}i", "u"), ("CloseNotification", "u", "")]).replace(IMP + "Placeholder", "org.freedesktop.Notifications")
      notice_info = Gio.DBusNodeInfo.new_for_xml(notice_xml).interfaces[0]
      registrations.append(backend.register_object("/org/freedesktop/Notifications", notice_info, backend_call, None, None))
      app_xml = interface_xml("Placeholder", [("Activate", "a{sv}", ""), ("ActivateAction", "sava{sv}", "")]).replace(IMP + "Placeholder", "org.freedesktop.Application")
      registrations.append(backend.register_object("/org/dotfiles/PortalFixture", Gio.DBusNodeInfo.new_for_xml(app_xml).interfaces[0], backend_call, None, None))
      client = connection()
      other = connection()
      responses = {}
      foreign_responses = []
      settings_changed = []
      notification_actions = []
      foreign_actions = []
      closed_sessions = []
      client.signal_subscribe(PUB + "Desktop", PUB + "Request", "Response", None, None, 0, lambda conn, sender, path, interface, signal, params: responses.__setitem__(path, params.unpack()))
      other.signal_subscribe(PUB + "Desktop", PUB + "Request", "Response", None, None, 0, lambda *event: foreign_responses.append(event))
      client.signal_subscribe(PUB + "Desktop", PUB + "Settings", "SettingChanged", P, None, 0, lambda *event: settings_changed.append(event[-1].unpack()))
      client.signal_subscribe(PUB + "Desktop", PUB + "Notification", "ActionInvoked", P, None, 0, lambda *event: notification_actions.append(event[-1].unpack()))
      other.signal_subscribe(PUB + "Desktop", PUB + "Notification", "ActionInvoked", P, None, 0, lambda *event: foreign_actions.append(event[-1].unpack()))
      client.signal_subscribe(PUB + "Desktop", PUB + "Session", "Closed", None, None, 0, lambda conn, sender, path, *event: closed_sessions.append(path))
      for directory in ("home", "config", "data/fonts", "cache"):
          (root / directory).mkdir(parents=True)
      env = dict(os.environ, XDG_RUNTIME_DIR=str(root), HOME=str(root / "home"), XDG_CONFIG_HOME=str(root / "config"), XDG_DATA_HOME=str(root / "data"), XDG_CACHE_HOME=str(root / "cache"), GSETTINGS_BACKEND="keyfile", DBUS_SYSTEM_BUS_ADDRESS=os.environ["DBUS_SESSION_BUS_ADDRESS"], G_DEBUG="fatal-criticals")
      env.pop("DISPLAY", None)
      env.pop("WAYLAND_DISPLAY", None)
      output = (root / "broker.log").open("w")
      process = subprocess.Popen([args.binary, "portal"], env=env, stdout=output, stderr=output)


      def request(interface, method, signature, values, conn=client, expect_response=True, fds=None):
          reply, _ = call(conn, PUB + interface, method, GLib.Variant(signature, values), fds=fds)
          handle = reply.unpack()[0]
          if expect_response:
              wait(lambda: handle in responses, method + " Response")
              return handle, responses[handle]
          return handle


      try:
          def owned():
              reply = client.call_sync(BUS, "/org/freedesktop/DBus", BUS, "NameHasOwner", GLib.Variant("(s)", (PUB + "Desktop",)), None, 0, 1000, None)
              return reply.unpack()[0]
          wait(owned, "native broker owns public name")
          assert process.poll() is None, (root / "broker.log").read_text()
          call(client, "org.freedesktop.host.portal.Registry", "Register", GLib.Variant("(sa{sv})", ("org.dotfiles.PortalFixture", {})))
          reply, _ = call(client, PUB + "Settings", "ReadOne", GLib.Variant("(ss)", ("org.freedesktop.appearance", "color-scheme")))
          assert reply.get_child_value(0).get_variant().get_uint32() == 0
          reply, _ = call(client, PUB + "Settings", "Read", GLib.Variant("(ss)", ("org.freedesktop.appearance", "color-scheme")))
          assert reply.get_child_value(0).get_variant().get_variant().get_uint32() == 0
          reply, _ = call(client, PUB + "Settings", "ReadAll", GLib.Variant("(as)", (["org.freedesktop.*"],)))
          assert set(reply.unpack()[0]) == {"org.freedesktop.appearance"}
          rejected(lambda: call(client, PUB + "Settings", "ReadOne", GLib.Variant("(ss)", ("org.gnome.desktop.interface", "does-not-exist"))), "unknown setting accepted")
          reply, _ = call(client, PUB + "Settings", "ReadOne", GLib.Variant("(ss)", ("org.gnome.desktop.interface", "cursor-size")))
          assert reply.get_child_value(0).get_variant().get_int32() == 24
          (root / "data/fonts/fixture-change").write_text("font directory changed")
          wait(lambda: any(event[0] == "org.gnome.fontconfig" for event in settings_changed), "font serial invalidated")
          assert not any(entry[0] == IMP + "Settings" for entry in log), "settings still used GTK backend"
          print("PASS native settings reads, namespace filters, fixed GNOME values and font invalidation", flush=True)
          rejected(lambda: request("Screenshot", "Screenshot", "(sa{sv})", ("", {"handle_token": GLib.Variant("s", "bad/path")})), "invalid token accepted")
          rejected(lambda: request("Screenshot", "Screenshot", "(sa{sv})", ("", {"interactive": GLib.Variant("s", "yes")})), "invalid interactive option accepted")
          _, implicit = request("ScreenCast", "CreateSession", "(a{sv})", ({},))
          call(client, PUB + "Session", "Close", path=implicit[1]["session_handle"])
          rejected(lambda: request("ScreenCast", "CreateSession", "(a{sv})", ({"session_handle_token": GLib.Variant("u", 1)},)), "non-string session token accepted")
          _, response = request("ScreenCast", "CreateSession", "(a{sv})", ({"session_handle_token": GLib.Variant("s", "cast")},))
          session = response[1]["session_handle"]
          rejected(lambda: call(other, PUB + "Session", "Close", path=session), "foreign client closed session")
          rejected(lambda: call(client, PUB + "ScreenCast", "OpenPipeWireRemote", GLib.Variant("(oa{sv})", (session, {}))), "unstarted session opened remote")
          rejected(lambda: request("ScreenCast", "Start", "(osa{sv})", (session, "", {})), "Start accepted before SelectSources")
          for options in ({"types": GLib.Variant("u", 2)}, {"types": GLib.Variant("s", "screen")}, {"cursor_mode": GLib.Variant("u", 4)}, {"multiple": GLib.Variant("s", "yes")}):
              rejected(lambda: request("ScreenCast", "SelectSources", "(oa{sv})", (session, options)), "invalid source options accepted")
          request("ScreenCast", "SelectSources", "(oa{sv})", (session, {"types": GLib.Variant("u", 1), "cursor_mode": GLib.Variant("u", 2)}))
          rejected(lambda: request("ScreenCast", "SelectSources", "(oa{sv})", (session, {})), "sources selected twice")
          call(client, PUB + "Session", "Close", path=session)
          wait(lambda: session in closed_sessions, "native session closed")
          assert not any(entry[0] in (IMP + "Screenshot", IMP + "ScreenCast") for entry in log), "capture forwarded to WLR"
          print("PASS native screencast sequencing, option validation and session ownership", flush=True)

          idle_start = len(screensaver_events)
          portal_idle_changes = lambda: screensaver_events[idle_start:]
          assert not screensaver_cookies, screensaver_cookies
          sleep_only = request("Inhibit", "Inhibit", "(sua{sv})", ("", 4, {"reason": GLib.Variant("s", "fixture audio")}), expect_response=False)
          wait(lambda: inhibitor_reads, "sleep-only logind inhibitor acquired")
          assert inhibitor_whats == ["sleep"], inhibitor_whats
          sleep_fd = inhibitor_reads[-1]
          assert not screensaver_cookies, screensaver_cookies
          assert not portal_idle_changes(), portal_idle_changes()
          call(client, PUB + "Request", "Close", path=sleep_only)
          wait(lambda: select.select([sleep_fd], [], [], 0)[0], "Close releases sleep-only logind inhibitor")
          assert os.read(sleep_fd, 1) == b""
          os.close(sleep_fd)
          before_reads = len(inhibitor_reads)
          handle = request("Inhibit", "Inhibit", "(sua{sv})", ("", 12, {"reason": GLib.Variant("s", "fixture playback")}), expect_response=False)
          wait(lambda: len(inhibitor_reads) > before_reads, "logind inhibitor acquired")
          assert inhibitor_whats == ["sleep", "sleep:idle"], inhibitor_whats
          wait(lambda: portal_idle_changes() == [True], "portal holds a ScreenSaver inhibitor")
          assert len(screensaver_cookies) == 1, screensaver_cookies
          for _ in range(20):
              while context.pending(): context.iteration(False)
              time.sleep(0.002)
          read_fd = inhibitor_reads[-1]
          assert not select.select([read_fd], [], [], 0)[0], "inhibitor released too early"
          call(client, PUB + "Request", "Close", path=handle)
          wait(lambda: select.select([read_fd], [], [], 0)[0], "Close releases logind inhibitor")
          wait(lambda: portal_idle_changes() == [True, False], "portal releases its ScreenSaver inhibitor")
          assert not screensaver_cookies, screensaver_cookies
          assert os.read(read_fd, 1) == b""
          os.close(read_fd)
          print("PASS native logind and session idle inhibition and release on Close", flush=True)
          transient = connection()
          reply, _ = call(transient, PUB + "ScreenCast", "CreateSession", GLib.Variant("(a{sv})", ({},)))
          transient.close_sync(None)
          assert not foreign_responses, "Response broadcast to another client"
          print("PASS notifications, native network status and disconnect cleanup", flush=True)
          sandbox_code = """
      from gi.repository import Gio, GLib
      connection = Gio.bus_get_sync(Gio.BusType.SESSION, None)
      try:
          connection.call_sync('org.freedesktop.portal.Desktop', '/org/freedesktop/portal/desktop', 'org.freedesktop.portal.Settings', 'ReadAll', GLib.Variant('(as)', (['org.freedesktop.appearance'],)), None, 0, 3000, None)
      except GLib.Error as error:
          assert 'NotAllowed' in str(error), error
      else:
          raise AssertionError('sandboxed client was accepted without mediation')
      """
          sandbox = subprocess.Popen([sys.executable, "-c", sandbox_code], env=dict(os.environ, SNAP="/snap/portal-fixture"), stdout=output, stderr=output)
          wait(lambda: sandbox.poll() is not None, "sandbox client rejected")
          assert sandbox.returncode == 0, (root / "broker.log").read_text()
          print("PASS sandbox clients cannot obtain unmediated host access", flush=True)
          process.send_signal(signal.SIGTERM)
          wait(lambda: process.poll() is not None, "broker shutdown")
          assert process.returncode == 0, (root / "broker.log").read_text()
          print("PASS clean shutdown with checked Zig allocation ownership", flush=True)
      finally:
          if process.poll() is None:
              process.terminate()
              process.wait(timeout=5)
          output.close()
          for conn in (client, other, backend):
              conn.close_sync(None)
      PY

      ${headlessScript}
      export NO_AT_BRIDGE=1
      export GTK_USE_PORTAL=0
      export GIO_USE_VFS=local
      export G_DEBUG=fatal-criticals
      chooser_files="$TMPDIR/chooser-files"
      mkdir -p "$chooser_files"
      for name in one.txt 日本語.txt report.txt; do
        printf 'fixture\n' > "$chooser_files/$name"
      done
      GSETTINGS_BACKEND=memory ${dbusRun} ${desktop.tests}/bin/desktop-portal-chooser-fixture "$chooser_files"
      ${dbusRun} python3 - --binary ${desktop.tests}/bin/desktop-portal-fixture <<'PY'
      import argparse
      import os
      from pathlib import Path
      import signal
      import subprocess as sp
      import tempfile
      import time
      import gi
      from wayland_ui import WaylandUI

      gi.require_version("Gio", "2.0")
      from gi.repository import Gio, GLib

      parser = argparse.ArgumentParser()
      parser.add_argument("--binary", required=True)
      args = parser.parse_args()
      root = Path(tempfile.mkdtemp(prefix="desktop-portal-chooser-", dir="/tmp"))
      print(f"Artifacts: {root}", flush=True)
      for name in ("config", "cache", "data", "home"):
          (root / name).mkdir()
      selected = root / "selected file.txt"
      selected.write_text("native chooser fixture\n")
      (root / "home" / ".face").write_text("account picture fixture\n")
      env = dict(os.environ, HOME=str(root / "home"), XDG_CONFIG_HOME=str(root / "config"), XDG_CACHE_HOME=str(root / "cache"), XDG_DATA_HOME=str(root / "data"), GTK_USE_PORTAL="0", GIO_USE_VFS="local", NO_AT_BRIDGE="1", GSETTINGS_BACKEND="memory", G_DEBUG="fatal-criticals")
      PUB = "org.freedesktop.portal."
      P = "/org/freedesktop/portal/desktop"
      context = GLib.MainContext.default()


      def wait(check, description, timeout=12):
          until = time.monotonic() + timeout
          while not check():
              while context.pending():
                  context.iteration(False)
              if time.monotonic() >= until:
                  ui.run("grim", str(Path(os.environ.get("TMPDIR", root)) / "portal-ui-failure.png"), check=False)
                  raise AssertionError(description + "\n" + (root / "broker.log").read_text())
              time.sleep(0.01)


      def connection():
          return Gio.DBusConnection.new_for_address_sync(os.environ["DBUS_SESSION_BUS_ADDRESS"], Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION, None, None)


      def call(conn, interface, method, params=None, path=P):
          result = []
          def finished(source, task):
              try:
                  result.append(source.call_finish(task))
              except GLib.Error as error:
                  result.append(error)
          conn.call(PUB + "Desktop", path, interface, method, params, None, 0, 5000, None, finished)
          wait(lambda: result, method + " reply")
          if isinstance(result[0], GLib.Error):
              raise result[0]
          return result[0]


      def rejected(function):
          try:
              function()
          except GLib.Error:
              return
          raise AssertionError("invalid operation accepted")


      # The broker logs its dialogs as they are shown and closed.
      ui = WaylandUI(env, [root / "broker.log"])
      window = ui.window


      client = connection()
      other = connection()
      responses = {}
      client.signal_subscribe(PUB + "Desktop", PUB + "Request", "Response", None, None, 0, lambda conn, sender, path, interface, signal, params: responses.__setitem__(path, params.unpack()))
      output = (root / "broker.log").open("w")
      process = sp.Popen([args.binary, "portal"], env=env, stdout=output, stderr=output)


      def name_owned(name):
          return client.call_sync("org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "NameHasOwner", GLib.Variant("(s)", (name,)), None, 0, 1000, None).unpack()[0]


      def request(title, method="OpenFile", options=None, conn=client):
          opts = dict(options or {})
          opts.setdefault("current_folder", GLib.Variant("ay", bytes(root) + b"\0"))
          reply = call(conn, PUB + "FileChooser", method, GLib.Variant("(ssa{sv})", ("", title, opts)))
          handle = reply.unpack()[0]
          wait(lambda: window(title), "native window: " + title)
          return handle, window(title)


      try:
          wait(lambda: name_owned(PUB + "Desktop"), "native broker name")
          assert not name_owned("org.freedesktop.impl.portal.desktop.gtk")
          handle, title = request("Native portal open")
          ui.key("ctrl+l")
          ui.type(str(selected))
          ui.key("Return")
          wait(lambda: handle in responses, "open response")
          code, values = responses[handle]
          assert code == 0 and values["uris"] == [selected.as_uri()], responses[handle]
          assert values["writable"] is True
          assert not name_owned("org.freedesktop.impl.portal.desktop.gtk"), "chooser used external GTK backend"
          handle, title = request("Native portal save", "SaveFile", {"current_name": GLib.Variant("s", "ui-save.txt")})
          ui.key("alt+s")
          wait(lambda: handle in responses, "save response")
          assert responses[handle][0] == 0 and responses[handle][1]["uris"] == [(root / "ui-save.txt").as_uri()], responses[handle]
          assert not (root / "ui-save.txt").exists(), "portal wrote the application's output file"
          handle, title = request("Native portal cancel")
          ui.key("Escape")
          wait(lambda: handle in responses, "cancel response")
          assert responses[handle][0] == 1
          handle, _ = request("Native portal close")
          rejected(lambda: call(other, PUB + "Request", "Close", path=handle))
          assert window("Native portal close"), "foreign client destroyed dialog"
          call(client, PUB + "Request", "Close", path=handle)
          wait(lambda: not window("Native portal close"), "Close destroys dialog")
          call(client, PUB + "Settings", "ReadAll", GLib.Variant("(as)", (["org.freedesktop.appearance"],)))
          assert handle not in responses, "Close emitted an unwanted Response"
          rejected(lambda: call(client, PUB + "FileChooser", "OpenFile", GLib.Variant("(ssa{sv})", ("", "Invalid chooser", {"current_folder": GLib.Variant("ay", b"/tmp")}))))
          assert not window("Invalid chooser")
          transient = connection()
          handle, _ = request("Native portal disconnected", conn=transient)
          transient.close_sync(None)
          wait(lambda: not window("Native portal disconnected"), "client disconnect destroys dialog")
          print("PASS native chooser D-Bus open/save/cancel, request ownership, Close and client disconnect", flush=True)

          handle, _ = request("Native portal shutdown")
          process.send_signal(signal.SIGTERM)
          wait(lambda: process.poll() is not None, "broker shutdown with dialog")
          assert process.returncode == 0, (root / "broker.log").read_text()
          assert not window("Native portal shutdown")
          print("PASS shutdown with an open native dialog and checked allocation ownership", flush=True)
      finally:
          if process.poll() is None:
              process.terminate()
              process.wait(timeout=5)
          output.close()
          client.close_sync(None)
          other.close_sync(None)
      PY
    '';
}
