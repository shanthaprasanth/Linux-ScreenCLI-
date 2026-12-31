# shellcheck shell=bash
# lib/backends.sh — per-backend query and atomic batched apply adapters.
# Backends: gnome (Mutter D-Bus), kde (kscreen-doctor), x11 (XRandR), sway (swaymsg), wlr (wlr-randr).
# Hyprland is handled by lib/hyprland.sh (see lib/backend.sh dispatch layer).
# Every adapter emits normalized monitor JSON arrays and applies a full desired-state
# plan in ONE compositor/backend transaction where supported. Functions only.

ds_be_query() {
    local bk="$1"
    case "$bk" in
        gnome) ds_be_gnome_query ;;
        kde) ds_be_kde_query ;;
        x11) ds_be_x11_query ;;
        sway) ds_be_sway_query ;;
        wlr) ds_be_wlr_query ;;
        hyprland) ds_hypr_monitors_all_json ;;
        *) return 1 ;;
    esac
}

ds_be_apply_plan() {
    local bk="$1" plan="$2"
    case "$bk" in
        gnome) ds_be_gnome_apply_plan "$plan" ;;
        kde) ds_be_kde_apply_plan "$plan" ;;
        x11) ds_be_x11_apply_plan "$plan" ;;
        sway) ds_be_sway_apply_plan "$plan" ;;
        wlr) ds_be_wlr_apply_plan "$plan" ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# GNOME Mutter (org.gnome.Mutter.DisplayConfig)
# ---------------------------------------------------------------------------

