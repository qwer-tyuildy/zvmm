#!/usr/bin/env python3
"""Fake QEMU D-Bus display + fake zvmm-vmm control socket for zvmm UI tests.

Usage: fake_display.py RUN_DIR [MODE]

- RUN_DIR/zvmm-vmm.sock : control socket; answers "list" with a single running
  VM "vm1" whose display bus is the session bus at RUN_DIR/bus.sock
- owns org.qemu on that bus and serves /org/qemu/Display1/Console_0:
  RegisterListener (socket handoff like QEMU), Keyboard/Mouse input methods
- once a listener is registered it sends a 640x480 blue Scanout, an 8x8 red
  CursorDefine (hot-spot 1,1, pixel 0,0 transparent) and MouseSet(320,240,on).
  Every SetAbsPosition(x,y) from the UI is answered with MouseSet(x,y,on),
  emulating a guest whose hardware cursor follows the absolute pointer.

Prints "READY" when the bus name is owned and "LISTENER" when a listener
is connected; all input calls are printed as "INPUT <method> <args>".
"""
import os
import socket
import struct
import sys
import threading

import time
T0 = time.time()

import gi
gi.require_version("Gio", "2.0")
gi.require_version("GLib", "2.0")
from gi.repository import Gio, GLib, GObject  # noqa: E402

run_dir = sys.argv[1]
mode = sys.argv[2] if len(sys.argv) > 2 else "gpu"
bus_path = os.path.join(run_dir, "bus.sock")
ctl_path = os.path.join(run_dir, "zvmm-vmm.sock")

CONSOLE_XML = """
<node>
  <interface name="org.qemu.Display1.Console">
    <method name="RegisterListener"><arg type="h" name="listener" direction="in"/></method>
    <method name="SetUIInfo"><arg type="u" name="x" direction="in"/><arg type="u" name="y" direction="in"/><arg type="u" name="w" direction="in"/><arg type="u" name="h" direction="in"/></method>
  </interface>
  <interface name="org.qemu.Display1.Keyboard">
    <method name="Press"><arg type="u" name="keycode" direction="in"/></method>
    <method name="Release"><arg type="u" name="keycode" direction="in"/></method>
  </interface>
  <interface name="org.qemu.Display1.Mouse">
    <method name="Press"><arg type="u" name="button" direction="in"/></method>
    <method name="Release"><arg type="u" name="button" direction="in"/></method>
    <method name="SetAbsPosition"><arg type="u" name="x" direction="in"/><arg type="u" name="y" direction="in"/></method>
    <method name="RelMotion"><arg type="i" name="dx" direction="in"/><arg type="i" name="dy" direction="in"/></method>
  </interface>
</node>
"""

state = {"listener": None, "cursor_on": True}
log_lock = threading.Lock()


def log(msg):
    with log_lock:
        print("[%6.2fs] %s" % (time.time() - T0, msg), flush=True)


def listener_call(method, params):
    lst = state["listener"]
    if lst is None:
        return
    try:
        lst.call_sync(None, "/org/qemu/Display1/Listener", "org.qemu.Display1.Listener",
                      method, params, None, Gio.DBusCallFlags.NONE, 3000, None)
    except Exception as e:  # noqa: BLE001
        log("listener call %s failed: %s" % (method, e))


