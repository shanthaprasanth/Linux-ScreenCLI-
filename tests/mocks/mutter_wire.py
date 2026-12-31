#!/usr/bin/env python3
"""Mutter DisplayConfig wire state builder and apply logic shared by busctl/gdbus mocks."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
import _mock_common as C  # noqa: E402


def build_state(st):
    serial = int(st.get("_mutter_serial", 100))
    mons = []
    lmons = []
    prim_assigned = False
    for m in st["monitors"]:
        name = m["name"]
        conn_ok = bool(m.get("connected", True))
        if not conn_ok:
            continue  # Mutter only lists physically connected monitors in DisplayConfig
        internal = bool(m.get("internal") or name.startswith(("eDP", "LVDS", "DSI")))
        mprops = {"display-name": {"type": "s", "data": m.get("label", name)}}
        if internal:
            mprops["is-builtin"] = {"type": "b", "data": True}
        mlist = []
        cur_mid = C.current_mode_id(m)
        pref_mid = C.preferred_mode_id(m)
        for md in C.modes_for(m):
            mp = {}
            if md["id"] == cur_mid and m.get("enabled"):
                mp["is-current"] = {"type": "b", "data": True}
            if md["id"] == pref_mid:
                mp["is-preferred"] = {"type": "b", "data": True}
            mlist.append([
                md["id"], md["width"], md["height"], float(md["refresh"]),
                float(m.get("preferred_scale") or 1.0), [1.0, 1.25, 1.5], mp,
            ])
        mons.append([[name, "MockVendor", "MockProduct", "SN-" + name], mlist, mprops])
        if m.get("enabled"):
            is_prim = bool(m.get("primary")) and not prim_assigned
            if is_prim:
                prim_assigned = True
            lmons.append([
                int(m.get("x", 0)), int(m.get("y", 0)), float(m.get("scale") or 1.0), 0, is_prim,
                [[name, "MockVendor", "MockProduct", "SN-" + name]], {},
            ])
    if lmons and not any(lm[4] for lm in lmons):
        x, y, sc, tr, _p, ml, pr = lmons[0]
        lmons[0] = [x, y, sc, tr, True, ml, pr]
    return serial, mons, lmons, {}


def apply_lmons(st, lmons):
    if st.get("apply_fail"):
        sys.stderr.write("Mutter refused monitor configuration (apply_fail injection)\n")
        return False
    active_conns = []
    for lm in lmons:
        x, y, sc, tr, prim, mrefs = lm[0], lm[1], lm[2], lm[3], lm[4], lm[5]
        for mref in mrefs:
            conn = mref[0] if isinstance(mref, (list, tuple)) else mref[0]
            mode_id = mref[1] if isinstance(mref, (list, tuple)) and len(mref) > 1 else ""
            m = C.find_mon(st, conn)
            if m is None or not m.get("connected", True):
                continue
            active_conns.append(conn)
            C.apply_enable_to_mon(st, m)
            if m.get("enabled"):
                m["x"], m["y"], m["scale"] = int(x), int(y), float(sc)
                m["primary"] = bool(prim)
                if mode_id and "x" in str(mode_id):
                    parts = str(mode_id).split("@")
                    w, h = parts[0].split("x")[:2]
                    m["width"], m["height"] = int(w), int(h)
                    if len(parts) > 1:
                        try:
                            m["refresh"] = float(parts[1])
                        except ValueError:
                            pass
    for m in st["monitors"]:
        if m["name"] not in active_conns:
            m["enabled"] = False
    for name in st.get("disconnect_during_apply", []):
        dm = C.find_mon(st, name)
        if dm is not None:
            dm["connected"] = False
            dm["enabled"] = False
    return True


def _q(s):
    return "'" + str(s).replace("\\", "\\\\").replace("'", "\\'") + "'"


def to_gvariant(v):
    if isinstance(v, tuple):
        return "(" + ", ".join(to_gvariant(x) for x in v) + ")"
    if isinstance(v, list):
        return "[" + ", ".join(to_gvariant(x) for x in v) + "]"
    if isinstance(v, dict):
        if not v:
            return "@a{sv} {}"
        return "{" + ", ".join("%s: %s" % (_q(k), _gv_var(val)) for k, val in v.items()) + "}"
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        return repr(v)
    return _q(v)


def _gv_var(val):
    if isinstance(val, dict) and "type" in val and "data" in val:
        inner = val["data"]
        if isinstance(inner, list) and len(inner) == 1:
            inner = inner[0]
        if val["type"] == "b":
            return "<true>" if inner else "<false>"
        if val["type"] == "s":
            return "<%s>" % _q(inner)
        return "<%s>" % to_gvariant(inner)
    return "<%s>" % to_gvariant(val)