ds_be_gnome_query() {
    python3 - <<'PY'
import json, subprocess, sys

BUSCTL = ["busctl", "--user", "--json=short", "call", "org.gnome.Mutter.DisplayConfig",
          "/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig", "GetCurrentState"]
GDBUS = ["gdbus", "call", "--session", "--dest", "org.gnome.Mutter.DisplayConfig",
         "--object-path", "/org/gnome/Mutter/DisplayConfig", "--method",
         "org.gnome.Mutter.DisplayConfig.GetCurrentState"]

def busval(v):
    if isinstance(v, dict) and "type" in v and "data" in v:
        d = v["data"]
        if isinstance(d, dict):
            return {k: busval(x) for k, x in d.items()}
        if isinstance(d, list):
            if v["type"] == "v" and len(d) == 1:
                return busval(d[0])
            return [busval(x) for x in d]
        return busval(d)
    if isinstance(v, dict):
        return {k: busval(x) for k, x in v.items()}
    if isinstance(v, list):
        return [busval(x) for x in v]
    return v

def parse_gvariant(text):
    # Minimal GVariant text parser sufficient for GetCurrentState output
    s = text.strip()
    pos = 0
    def skip_ws():
        nonlocal pos
        while pos < len(s) and s[pos] in " \t\n\r":
            pos += 1
    def parse_val():
        nonlocal pos
        skip_ws()
        # type annotation like @a{sv}
        if pos < len(s) and s[pos] == '@':
            while pos < len(s) and s[pos] not in " \t\n\r":
                pos += 1
            skip_ws()
        # numeric type prefix like uint32, int64, double, boolean, byte
        for pref in ("uint64", "int64", "uint32", "int32", "uint16", "int16", "double", "byte"):
            if s.startswith(pref, pos) and pos + len(pref) < len(s) and s[pos+len(pref)] in " \t\n\r":
                pos += len(pref)
                skip_ws()
                break
        if pos >= len(s):
            raise ValueError("unexpected end")
        ch = s[pos]
        if ch == '(':
            pos += 1
            out = []
            skip_ws()
            if pos < len(s) and s[pos] == ')':
                pos += 1
                return tuple(out)
            while True:
                out.append(parse_val())
                skip_ws()
                if pos < len(s) and s[pos] == ',':
                    pos += 1
                    continue
                if pos < len(s) and s[pos] == ')':
                    pos += 1
                    break
                raise ValueError("expected , or ) at %d" % pos)
            return tuple(out)
        if ch == '[':
            pos += 1
            out = []
            skip_ws()
            if pos < len(s) and s[pos] == ']':
                pos += 1
                return out
            while True:
                out.append(parse_val())
                skip_ws()
                if pos < len(s) and s[pos] == ',':
                    pos += 1
                    continue
                if pos < len(s) and s[pos] == ']':
                    pos += 1
                    break
                raise ValueError("expected , or ] at %d" % pos)
            return out
        if ch == '{':
            pos += 1
            out = {}
            skip_ws()
            if pos < len(s) and s[pos] == '}':
                pos += 1
                return out
            while True:
                k = parse_val()
                skip_ws()
                if pos >= len(s) or s[pos] != ':':
                    raise ValueError("expected : in dict")
                pos += 1
                # dictionary value in a{sv} may be <variant>
                skip_ws()
                v = parse_val()
                out[str(k)] = v
                skip_ws()
                if pos < len(s) and s[pos] == ',':
                    pos += 1
                    continue
                if pos < len(s) and s[pos] == '}':
                    pos += 1
                    break
                raise ValueError("expected , or } in dict")
            return out
        if ch == '<':
            pos += 1
            v = parse_val()
            skip_ws()
            if pos >= len(s) or s[pos] != '>':
                raise ValueError("expected >")
            pos += 1
            return v
        if ch in "'\"":
            q = ch
            pos += 1
            buf = []
            while pos < len(s):
                c = s[pos]
                if c == '\\' and pos + 1 < len(s):
                    buf.append(s[pos+1])
                    pos += 2
                    continue
                if c == q:
                    pos += 1
                    return ''.join(buf)
                buf.append(c)
                pos += 1
            raise ValueError("unterminated string")
        start = pos
        while pos < len(s) and s[pos] not in ",:)]}> \t\n\r":
            pos += 1
        tok = s[start:pos]
        if tok == "true":
            return True
        if tok == "false":
            return False
        try:
            if '.' in tok or 'e' in tok.lower():
                return float(tok)
            return int(tok)
        except ValueError:
            return tok
    return parse_val()

def run_capture(cmd):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
        if p.returncode == 0 and p.stdout.strip():
            return p.stdout
    except Exception:
        pass
    return None

out = run_capture(BUSCTL)
state = None
if out:
    try:
        j = json.loads(out)
        d = busval(j)
        if isinstance(d, list) and len(d) == 4:
            state = d
    except Exception:
        state = None
if state is None:
    out = run_capture(GDBUS)
    if not out:
        sys.exit(1)
    try:
        # gdbus wraps return values in outer parens: (serial, mons, lmons, props)
        state = list(parse_gvariant(out.strip()))
        if len(state) != 4:
            sys.exit(1)
    except Exception:
        sys.exit(1)

serial, mons, lmons, props = state
log = {}
for lm in lmons:
    x, y, scale, tr, prim, mlist, _p = lm[0], lm[1], lm[2], lm[3], lm[4], lm[5], lm[6]
    for mref in mlist:
        conn = mref[0]
        log[conn] = {"x": int(x), "y": int(y), "scale": float(scale), "transform": int(tr), "primary": bool(prim)}

result = []
for m in mons:
    ident, modes, mprops = m[0], m[1], m[2]
    conn = ident[0]
    builtin = bool(mprops.get("is-builtin", False)) if isinstance(mprops, dict) else False
    disp_name = mprops.get("display-name", "") if isinstance(mprops, dict) else ""
    mlist = []
    cur = None
    pref = None
    pref_scale = 1.0
    for mo in modes:
        mid, w, h, r, ps, scales, mp = mo[0], int(mo[1]), int(mo[2]), float(mo[3]), float(mo[4]), mo[5], mo[6]
        is_cur = bool(mp.get("is-current", False)) if isinstance(mp, dict) else False
        is_pref = bool(mp.get("is-preferred", False)) if isinstance(mp, dict) else False
        mlist.append({"id": str(mid), "width": w, "height": h, "refresh": r, "preferred": is_pref, "current": is_cur})
        if is_cur:
            cur = (str(mid), w, h, r)
        if is_pref:
            pref = (str(mid), w, h, r)
            pref_scale = ps
    if pref is None and mlist:
        pref = (mlist[0]["id"], mlist[0]["width"], mlist[0]["height"], mlist[0]["refresh"])
        pref_scale = float(modes[0][4])
    chosen = cur or pref
    linfo = log.get(conn)
    enabled = linfo is not None
    if chosen:
        w, h, r = chosen[1], chosen[2], chosen[3]
        mid = chosen[0]
    else:
        w, h, r, mid = 0, 0, 0.0, ""
    internal = builtin or conn.startswith(("eDP", "LVDS", "DSI"))
    result.append({
        "name": conn, "description": disp_name, "connected": True, "enabled": enabled,
        "disabled": not enabled, "internal": internal,
        "width": w, "height": h, "refresh": r, "refreshRate": r,
        "x": linfo["x"] if linfo else 0, "y": linfo["y"] if linfo else 0,
        "scale": linfo["scale"] if linfo else (pref_scale or 1.0),
        "transform": linfo["transform"] if linfo else 0,
        "primary": linfo["primary"] if linfo else False,
        "mode_id": mid, "preferred_mode_id": pref[0] if pref else mid,
        "preferred_width": pref[1] if pref else w, "preferred_height": pref[2] if pref else h,
        "preferred_refresh": pref[3] if pref else r, "preferred_scale": pref_scale or 1.0,
        "modes": mlist,
    })
print(json.dumps(result))
PY
}