def send_scanout():
    log("SENDING scanout start")
    w, h = (int(x) for x in os.environ.get("FAKE_SCANOUT", "640x480").split("x"))
    if mode == "flip":
        # four solid quadrants (BGRA): TL blue, TR red, BL green, BR yellow
        quads = {(0, 0): (255, 0, 0), (1, 0): (0, 0, 255),
                 (0, 1): (0, 255, 0), (1, 1): (0, 255, 255)}
        rows = []
        for y in range(h):
            q0 = quads[(0, 0 if y < h // 2 else 1)]
            q1 = quads[(1, 0 if y < h // 2 else 1)]
            rows.append((bytes(q0 + (255,)) * (w // 2)) + (bytes(q1 + (255,)) * (w // 2)))
        data = b"".join(rows)
    else:
        row = bytes([255, 0, 0, 255]) * w  # BGRA blue
        data = row * h
    t = time.time()
    # build the big 'ay' via Bytes: GLib.Variant("ay", bytes) is ~3us/byte in Python
    ay = GLib.Variant.new_from_bytes(GLib.VariantType("ay"), GLib.Bytes.new(data), False)
    params = GLib.Variant.new_tuple(GLib.Variant.new_uint32(w), GLib.Variant.new_uint32(h),
                                    GLib.Variant.new_uint32(w * 4), GLib.Variant.new_uint32(0x20020888), ay)
    listener_call("Scanout", params)
    log("SENT scanout %dx%d (%.3fs)" % (w, h, time.time() - t))


def send_cursor():
    w = h = 8
    px = bytes([0, 0, 255, 255])  # BGRA red, opaque
    data = b"".join((bytes([0, 0, 255, 0]) if (x == 0 and y == 0) else px)
                    for y in range(h) for x in range(w))
    cay = GLib.Variant.new_from_bytes(GLib.VariantType("ay"), GLib.Bytes.new(data), False)
    listener_call("CursorDefine", GLib.Variant.new_tuple(GLib.Variant.new_int32(w), GLib.Variant.new_int32(h),
                                                         GLib.Variant.new_int32(1), GLib.Variant.new_int32(1), cay))
    log("SENT cursor_define 8x8")


def send_mouse(x, y, on=1):
    state["cursor_on"] = on != 0
    listener_call("MouseSet", GLib.Variant("(iii)", (int(x), int(y), int(on))))


def on_method(conn, sender, path, iface, method, params, invocation):
    name = iface.rsplit(".", 1)[-1]
    if method == "RegisterListener":
        fds = invocation.get_message().get_unix_fd_list()
        fd = fds.get(0)
        try:
            sock = Gio.Socket.new_from_fd(fd)
        except Exception as e:  # noqa: BLE001
            log("socket from fd failed: %s" % e)
            invocation.return_dbus_error("org.qemu.Display1.Error.Failed", "fd")
            return
        gconn = GObject.new(Gio.UnixConnection, socket=sock)
        flags = Gio.DBusConnectionFlags.AUTHENTICATION_SERVER | Gio.DBusConnectionFlags.DELAY_MESSAGE_PROCESSING
        try:
            lst = Gio.DBusConnection.new_sync(gconn, Gio.dbus_generate_guid(), flags, None, None)
        except Exception as e:  # noqa: BLE001
            log("listener connection failed: %s" % e)
            invocation.return_dbus_error("org.qemu.Display1.Error.Failed", "listener")
            return
        lst.start_message_processing()
        state["listener"] = lst
        invocation.return_value(None)
        log("LISTENER")
        if mode == "flip":
            GLib.timeout_add(150, lambda: (send_scanout(), False)[-1])
        else:
            GLib.timeout_add(150, lambda: (send_scanout(), send_cursor(), send_mouse(320, 240), False)[-1])
        return
    args = tuple(params.unpack())
    log("INPUT %s %s" % (method, " ".join(str(a) for a in args)))
    if method == "SetAbsPosition" and state["listener"] is not None:
        send_mouse(args[0], args[1], 1 if state["cursor_on"] else 0)
    invocation.return_value(None)


def on_bus_acquired(conn, name):
    node = Gio.DBusNodeInfo.new_for_xml(CONSOLE_XML)
    for itf in node.interfaces:
        conn.register_object("/org/qemu/Display1/Console_0", itf, on_method)  # noqa: DEP001
    log("READY")


def on_name_acquired(conn, name):
    log("bus name %s acquired" % name)


def on_name_lost(conn, name):
    log("bus name %s lost" % name)


def control_server():
    srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        os.unlink(ctl_path)
    except OSError:
        pass
    srv.bind(ctl_path)
    srv.listen(4)
    while True:
        c, _ = srv.accept()
        threading.Thread(target=control_client, args=(c,), daemon=True).start()


def control_client(c):
    buf = b""
    try:
        while True:
            d = c.recv(4096)
            if not d:
                break
            buf += d
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                cmd = line.decode(errors="replace").strip()
                if not cmd:
                    continue
                log("CTL %s" % cmd)
                if cmd == "list":
                    c.sendall(("vm vm1 running 512 1 1 vm 0 %s\nend\n" % bus_path).encode())
                elif cmd == "shutdown":
                    c.sendall(b"ok\n")
    except Exception:  # noqa: BLE001
        pass
    finally:
        c.close()


threading.Thread(target=control_server, daemon=True).start()
Gio.bus_own_name(Gio.BusType.SESSION, "org.qemu", Gio.BusNameOwnerFlags.NONE,
                 on_bus_acquired, on_name_acquired, on_name_lost)
GLib.MainLoop().run()
