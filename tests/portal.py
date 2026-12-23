"""A stand-in for the desktop portal, with python3-dbus checking every call.

It answers like the real one, but the "user" always picks the node named on
the command line, or declines.
"""
import os
import socket
import sys

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

NAME = "org.freedesktop.portal.Desktop"
SCREEN_CAST = "org.freedesktop.portal.ScreenCast"


class Request(dbus.service.Object):
    @dbus.service.signal("org.freedesktop.portal.Request", signature="ua{sv}")
    def Response(self, code, results):
        pass


class Session(dbus.service.Object):
    @dbus.service.method("org.freedesktop.portal.Session", in_signature="", out_signature="")
    def Close(self):
        print("closed", flush=True)


class Portal(dbus.service.Object):
    def __init__(self, bus, node, behaviour):
        super().__init__(bus, "/org/freedesktop/portal/desktop")
        self.bus, self.node, self.behaviour = bus, node, behaviour
        self.requests = {}
        self.session = None

    def answer(self, sender, options, code, results, delay=1):
        who = sender[1:].replace(".", "_")
        path = f"/org/freedesktop/portal/desktop/request/{who}/{options['handle_token']}"
        request = self.requests[path] = Request(self.bus, path)
        GLib.timeout_add(delay, lambda: request.Response(dbus.UInt32(code), dbus.Dictionary(results, signature="sv")))
        return path

    @dbus.service.method(SCREEN_CAST, in_signature="a{sv}", out_signature="o", sender_keyword="sender")
    def CreateSession(self, options, sender):
        who = sender[1:].replace(".", "_")
        self.session = f"/org/freedesktop/portal/desktop/session/{who}/{options['session_handle_token']}"
        self.object = Session(self.bus, self.session)
        return self.answer(sender, options, 0, {"session_handle": self.session, "more": dbus.Struct([1, "x"], signature="is")})

    @dbus.service.method(SCREEN_CAST, in_signature="oa{sv}", out_signature="o", sender_keyword="sender")
    def SelectSources(self, session, options, sender):
        assert session == self.session
        assert isinstance(options["types"], dbus.UInt32) and options["types"] == 3
        assert isinstance(options["multiple"], dbus.Boolean) and not options["multiple"]
        assert options["cursor_mode"] == 2
        return self.answer(sender, options, 0, {})

    @dbus.service.method(SCREEN_CAST, in_signature="osa{sv}", out_signature="o", sender_keyword="sender")
    def Start(self, session, parent, options, sender):
        assert session == self.session and parent == ""
        if self.behaviour == "refuse":
            raise dbus.DBusException("no screens here", name="org.freedesktop.portal.Error.NotFound")
        if self.behaviour == "decline":
            return self.answer(sender, options, 1, {}, 300)
        stream = (dbus.UInt32(self.node), dbus.Dictionary({
            "id": "first",
            "position": dbus.Struct([-1920, 0], signature="ii"),
            "size": dbus.Struct([320, 200], signature="ii"),
            "source_type": dbus.UInt32(1),
        }, signature="sv"))
        streams = dbus.Array([dbus.Struct(stream, signature="ua{sv}")], signature="(ua{sv})")
        # The user takes a moment to decide.
        return self.answer(sender, options, 0, {"persist_mode": dbus.UInt32(0), "streams": streams, "restore_token": "again"}, 300)

    @dbus.service.method(SCREEN_CAST, in_signature="oa{sv}", out_signature="h")
    def OpenPipeWireRemote(self, session, options):
        assert session == self.session
        remote = socket.socket(socket.AF_UNIX)
        remote.connect(os.environ["XDG_RUNTIME_DIR"] + "/pipewire-0")
        return dbus.types.UnixFd(remote)


dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
session_bus = dbus.SessionBus()
name = dbus.service.BusName(NAME, session_bus)
portal = Portal(session_bus, int(sys.argv[1]), sys.argv[2])
print("ready", flush=True)
GLib.MainLoop().run()