ds_be_gnome_apply_plan() {
    local plan="$1"
    python3 - "$plan" <<'PY'
import json, subprocess, sys

plan = json.loads(sys.argv[1])
BUSCTL = ["busctl", "--user", "--json=short", "call", "org.gnome.Mutter.DisplayConfig",
          "/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig", "GetCurrentState"]
GDBUS_GET = ["gdbus", "call", "--session", "--dest", "org.gnome.Mutter.DisplayConfig",
             "--object-path", "/org/gnome/Mutter/DisplayConfig", "--method",
             "org.gnome.Mutter.DisplayConfig.GetCurrentState"]
GDBUS_APPLY = ["gdbus", "call", "--session", "--dest", "org.gnome.Mutter.DisplayConfig",
               "--object-path", "/org/gnome/Mutter/DisplayConfig", "--method",
               "org.gnome.Mutter.DisplayConfig.ApplyMonitorsConfig"]
BUSCTL_APPLY = ["busctl", "--user", "call", "org.gnome.Mutter.DisplayConfig",
                "/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig", "ApplyMonitorsConfig"]

# Reuse parser by importing from sibling invocation logic (self-contained here)
def busval(v):
    if isinstance(v, dict) and "type" in v and "data" in v:
        d = v["data"]
        if isinstance(d, dict):
            return {k: busval(x) for k, x in d.items()}
        if isinstance(d, list):
            if v["type"] == "v" and len(d) == 1:
                return busval(d[0])
            return [busval(x) for x in d]
        return busval(d)
    if isinstance(v, dict):
        return {k: busval(x) for k, x in v.items()}
    if isinstance(v, list):
        return [busval(x) for x in v]
    return v

def parse_gvariant(text):
    s = text.strip(); pos = 0
    def skip_ws():
        nonlocal pos
        while pos < len(s) and s[pos] in " \t\n\r": pos += 1
    def parse_val():
        nonlocal pos
        skip_ws()
        if pos < len(s) and s[pos] == '@':
            while pos < len(s) and s[pos] not in " \t\n\r": pos += 1
            skip_ws()
        for pref in ("uint64", "int64", "uint32", "int32", "uint16", "int16", "double", "byte"):
            if s.startswith(pref, pos) and pos + len(pref) < len(s) and s[pos+len(pref)] in " \t\n\r":
                pos += len(pref); skip_ws(); break
        ch = s[pos]
        if ch in '([{':
            close = {'(': ')', '[': ']', '{': '}'}[ch]
            pos += 1; out = [] if ch != '{' else {}; skip_ws()
            if pos < len(s) and s[pos] == close:
                pos += 1; return out
            while True:
                if ch == '{':
                    k = parse_val(); skip_ws(); pos += 1
                    v = parse_val(); out[str(k)] = v
                else:
                    out.append(parse_val())
                skip_ws()
                if pos < len(s) and s[pos] == ',': pos += 1; continue
                if pos < len(s) and s[pos] == close: pos += 1; break
                raise ValueError("bad container")
            return tuple(out) if ch == '(' else out
        if ch == '<':
            pos += 1; v = parse_val(); skip_ws(); pos += 1; return v
        if ch in "'\"":
            q = ch; pos += 1; buf = []
            while pos < len(s):
                c = s[pos]
                if c == '\\': buf.append(s[pos+1]); pos += 2; continue
                if c == q: pos += 1; return ''.join(buf)
                buf.append(c); pos += 1
            raise ValueError("bad string")
        start = pos
        while pos < len(s) and s[pos] not in ",:)]}> \t\n\r": pos += 1
        tok = s[start:pos]
        if tok == "true": return True
        if tok == "false": return False
        try: return float(tok) if ('.' in tok or 'e' in tok.lower()) else int(tok)
        except ValueError: return tok
    return parse_val()

def run_cap(cmd):
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
        if p.returncode == 0 and p.stdout.strip():
            return p.stdout
    except Exception:
        pass
    return None

state = None
out = run_cap(BUSCTL)
if out:
    try:
        d = busval(json.loads(out))
        if isinstance(d, list) and len(d) == 4: state = d
    except Exception:
        state = None
if state is None:
    out = run_cap(GDBUS_GET)
    if out:
        try:
            state = list(parse_gvariant(out))
        except Exception:
            state = None
if state is None:
    sys.exit(1)

serial, mons, lmons, _props = state
modes_by_conn = {}
cur_logical = {}
for lm in lmons:
    x, y, scale, tr, prim, mlist, _p = lm[:7]
    for mref in mlist:
        cur_logical[mref[0]] = {"x": int(x), "y": int(y), "scale": float(scale), "transform": int(tr), "primary": bool(prim)}
for m in mons:
    conn = m[0][0]
    modes_by_conn[conn] = m[1]

def q(s):
    return "'" + str(s).replace("\\", "\\\\").replace("'", "\\'") + "'"

lms = []
primary_assigned = False
# Process enabled plan entries (disabled ones are simply omitted by Mutter)
ordered = [e for e in plan if e.get("enabled")] + [e for e in plan if not e.get("enabled")]
for e in ordered:
    if not e.get("enabled"):
        continue
    conn = e["name"]
    if conn not in modes_by_conn:
        continue
    mlist = modes_by_conn[conn]
    chosen = None
    want_id = e.get("mode_id") or ""
    for mo in mlist:
        if str(mo[0]) == want_id and want_id:
            chosen = mo; break
    if chosen is None and e.get("width") and e.get("height"):
        best = None; best_score = 1e18
        for mo in mlist:
            if int(mo[1]) == int(e["width"]) and int(mo[2]) == int(e["height"]):
                r = float(e.get("refresh") or mo[3])
                score = abs(float(mo[3]) - float(r))
                if score < best_score:
                    best_score = score; best = mo
        chosen = best
    if chosen is None:
        for mo in mlist:
            mp = mo[6] if isinstance(mo[6], dict) else {}
            pv = mp.get("is-preferred", False)
            if isinstance(pv, dict):
                pv = pv.get("data", False)
            if pv:
                chosen = mo; break
    if chosen is None and mlist:
        chosen = mlist[0]
    if chosen is None:
        continue
    mid = str(chosen[0])
    x, y = int(e.get("x", 0)), int(e.get("y", 0))
    scale = float(e.get("scale") or 1.0)
    tr = int(e.get("transform") or 0)
    prim = bool(e.get("primary", False))
    if prim and not primary_assigned:
        primary_assigned = True
    elif not primary_assigned and len([z for z in plan if z.get("enabled")]) == 1:
        prim = True; primary_assigned = True
    lms.append((x, y, scale, tr, prim, conn, mid))

if not lms:
    # Never apply an empty monitor configuration (would blank every display)
    sys.exit(1)
if not primary_assigned:
    # Mark first logical monitor primary
    x, y, sc, tr, _, c, m = lms[0]
    lms[0] = (x, y, sc, tr, True, c, m)

have_gdbus = subprocess.run(["sh", "-c", "command -v gdbus"], capture_output=True).returncode == 0
if have_gdbus:
    lm_str = "[" + ", ".join(
        "(%d, %d, %.6f, uint32 %d, %s, [(%s, %s, {})])" % (x, y, sc, tr, "true" if p else "false", q(c), q(m))
        for (x, y, sc, tr, p, c, m) in lms
    ) + "]"
    r = subprocess.run(GDBUS_APPLY + [f"uint32 {int(serial)}", "uint32 1", lm_str, "{}"], capture_output=True, text=True, timeout=15)
    if r.returncode != 0:
        sys.stderr.write(r.stderr or r.stdout)
        sys.exit(1)
    sys.exit(0)

have_busctl = subprocess.run(["sh", "-c", "command -v busctl"], capture_output=True).returncode == 0
if have_busctl:
    args = ["uua(iiduba(ssa{sv}))a{sv}", str(int(serial)), "1", str(len(lms))]
    for (x, y, sc, tr, p, c, m) in lms:
        args += [str(x), str(y), "%.6f" % sc, str(tr), "true" if p else "false", "1", c, m, "0"]
    args += ["0"]
    r = subprocess.run(BUSCTL_APPLY + args, capture_output=True, text=True, timeout=15)
    if r.returncode != 0:
        sys.stderr.write(r.stderr or r.stdout)
        sys.exit(1)
    sys.exit(0)
sys.exit(1)
PY
}

