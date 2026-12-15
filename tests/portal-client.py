"""Make one portal request, print its response as JSON and keep it open until killed if asked."""
import json
import subprocess
import sys

from gi.repository import Gio, GLib

BUS = "org.freedesktop.portal.Desktop"
PATH = "/org/freedesktop/portal/desktop"
connection = Gio.bus_get_sync(Gio.BusType.SESSION, None)
loop = GLib.MainLoop()
responses = []


def answered(_connection, _sender, _path, _interface, _signal, parameters):
    responses.append(parameters.unpack())
    loop.quit()


connection.signal_subscribe(BUS, "org.freedesktop.portal.Request", "Response", None, None, 0, answered)


def call(interface, method, signature, *values):
    return connection.call_sync(BUS, PATH, "org.freedesktop.portal." + interface, method, GLib.Variant(signature, values), None, 0, -1, None).unpack()[0]


def request(*arguments):
    call(*arguments)
    loop.run()
    code, results = responses.pop()
    if code:
        print(json.dumps({"code": code}))
        sys.exit(0)
    return results


def show(results):
    print(json.dumps({"code": 0, **results}), flush=True)


verb, *arguments = sys.argv[1:]
if verb == "screenshot":
    show(request("Screenshot", "Screenshot", "(sa{sv})", "", {}))
elif verb == "color":
    show(request("Screenshot", "PickColor", "(sa{sv})", "", {}))
elif verb == "open":
    show(request("FileChooser", "OpenFile", "(ssa{sv})", "", arguments[0], {}))
elif verb == "save":
    show(request("FileChooser", "SaveFile", "(ssa{sv})", "", arguments[0], {"current_name": GLib.Variant("s", arguments[1])}))
elif verb == "inhibit":
    call("Inhibit", "Inhibit", "(sua{sv})", "", 12, {"reason": GLib.Variant("s", "playing a film")})
    loop.run()
elif verb == "screencast":
    # Records one frame of the shared screen through the PipeWire remote the portal hands over.
    session = request("ScreenCast", "CreateSession", "(a{sv})", {})["session_handle"]
    request("ScreenCast", "SelectSources", "(oa{sv})", session, {"types": GLib.Variant("u", 1)})
    node = request("ScreenCast", "Start", "(osa{sv})", session, "", {})["streams"][0][0]
    reply, descriptors = connection.call_with_unix_fd_list_sync(
        BUS, PATH, "org.freedesktop.portal.ScreenCast", "OpenPipeWireRemote", GLib.Variant("(oa{sv})", (session, {})), None, 0, -1, None, None)
    descriptor = descriptors.get(reply.unpack()[0])
    subprocess.run(
        ["gst-launch-1.0", "-q", "pipewiresrc", f"fd={descriptor}", f"path={node}", "num-buffers=1", "!", "videoconvert", "!", "pngenc", "!", "filesink", f"location={arguments[0]}"],
        pass_fds=[descriptor], check=True, stdout=sys.stderr)
    show({"node": node})
