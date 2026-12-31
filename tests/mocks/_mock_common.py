#!/usr/bin/env python3
"""Shared helpers for non-Hyprland backend mocks (state in $MOCK_STATE/monitors.json)."""
import json
import os
import sys
import tempfile

STATE_PATH = None


def state_file():
    return os.path.join(os.environ["MOCK_STATE"], "monitors.json")


def default_monitors():
    return [
        {
            "name": "eDP-1", "connected": True, "enabled": True, "internal": True,
            "width": 1920, "height": 1080, "refresh": 60.0, "scale": 1.5, "x": 0, "y": 0,
            "preferred_width": 1920, "preferred_height": 1080, "preferred_refresh": 60.0, "preferred_scale": 1.5,
        },
        {
            "name": "HDMI-A-1", "connected": True, "enabled": True, "internal": False,
            "width": 1920, "height": 1080, "refresh": 60.0, "scale": 1.0, "x": 1280, "y": 0,
            "preferred_width": 1920, "preferred_height": 1080, "preferred_refresh": 60.0, "preferred_scale": 1.0,
        },
    ]


def load_state():
    p = state_file()
    if not os.path.exists(p):
        st = {"monitors": default_monitors()}
        save_state(st)
        return st
    with open(p, encoding="utf-8") as f:
        return json.load(f)


def save_state(st):
    p = state_file()
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(p), prefix=".mon-", suffix=".tmp")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(st, f, indent=2)
    os.replace(tmp, p)


def is_down(tag):
    return os.path.exists(os.path.join(os.environ["MOCK_STATE"], tag + "_down"))


def log_call(tool, argv):
    ms = os.environ["MOCK_STATE"]
    with open(os.path.join(ms, tool + "_calls.log"), "a", encoding="utf-8") as f:
        f.write(" ".join(str(a) for a in argv) + "\n")
    with open(os.path.join(ms, tool + "_calls.jsonl"), "a", encoding="utf-8") as f:
        f.write(json.dumps(list(argv)) + "\n")


def find_mon(st, name):
    for m in st["monitors"]:
        if m["name"] == name:
            return m
    return None


def modes_for(m):
    """Build realistic mode list including current and preferred modes."""
    modes = []
    seen = set()

    def add(w, h, r, pref=False):
        w, h = int(w), int(h)
        r = round(float(r), 3)
        key = (w, h, r)
        if key in seen or w <= 0 or h <= 0:
            return
        seen.add(key)
        modes.append({"width": w, "height": h, "refresh": r, "preferred": bool(pref)})

    pw = m.get("preferred_width") or m.get("width") or 1920
    ph = m.get("preferred_height") or m.get("height") or 1080
    pr = m.get("preferred_refresh") or 60.0
    add(pw, ph, pr, True)
    if m.get("width") and m.get("height"):
        add(m["width"], m["height"], m.get("refresh") or 60.0, False)
    add(1920, 1080, 60.0, False)
    add(1920, 1080, 59.94, False)
    add(1280, 720, 60.0, False)
    add(1024, 768, 60.0, False)
    # Tag preferred refresh with integer Hz suffix for mode IDs
    for md in modes:
        md["id"] = "%dx%d@%.3f" % (md["width"], md["height"], md["refresh"])
    return modes


def current_mode_id(m):
    return "%dx%d@%.3f" % (int(m.get("width") or 1920), int(m.get("height") or 1080), float(m.get("refresh") or 60.0))


def preferred_mode_id(m):
    return "%dx%d@%.3f" % (int(m.get("preferred_width") or m.get("width") or 1920),
                          int(m.get("preferred_height") or m.get("height") or 1080),
                          float(m.get("preferred_refresh") or 60.0))


def apply_enable_to_mon(st, m):
    if m["name"] in st.get("disconnect_on_enable", []):
        m["connected"] = False
        m["enabled"] = False
        return False
    if m["name"] in st.get("fail_enable", []):
        return False
    m["enabled"] = True
    if not m.get("width") or not m.get("height"):
        m["width"] = m.get("preferred_width") or 1920
        m["height"] = m.get("preferred_height") or 1080
        m["refresh"] = m.get("preferred_refresh") or 60.0
    return True


def parse_gvariant(text):
    s = text.strip()
    pos = 0

    def skip_ws():
        nonlocal pos
        while pos < len(s) and s[pos] in " \t\n\r":
            pos += 1

    def parse_val():
        nonlocal pos
        skip_ws()
        if pos < len(s) and s[pos] == '@':
            while pos < len(s) and s[pos] not in " \t\n\r{[(":
                pos += 1
            skip_ws()
        for pref in ("uint64", "int64", "uint32", "int32", "uint16", "int16", "double", "byte"):
            if s.startswith(pref, pos) and pos + len(pref) < len(s) and s[pos + len(pref)] in " \t\n\r":
                pos += len(pref)
                skip_ws()
                break
        ch = s[pos]
        if ch in '([{':
            close = {'(': ')', '[': ']', '{': '}'}[ch]
            pos += 1
            out = [] if ch != '{' else {}
            skip_ws()
            if pos < len(s) and s[pos] == close:
                pos += 1
                return tuple(out) if ch == '(' else out
            while True:
                if ch == '{':
                    k = parse_val()
                    skip_ws()
                    if s[pos] == ':':
                        pos += 1
                    v = parse_val()
                    out[str(k)] = v
                else:
                    out.append(parse_val())
                skip_ws()
                if pos < len(s) and s[pos] == ',':
                    pos += 1
                    skip_ws()
                    continue
                if pos < len(s) and s[pos] == close:
                    pos += 1
                    break
                raise ValueError("bad container near %r" % s[pos:pos + 20])
            return tuple(out) if ch == '(' else out
        if ch == '<':
            pos += 1
            v = parse_val()
            skip_ws()
            if pos < len(s) and s[pos] == '>':
                pos += 1
            return v
        if ch in "'\"":
            q = ch
            pos += 1
            buf = []
            while pos < len(s):
                c = s[pos]
                if c == '\\' and pos + 1 < len(s):
                    buf.append(s[pos + 1])
                    pos += 2
                    continue
                if c == q:
                    pos += 1
                    return ''.join(buf)
                buf.append(c)
                pos += 1
            raise ValueError("unterminated string")
        start = pos
        while pos < len(s) and s[pos] not in ",:)]} \t\n\r":
            pos += 1
        tok = s[start:pos]
        if tok == "true":
            return True
        if tok == "false":
            return False
        try:
            return float(tok) if ('.' in tok or 'e' in tok.lower()) else int(tok)
        except ValueError:
            return tok

    return parse_val()