# ---------------------------------------------------------------------------
# KDE Plasma KScreen (kscreen-doctor from libkscreen)
# ---------------------------------------------------------------------------

ds_be_kde_query() {
    python3 - <<'PY'
import json, subprocess, sys
try:
    p = subprocess.run(["kscreen-doctor", "-j"], capture_output=True, text=True, timeout=10)
except Exception:
    sys.exit(1)
if p.returncode != 0 or not p.stdout.strip():
    sys.exit(1)
try:
    d = json.loads(p.stdout)
    outs = d.get("outputs")
except Exception:
    sys.exit(1)
if not isinstance(outs, list):
    sys.exit(1)

result = []
for o in outs:
    name = o.get("name") or str(o.get("id", ""))
    conn = bool(o.get("connected", True))
    enabled = bool(o.get("enabled", conn)) and conn
    pos = o.get("pos") or {}
    size = o.get("size") or {}
    scale = float(o.get("scale") or 1.0)
    modes = []
    cur_id = str(o.get("currentModeId") or "")
    pref_ids = [str(x) for x in (o.get("preferredModes") or [])]
    for m in o.get("modes") or []:
        ms = m.get("size") or {}
        mid = str(m.get("id", ""))
        modes.append({
            "id": mid, "width": int(ms.get("width", 0)), "height": int(ms.get("height", 0)),
            "refresh": float(m.get("refreshRate", 60.0)),
            "preferred": mid in pref_ids,
        })
    pref = next((m for m in modes if m.get("preferred")), modes[0] if modes else None)
    cur = next((m for m in modes if m["id"] == cur_id), None) or pref
    w = int(size.get("width", 0)) or (cur["width"] if cur else 0)
    h = int(size.get("height", 0)) or (cur["height"] if cur else 0)
    r = (cur["refresh"] if cur else 60.0)
    if enabled and cur:
        m2 = next((m for m in modes if m["width"] == w and m["height"] == h), None)
        if m2:
            r = m2["refresh"]
    internal = (o.get("type") == 7) or name.startswith(("eDP", "LVDS", "DSI"))
    result.append({
        "name": name, "description": name, "connected": conn, "enabled": enabled,
        "disabled": not enabled, "internal": internal,
        "width": w, "height": h, "refresh": r, "refreshRate": r,
        "x": int(pos.get("x", 0)), "y": int(pos.get("y", 0)), "scale": scale,
        "transform": 0, "primary": bool(o.get("priority", 0) == 1),
        "mode_id": cur["id"] if cur else cur_id,
        "preferred_mode_id": pref["id"] if pref else "",
        "preferred_width": pref["width"] if pref else w,
        "preferred_height": pref["height"] if pref else h,
        "preferred_refresh": pref["refresh"] if pref else r,
        "preferred_scale": 1.0, "modes": modes,
    })
print(json.dumps(result))
PY
}

