#!/usr/bin/env python3
"""Enable VioGpuDod hardware cursor in an offline Windows SYSTEM hive.

Usage: win_hwcursor_hive.py <path-to-Windows/System32/config/SYSTEM>

Sets HWCursor=1 on every VirtIO GPU display-adapter key under
ControlSet001\Control\Class\{4d36e968-e325-11ce-bfc1-08002be10318}\NNNN.
Windows may create multiple adapter instances (e.g. 0000/0001 depending on the
PCI slot); all matching instances are updated.  The VM must be fully shut down
before editing the hive, and the SYSTEM hive must be written back while the
volume is mounted offline (or modified via regedit inside Windows).
"""
import struct
import sys

import hivex

CLASS_GUID = "{4d36e968-e325-11ce-bfc1-08002be10318}"
HWID = "VEN_1AF4&DEV_1050"


def child(h, node, name):
    return h.node_get_child(node, name)


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: win_hwcursor_hive.py <SYSTEM-hive>")
    path = sys.argv[1]
    h = hivex.Hivex(path, write=True)
    node = h.root()
    for name in ["ControlSet001", "Control", "Class", CLASS_GUID]:
        node = child(h, node, name)
        if node is None:
            raise SystemExit("missing key: " + name)
    changed = 0
    for sub in h.node_children(node):
        v = h.node_get_value(sub, "MatchingDeviceId")
        match = h.value_string(v) if v is not None else ""
        if HWID.lower() not in match.lower():
            continue
        h.node_set_value(sub, {
            "key": "HWCursor",
            "t": 4,
            "value": struct.pack("<I", 1),
        })
        print("enabled HWCursor=1 on class key", h.node_name(sub), match)
        changed += 1
    if changed == 0:
        raise SystemExit("no VirtIO GPU display adapter key found")
    h.commit(None)
    print(f"committed {changed} adapter key(s) in {path}")


if __name__ == "__main__":
    main()