ds_be_kde_apply_plan() {
    local plan="$1"
    python3 - "$plan" <<'PY'
import json, subprocess, sys

plan = json.loads(sys.argv[1])
p = subprocess.run(["kscreen-doctor", "-j"], capture_output=True, text=True, timeout=10)
if p.returncode != 0:
    sys.exit(1)
cur = {o.get("name"): o for o in json.loads(p.stdout).get("outputs", [])}

args = []
# Enables and geometry first, disables last (single batched transaction)
for want_en in (True, False):
    for e in plan:
        name = e["name"]
        if bool(e.get("enabled")) != want_en:
            continue
        o = cur.get(name)
        if o is None:
            continue
        if not want_en:
            args.append(f"output.{name}.disable")
            continue
        args.append(f"output.{name}.enable")
        # Resolve mode using dot-free WxH@R form (kscreen-doctor splits args on '.')
        modes = []
        for m in o.get("modes") or []:
            ms = m.get("size") or {}
            modes.append((str(m.get("id")), int(ms.get("width", 0)), int(ms.get("height", 0)), float(m.get("refreshRate", 60.0))))
        chosen = None
        want_mid = str(e.get("mode_id") or "")
        if want_mid:
            chosen = next((m for m in modes if m[0] == want_mid), None)
        if chosen is None and e.get("width") and e.get("height"):
            w, h, r = int(e["width"]), int(e["height"]), float(e.get("refresh") or 60.0)
            cands = [m for m in modes if m[1] == w and m[2] == h]
            if cands:
                chosen = min(cands, key=lambda m: abs(m[3] - r))
        if chosen is None:
            cm = o.get("currentModeId")
            chosen = next((m for m in modes if m[0] == str(cm)), None)
        if chosen is not None:
            rint = int(round(chosen[3]))
            dot_free_id = chosen[0] if "." not in chosen[0] else f"{chosen[1]}x{chosen[2]}@{rint}"
            args.append(f"output.{name}.mode.{dot_free_id}")
        x, y = int(e.get("x", 0)), int(e.get("y", 0))
        args.append(f"output.{name}.position.{x},{y}")
        sc = float(e.get("scale") or 1.0)
        sc_s = ("%g" % sc)
        args.append(f"output.{name}.scale.{sc_s}")

if not args:
    sys.exit(0)
r = subprocess.run(["kscreen-doctor"] + args, capture_output=True, text=True, timeout=20)
if r.returncode != 0 or "applying config failed" in (r.stdout or "").lower():
    sys.stderr.write((r.stderr or "") + (r.stdout or ""))
    sys.exit(1)
sys.exit(0)
PY
}

# ---------------------------------------------------------------------------
# X11 XRandR (xrandr --query / batched xrandr --output ...)
# ---------------------------------------------------------------------------

ds_be_x11_query() {
    python3 - <<'PY'
import json, re, subprocess, sys
try:
    p = subprocess.run(["xrandr", "--query"], capture_output=True, text=True, timeout=10)
except Exception:
    sys.exit(1)
if p.returncode != 0:
    sys.exit(1)

hdr_re = re.compile(r'^(\S+)\s+(connected|disconnected)\b(.*)$')
geom_re = re.compile(r'(\d+)x(\d+)([+-]\d+)([+-]\d+)')
mode_re = re.compile(r'^\s+(\d+)x(\d+)\s+(.*)$')

outs = []
cur = None
for line in p.stdout.splitlines():
    if line.startswith(('Screen ', 'Monitors:')) or not line.strip():
        continue
    if not line[0].isspace():
        m = hdr_re.match(line)
        if m:
            name, state, rest = m.group(1), m.group(2), m.group(3)
            cur = {"name": name, "conn": state == "connected", "rest": rest, "modes": [], "raw_lines": []}
            outs.append(cur)
        else:
            cur = None
    elif cur is not None:
        mm = mode_re.match(line)
        if mm:
            w, h, tail = int(mm.group(1)), int(mm.group(2)), mm.group(3)
            toks = tail.split()
            rates = []
            is_cur_line = False
            is_pref_line = False
            for t in toks:
                flags = ""
                while t and t[-1] in '*+':
                    if t[-1] == '*': is_cur_line = True
                    if t[-1] == '+': is_pref_line = True
                    t = t[:-1]
                try:
                    rv = float(t)
                    rates.append((rv, is_cur_line, is_pref_line))
                except ValueError:
                    pass
                is_cur_line = False
                is_pref_line = False
            for rv, isc, isp in rates:
                cur["modes"].append({"w": w, "h": h, "r": rv, "cur": isc, "pref": isp})

result = []
for o in outs:
    name = o["name"]
    conn = o["conn"]
    g = geom_re.search(o["rest"]) if conn else None
    enabled = bool(g) and conn
    modes = [{"id": f"{m['w']}x{m['h']}@{round(m['r'])}", "width": m["w"], "height": m["h"], "refresh": m["r"],
              "preferred": m["pref"], "current": m["cur"]} for m in o["modes"]]
    pref = next((m for m in modes if m.get("preferred")), modes[0] if modes else None)
    curm = None
    if enabled:
        for m in modes:
            if m["current"] and m["width"] == int(g.group(1)) and m["height"] == int(g.group(2)):
                curm = m; break
        if curm is None:
            for m in modes:
                if m["width"] == int(g.group(1)) and m["height"] == int(g.group(2)):
                    curm = m; break
    use = curm or pref
    w = int(g.group(1)) if g else (use["width"] if use else 0)
    h = int(g.group(2)) if g else (use["height"] if use else 0)
    r = curm["refresh"] if curm else (pref["refresh"] if pref else 60.0)
    x = int(g.group(3)) if g else 0
    y = int(g.group(4)) if g else 0
    internal = name.startswith(("eDP", "LVDS", "DSI"))
    result.append({
        "name": name, "description": name, "connected": conn, "enabled": enabled,
        "disabled": not enabled, "internal": internal,
        "width": w, "height": h, "refresh": r, "refreshRate": r,
        "x": x, "y": y, "scale": 1.0, "transform": 0,
        "primary": "primary" in o["rest"].split(),
        "mode_id": (curm or use)["id"] if (curm or use) else "",
        "preferred_mode_id": pref["id"] if pref else "",
        "preferred_width": pref["width"] if pref else w,
        "preferred_height": pref["height"] if pref else h,
        "preferred_refresh": pref["refresh"] if pref else r,
        "preferred_scale": 1.0, "modes": modes,
    })
print(json.dumps(result))
PY
}

ds_be_x11_apply_plan() {
    local plan="$1"
    python3 - "$plan" <<'PY'
import json, subprocess, sys
plan = json.loads(sys.argv[1])
p = subprocess.run(["xrandr", "--query"], capture_output=True, text=True, timeout=10)
if p.returncode != 0:
    sys.exit(1)
# Query current modes to match refresh for --rate
import re
cur_modes = {}
cur_name = None
for line in p.stdout.splitlines():
    if line and not line[0].isspace():
        parts = line.split()
        if len(parts) >= 2 and parts[1] in ("connected", "disconnected"):
            cur_name = parts[0]
            cur_modes.setdefault(cur_name, [])
        else:
            cur_name = None
    elif cur_name and re.match(r'^\s+\d+x\d+\s+', line):
        mm = re.match(r'^\s+(\d+)x(\d+)\s+(.*)$', line)
        w, h, tail = int(mm.group(1)), int(mm.group(2)), mm.group(3)
        for t in tail.split():
            t2 = t.rstrip('*+')
            try:
                cur_modes[cur_name].append((w, h, float(t2)))
            except ValueError:
                pass

def fmt_rate(r):
    if abs(r - round(r)) < 0.01:
        return str(int(round(r)))
    return ("%.3f" % r).rstrip('0').rstrip('.')

enable_args = []
disable_args = []
for e in plan:
    name = e["name"]
    if not re.match(r'^[A-Za-z0-9._-]+$', name):
        sys.exit(1)
    if not e.get("enabled"):
        disable_args += ["--output", name, "--off"]
        continue
    w, h = int(e.get("width") or 0), int(e.get("height") or 0)
    if w <= 0 or h <= 0:
        sys.exit(1)
    spec = ["--output", name, "--mode", f"{w}x{h}"]
    r = e.get("refresh")
    avail = [m for m in cur_modes.get(name, []) if m[0] == w and m[1] == h]
    if r and avail and any(abs(m[2] - float(r)) < 0.75 for m in avail):
        spec += ["--rate", fmt_rate(float(r))]
    x, y = int(e.get("x", 0)), int(e.get("y", 0))
    spec += ["--pos", f"{x}x{y}"]
    sc = float(e.get("scale") or 1.0)
    if abs(sc - 1.0) > 0.001:
        spec += ["--scale", f"{sc}x{sc}"]
    enable_args += spec

args = ["xrandr"] + enable_args + disable_args
if len(args) == 1:
    sys.exit(0)
r = subprocess.run(args, capture_output=True, text=True, timeout=20)
if r.returncode != 0:
    sys.stderr.write(r.stderr or r.stdout)
    sys.exit(1)
sys.exit(0)
PY
}

# ---------------------------------------------------------------------------
# Sway (swaymsg -t get_outputs / swaymsg -t command)
# ---------------------------------------------------------------------------

ds_be_sway_query() {
    python3 - <<'PY'
import json, subprocess, sys
try:
    p = subprocess.run(["swaymsg", "-t", "get_outputs"], capture_output=True, text=True, timeout=10)
except Exception:
    sys.exit(1)
if p.returncode != 0:
    sys.exit(1)
try:
    outs = json.loads(p.stdout)
except Exception:
    sys.exit(1)
if not isinstance(outs, list):
    sys.exit(1)

result = []
for o in outs:
    if o.get("non_desktop"):
        continue
    name = o.get("name") or ""
    if not name:
        continue
    enabled = bool(o.get("active", False))
    rect = o.get("rect") or {}
    cm = o.get("current_mode") or {}
    modes = []
    for m in o.get("modes") or []:
        w, h = int(m.get("width", 0)), int(m.get("height", 0))
        r = float(m.get("refresh", 0)) / 1000.0
        if r > 1000.0:
            r = r / 1000.0
        modes.append({"id": f"{w}x{h}@{int(round(r))}", "width": w, "height": h, "refresh": r})
    pref = modes[0] if modes else None
    if enabled and cm:
        w, h = int(cm.get("width", 0)), int(cm.get("height", 0))
        r = float(cm.get("refresh", 0)) / 1000.0
    else:
        w = pref["width"] if pref else 0
        h = pref["height"] if pref else 0
        r = pref["refresh"] if pref else 60.0
    scale = float(o.get("scale") or 1.0)
    mid = f"{w}x{h}@{int(round(r))}" if w else ""
    result.append({
        "name": name, "description": o.get("description") or name, "connected": True,
        "enabled": enabled, "disabled": not enabled,
        "internal": name.startswith(("eDP", "LVDS", "DSI")),
        "width": w, "height": h, "refresh": r, "refreshRate": r,
        "x": int(rect.get("x", 0)) if enabled else int(o.get("_last_x", 0) or 0),
        "y": int(rect.get("y", 0)) if enabled else 0,
        "scale": scale, "transform": 0, "primary": bool(o.get("primary", False)),
        "mode_id": mid, "preferred_mode_id": pref["id"] if pref else "",
        "preferred_width": pref["width"] if pref else w,
        "preferred_height": pref["height"] if pref else h,
        "preferred_refresh": pref["refresh"] if pref else r,
        "preferred_scale": 1.0, "modes": modes,
    })
print(json.dumps(result))
PY
}

ds_be_sway_apply_plan() {
    local plan="$1"
    python3 - "$plan" <<'PY'
import json, re, subprocess, sys
plan = json.loads(sys.argv[1])
cmds = []
for want_en in (True, False):
    for e in plan:
        name = e["name"]
        if bool(e.get("enabled")) != want_en:
            continue
        if not re.match(r'^[A-Za-z0-9._-]+$', name):
            sys.exit(1)
        if not want_en:
            cmds.append(f"output {name} disable")
            continue
        w, h = int(e.get("width") or 0), int(e.get("height") or 0)
        if w <= 0 or h <= 0:
            sys.exit(1)
        r = int(round(float(e.get("refresh") or 60.0)))
        x, y = int(e.get("x", 0)), int(e.get("y", 0))
        sc = ("%g" % float(e.get("scale") or 1.0))
        cmds.append(f"output {name} enable mode {w}x{h}@{r}Hz pos {x} {y} scale {sc}")

if not cmds:
    sys.exit(0)
r = subprocess.run(["swaymsg", "-t", "command", ", ".join(cmds)], capture_output=True, text=True, timeout=15)
if r.returncode != 0:
    sys.stderr.write(r.stderr or r.stdout)
    sys.exit(1)
# swaymsg returns JSON array of command results; verify none report success:false
try:
    arr = json.loads(r.stdout) if r.stdout.strip() else []
    if isinstance(arr, list) and any(isinstance(x, dict) and x.get("success") is False for x in arr):
        sys.stderr.write(r.stdout)
        sys.exit(1)
except json.JSONDecodeError:
    pass
sys.exit(0)
PY
}

# ---------------------------------------------------------------------------
# Generic wlroots Wayland (wlr-randr)
# ---------------------------------------------------------------------------

ds_be_wlr_query() {
    python3 - <<'PY'
import json, subprocess, sys
raw = None
try:
    p = subprocess.run(["wlr-randr", "--json"], capture_output=True, text=True, timeout=10)
    if p.returncode == 0 and p.stdout.strip():
        raw = json.loads(p.stdout)
except Exception:
    raw = None

result = []
if isinstance(raw, dict) and isinstance(raw.get("outputs"), list):
    raw = raw["outputs"]
if isinstance(raw, list):
    for o in raw:
        name = o.get("name") or ""
        if not name:
            continue
        enabled = bool(o.get("enabled", True))
        modes = []
        for m in o.get("modes") or []:
            w, h = int(m.get("width", 0)), int(m.get("height", 0))
            r = float(m.get("refresh", 60.0))
            if r > 1000.0:
                r = r / 1000.0
            modes.append({"id": f"{w}x{h}", "width": w, "height": h, "refresh": r,
                          "preferred": bool(m.get("preferred", False)), "current": bool(m.get("current", False))})
        pref = next((m for m in modes if m["preferred"]), modes[0] if modes else None)
        cur = next((m for m in modes if m["current"]), None)
        use = (cur or pref) if enabled else pref
        w = (cur or use)["width"] if (cur or use) else 0
        h = (cur or use)["height"] if (cur or use) else 0
        r = (cur or use)["refresh"] if (cur or use) else 60.0
        pos = o.get("position") or {}
        desc = o.get("description") or " ".join(x for x in (o.get("make"), o.get("model")) if x) or name
        result.append({
            "name": name, "description": desc, "connected": True, "enabled": enabled,
            "disabled": not enabled, "internal": name.startswith(("eDP", "LVDS", "DSI")),
            "width": w, "height": h, "refresh": r, "refreshRate": r,
            "x": int(pos.get("x", 0)) if enabled else 0, "y": int(pos.get("y", 0)) if enabled else 0,
            "scale": float(o.get("scale") or 1.0) if enabled else 1.0,
            "transform": 0, "primary": False,
            "mode_id": f"{w}x{h}" if w else "", "preferred_mode_id": pref["id"] if pref else "",
            "preferred_width": pref["width"] if pref else w,
            "preferred_height": pref["height"] if pref else h,
            "preferred_refresh": pref["refresh"] if pref else r,
            "preferred_scale": 1.0, "modes": modes,
        })
    print(json.dumps(result))
    sys.exit(0)

# Fallback: parse wlr-randr text output (older builds without --json)
p = subprocess.run(["wlr-randr"], capture_output=True, text=True, timeout=10)
if p.returncode != 0:
    sys.exit(1)
import re
blocks = []
cur = None
for line in p.stdout.splitlines():
    if line and not line[0].isspace():
        cur = {"header": line, "lines": []}
        blocks.append(cur)
    elif cur is not None:
        cur["lines"].append(line)
for b in blocks:
    name = b["header"].split()[0]
    enabled = False
    modes = []
    x = y = 0
    scale = 1.0
    for ln in b["lines"]:
        s = ln.strip()
        if s.startswith("Enabled:"):
            enabled = s.endswith("yes")
        elif s.startswith("Position:") and enabled:
            mm = re.search(r'Position:\s*(-?\d+),(-?\d+)', ln)
            if mm:
                x, y = int(mm.group(1)), int(mm.group(2))
        elif s.startswith("Scale:") and enabled:
            try: scale = float(s.split()[1])
            except Exception: pass
        elif ln.startswith("    ") and "px" in ln:
            mm = re.match(r'\s+(\d+)x(\d+)\s+px(?:,\s*([\d.]+)\s*Hz)?(.*)', ln)
            if mm:
                w, h = int(mm.group(1)), int(mm.group(2))
                r = float(mm.group(3) or 60.0)
                tail = mm.group(4)
                modes.append({"id": f"{w}x{h}", "width": w, "height": h, "refresh": r,
                              "preferred": "preferred" in tail, "current": "current" in tail})
    pref = next((m for m in modes if m["preferred"]), modes[0] if modes else None)
    cur = next((m for m in modes if m["current"]), None)
    use = cur or pref
    w = use["width"] if use else 0
    h = use["height"] if use else 0
    r = use["refresh"] if use else 60.0
    result.append({
        "name": name, "description": name, "connected": True, "enabled": enabled,
        "disabled": not enabled, "internal": name.startswith(("eDP", "LVDS", "DSI")),
        "width": w, "height": h, "refresh": r, "refreshRate": r,
        "x": x, "y": y, "scale": scale, "transform": 0, "primary": False,
        "mode_id": f"{w}x{h}" if w else "", "preferred_mode_id": pref["id"] if pref else "",
        "preferred_width": pref["width"] if pref else w,
        "preferred_height": pref["height"] if pref else h,
        "preferred_refresh": pref["refresh"] if pref else r,
        "preferred_scale": 1.0, "modes": modes,
    })
if not result:
    sys.exit(1)
print(json.dumps(result))
PY
}

ds_be_wlr_apply_plan() {
    local plan="$1"
    python3 - "$plan" <<'PY'
import json, re, subprocess, sys
plan = json.loads(sys.argv[1])
args = []
for want_en in (True, False):
    for e in plan:
        name = e["name"]
        if bool(e.get("enabled")) != want_en:
            continue
        if not re.match(r'^[A-Za-z0-9._-]+$', name):
            sys.exit(1)
        args += ["--output", name]
        if not want_en:
            args.append("--off")
            continue
        w, h = int(e.get("width") or 0), int(e.get("height") or 0)
        if w <= 0 or h <= 0:
            sys.exit(1)
        x, y = int(e.get("x", 0)), int(e.get("y", 0))
        sc = "%g" % float(e.get("scale") or 1.0)
        args += ["--on", "--mode", f"{w}x{h}", "--pos", f"{x},{y}", "--scale", sc]

if not args:
    sys.exit(0)
r = subprocess.run(["wlr-randr"] + args, capture_output=True, text=True, timeout=15)
if r.returncode != 0:
    sys.stderr.write(r.stderr or r.stdout)
    sys.exit(1)
sys.exit(0)
PY
}
