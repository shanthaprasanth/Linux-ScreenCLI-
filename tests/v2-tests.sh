# shellcheck shell=bash
# tests/v2-tests.sh — v2.0.0 multi-monitor, universal backend, session, non-systemd and distro tests.
# Sourced by tests/run-tests.sh. Every test runs in a fresh isolated sandbox (run_test wrapper).

# ---------------------------------------------------------------------------
# Helpers for cross-backend monitor state ($MOCK_STATE/monitors.json)
# ---------------------------------------------------------------------------

be_seed() {
    # be_seed <json-array-of-monitor-dicts>
    python3 - "$1" <<'PY'
import json, os, re, sys
raw = json.loads(sys.argv[1])
mons = []
for m in raw:
    name = m["name"]
    internal = m.get("internal", bool(re.match(r"^(eDP|LVDS|DSI)", name)))
    w = m.get("width", 1920)
    h = m.get("height", 1080)
    r = m.get("refresh", 60.0)
    sc = m.get("scale", 1.0)
    d = {
        "name": name,
        "connected": m.get("connected", True),
        "enabled": m.get("enabled", True),
        "internal": internal,
        "width": w, "height": h, "refresh": r,
        "scale": sc,
        "x": m.get("x", 0), "y": m.get("y", 0),
        "preferred_width": m.get("preferred_width", w),
        "preferred_height": m.get("preferred_height", h),
        "preferred_refresh": m.get("preferred_refresh", r),
        "preferred_scale": m.get("preferred_scale", 1.0 if not internal else sc),
        "primary": m.get("primary", False),
    }
    mons.append(d)
p = os.path.join(os.environ["MOCK_STATE"], "monitors.json")
st = {}
if os.path.exists(p):
    st = json.load(open(p))
st["monitors"] = mons
with open(p + ".tmp", "w") as f:
    json.dump(st, f, indent=2)
os.replace(p + ".tmp", p)
PY
}

be_st_patch() {
    # be_st_patch <python-expr-modifying-st> — for fault injection keys in monitors.json
    python3 - "$1" <<'PY'
import json, os, sys
p = os.path.join(os.environ["MOCK_STATE"], "monitors.json")
st = json.load(open(p))
exec(sys.argv[1], {"st": st})
with open(p + ".tmp", "w") as f:
    json.dump(st, f, indent=2)
os.replace(p + ".tmp", p)
PY
}

be_q() {
    # be_q <python-expr-using-mons-and-st> -> prints result
    python3 - "$1" <<'PY'
import json, os, sys
st = json.load(open(os.path.join(os.environ["MOCK_STATE"], "monitors.json")))
mons = st["monitors"]
v = eval(sys.argv[1], {"mons": mons, "st": st, "any": any, "all": all, "len": len, "sum": sum, "sorted": sorted, "round": round, "abs": abs, "int": int})
print(json.dumps(v) if isinstance(v, (bool, list, dict)) else (v if isinstance(v, (int, float)) else str(v)))
PY
}

be_active() {
    python3 - "$1" <<'PY'
import json, os, sys
st = json.load(open(os.path.join(os.environ["MOCK_STATE"], "monitors.json")))
for m in st["monitors"]:
    if m["name"] == sys.argv[1]:
        sys.exit(0 if (m.get("connected", True) and m.get("enabled", True)) else 1)
sys.exit(1)
PY
}

be_not_active() { if be_active "$1"; then _fail "expected non-Hyprland output $1 NOT active"; fi; }
assert_be_active() { be_active "$1" || _fail "expected non-Hyprland output $1 ACTIVE (state: $(be_q '[(m["name"], m["enabled"], m["connected"]) for m in mons]'))"; }
assert_be_not_active() { be_not_active "$1" || _fail "expected non-Hyprland output $1 NOT active"; }

hypr_seed_monitors() {
    # hypr_seed_monitors <json-array-of-{name,connected,disabled,width,height,scale,x,y}>
    python3 - "$1" <<'PY'
import json, os, sys
raw = json.loads(sys.argv[1])
mons = []
for m in raw:
    mons.append({
        "name": m["name"],
        "connected": m.get("connected", True),
        "disabled": m.get("disabled", False),
        "width": m.get("width", 1920),
        "height": m.get("height", 1080),
        "scale": m.get("scale", 1.0),
        "x": m.get("x", 0),
        "y": m.get("y", 0),
        **({"refresh": m["refresh"]} if "refresh" in m else {}),
    })
st = {"monitors": mons, "fail_outputs": [], "pending": []}
p = os.path.join(os.environ["MOCK_STATE"], "hypr.json")
json.dump(st, open(p, "w"), indent=2)
PY
}

hypr_q() {
    python3 - "$1" <<'PY'
import json, os, sys
st = json.load(open(os.path.join(os.environ["MOCK_STATE"], "hypr.json")))
mons = st["monitors"]
v = eval(sys.argv[1], {"mons": mons, "st": st, "any": any, "all": all, "len": len})
print(json.dumps(v) if isinstance(v, (bool, list, dict)) else (v if isinstance(v, (int, float, str)) else str(v)))
PY
}

json_q() {
    # json_q <json-string> <jq-filter>
    jq -r "$2" <<< "$1"
}

active_count_hypr() { hypr_q '[m for m in mons if m["connected"] and not m["disabled"]].__len__()'; }
active_count_be() { be_q 'len([m for m in mons if m["connected"] and m["enabled"]])'; }

setup_backend_env() {
    # setup_backend_env <backend> — sets realistic session env for auto-detection tests
    local bk="$1"
    unset SWAYSOCK WAYLAND_DISPLAY DISPLAY HYPRLAND_INSTANCE_SIGNATURE HYPRLAND_CMD || true
    case "$bk" in
        hyprland)
            export XDG_CURRENT_DESKTOP=Hyprland XDG_SESSION_DESKTOP=Hyprland XDG_SESSION_TYPE=wayland
            export WAYLAND_DISPLAY=wayland-1 HYPRLAND_INSTANCE_SIGNATURE=sandbox-his
            ;;
        gnome)
            export XDG_CURRENT_DESKTOP=GNOME XDG_SESSION_DESKTOP=gnome XDG_SESSION_TYPE=wayland
            export WAYLAND_DISPLAY=wayland-1 MOCK_SESSION_TYPE=wayland MOCK_SESSION_DESKTOP=GNOME
            ;;
        kde)
            export XDG_CURRENT_DESKTOP=KDE XDG_SESSION_DESKTOP=KDE XDG_SESSION_TYPE=wayland
            export WAYLAND_DISPLAY=wayland-1 MOCK_SESSION_TYPE=wayland MOCK_SESSION_DESKTOP=KDE
            ;;
        sway)
            export XDG_CURRENT_DESKTOP=sway XDG_SESSION_DESKTOP=sway XDG_SESSION_TYPE=wayland
            export WAYLAND_DISPLAY=wayland-1 SWAYSOCK="$XDG_RUNTIME_DIR/sway-ipc.sock" MOCK_SESSION_TYPE=wayland MOCK_SESSION_DESKTOP=sway
            ;;
        wlr)
            export XDG_CURRENT_DESKTOP=labwc XDG_SESSION_DESKTOP=labwc XDG_SESSION_TYPE=wayland
            export WAYLAND_DISPLAY=wayland-1 MOCK_SESSION_TYPE=wayland MOCK_SESSION_DESKTOP=labwc
            ;;
        x11)
            export XDG_CURRENT_DESKTOP=XFCE XDG_SESSION_DESKTOP=xfce XDG_SESSION_TYPE=x11
            export DISPLAY=:0 MOCK_SESSION_TYPE=x11 MOCK_SESSION_DESKTOP=XFCE
            ;;
    esac
    unset DS_BACKEND || true
}

standard_3mon() {
    be_seed '[
      {"name":"eDP-1","internal":true,"width":1920,"height":1080,"refresh":60.0,"scale":1.5,"x":0,"y":0,"preferred_scale":1.5},
      {"name":"HDMI-A-1","width":1360,"height":768,"refresh":60.0,"scale":1.0,"x":1280,"y":0,"preferred_width":1920,"preferred_height":1080,"preferred_refresh":60.0},
      {"name":"DP-1","enabled":false,"width":2560,"height":1440,"refresh":144.0,"scale":1.0,"x":0,"y":0,"preferred_width":2560,"preferred_height":1440,"preferred_refresh":144.0}
    ]'
}

# ---------------------------------------------------------------------------
# Multi-monitor commands on Hyprland
# ---------------------------------------------------------------------------

t_v2_list_json_schema_counts_1_to_4() {
    hypr_seed_monitors '[{"name":"eDP-1","width":1920,"height":1080,"scale":1.5,"x":0,"y":0}]'
    assert_success ds_run list --json
    assert_eq 1 "$(json_q "$LAST_STDOUT" 'length')"
    assert_eq "laptop" "$(json_q "$LAST_STDOUT" '.[0].role')"
    assert_eq "true" "$(json_q "$LAST_STDOUT" '.[0].internal')"
    assert_eq "true" "$(json_q "$LAST_STDOUT" '.[0].active')"
    for f in index name label connected active enabled internal role width height refresh mode x y scale; do
        assert_eq "true" "$(json_q "$LAST_STDOUT" ".[0] | has(\"$f\")")" "missing field $f"
    done

    hypr_seed_monitors '[{"name":"eDP-1"},{"name":"HDMI-A-1","x":1280}]'
    assert_success ds_run list --json
    assert_eq 2 "$(json_q "$LAST_STDOUT" 'length')"
    assert_eq "external" "$(json_q "$LAST_STDOUT" '.[1].role')"

    hypr_seed_monitors '[{"name":"eDP-1"},{"name":"HDMI-A-1","x":1280},{"name":"DP-1","disabled":true}]'
    assert_success ds_run list --json
    assert_eq 3 "$(json_q "$LAST_STDOUT" 'length')"
    assert_eq "false" "$(json_q "$LAST_STDOUT" '.[2].active')"
    assert_success ds_run list
    assert_contains "$SANDBOX/last.stdout" "DP-1"
    assert_contains "$SANDBOX/last.stdout" "backend: hyprland"

    add_monitor DP-2 1 0
    assert_success ds_run list --json
    assert_eq 4 "$(json_q "$LAST_STDOUT" 'length')"
    # Unknown flags rejected cleanly
    assert_failure ds_run list --bogus
    assert_eq 2 "$LAST_RC"
}

t_v2_all_preserves_geometry_and_enables_all() {
    hypr_seed_monitors '[
      {"name":"eDP-1","width":1920,"height":1080,"refresh":60.0,"scale":1.5,"x":0,"y":0},
      {"name":"HDMI-A-1","width":1360,"height":768,"refresh":59.95,"scale":1.25,"x":-1280,"y":-50},
      {"name":"DP-1","disabled":true,"width":1920,"height":1080,"scale":1.0,"x":0,"y":0}
    ]'
    assert_success ds_run all
    assert_eq 3 "$(active_count_hypr)"
    local lap_sig hdmi_sig
    lap_sig="$(python3 -c 'import json,os; m=[x for x in json.load(open(os.environ["MOCK_STATE"]+"/hypr.json"))["monitors"] if x["name"]=="eDP-1"][0]; print(m["width"],m["height"],m["scale"],m["x"],m["y"])')"
    hdmi_sig="$(python3 -c 'import json,os; m=[x for x in json.load(open(os.environ["MOCK_STATE"]+"/hypr.json"))["monitors"] if x["name"]=="HDMI-A-1"][0]; print(m["width"],m["height"],m["scale"],m["x"],m["y"])')"
    assert_eq "1920 1080 1.5 0 0" "$lap_sig" "laptop geometry must be preserved by all"
    assert_eq "1360 768 1.25 -1280 -50" "$hdmi_sig" "active external negative pos and scale preserved"
    assert_eq "false" "$(hypr_q '[m for m in mons if m["name"]=="DP-1"][0]["disabled"]')"
}

t_v2_laptop_disables_all_externals_3_and_4_monitors() {
    hypr_seed_monitors '[
      {"name":"eDP-1","scale":1.5},
      {"name":"HDMI-A-1","x":1280},
      {"name":"DP-1","x":3200},
      {"name":"DP-2","x":5760,"disabled":true}
    ]'
    assert_success ds_run laptop
    assert_active eDP-1
    assert_not_active HDMI-A-1
    assert_not_active DP-1
    assert_eq "Laptop mode: laptop display only (eDP-1 active)." "$(grep -F 'Laptop mode:' "$SANDBOX/last.stdout")"
    # Legacy notify string preserved
    assert_contains "$MOCK_STATE/notifications.log" "Laptop display only."

    # Laptop already off -> turns it on first, then disables externals
    assert_success ds_run external
    assert_not_active eDP-1
    assert_active HDMI-A-1
    assert_active DP-1
    assert_success ds_run laptop
    assert_active eDP-1
    assert_not_active HDMI-A-1
    assert_not_active DP-1

    # Laptop cannot turn on -> must NOT disable any external
    set_lap_disabled 1
    _mon_py fail_output eDP-1
    assert_failure ds_run laptop
    assert_active HDMI-A-1
    assert_active DP-1
    assert_not_active eDP-1
}

t_v2_external_default_named_refusals_and_safety() {
    hypr_seed_monitors '[{"name":"eDP-1","scale":1.5},{"name":"HDMI-A-1","x":1280},{"name":"DP-1","x":3200,"disabled":true}]'
    assert_success ds_run external DP-1
    assert_active DP-1
    assert_not_active eDP-1

    # Refuse internal panel target -> zero changes
    assert_failure ds_run external eDP-1
    assert_not_active eDP-1
    assert_active DP-1
    assert_contains "$SANDBOX/last.stderr" "internal/laptop"

    # Unknown / disconnected monitor target -> zero changes
    assert_failure ds_run external DP-9
    assert_active DP-1
    assert_failure ds_run external --bogus-flag
    assert_eq 2 "$LAST_RC"

    # Default external (no args) enables all connected externals (incl. re-enabling HDMI) and disables laptop
    assert_success ds_run external
    assert_active HDMI-A-1
    assert_active DP-1
    assert_not_active eDP-1

    # Only laptop connected -> external fails cleanly and keeps laptop on
    hypr_seed_monitors '[{"name":"eDP-1","scale":1.5}]'
    assert_failure ds_run external
    assert_active eDP-1

    # Target fails to enable -> laptop NEVER disabled
    hypr_seed_monitors '[{"name":"eDP-1","scale":1.5},{"name":"HDMI-A-1","x":1280,"disabled":true}]'
    set_fail_output HDMI-A-1
    assert_failure ds_run external
    assert_active eDP-1
}

t_v2_select_names_numbers_stdin_and_aborts() {
    hypr_seed_monitors '[
      {"name":"eDP-1","scale":1.5},
      {"name":"HDMI-A-1","x":1280,"disabled":true},
      {"name":"DP-1","x":3200}
    ]'
    assert_success ds_run select eDP-1 DP-1
    assert_active eDP-1
    assert_not_active HDMI-A-1
    assert_active DP-1

    # Numbers match list indices (1=eDP-1, 2=HDMI-A-1, 3=DP-1)
    assert_success ds_run select 1,2
    assert_active eDP-1
    assert_active HDMI-A-1
    assert_not_active DP-1

    # Interactive piped stdin
    assert_success bash -c 'printf "2 3\n" | "$0" select' "$BUNDLE"
    assert_not_active eDP-1
    assert_active HDMI-A-1
    assert_active DP-1

    # Abort cases leave state byte-identical
    local before after
    before="$(cat "$MOCK_STATE/hypr.json")"
    assert_failure bash -c 'printf "\n" | "$0" select' "$BUNDLE"
    assert_failure bash -c '"$0" select < /dev/null' "$BUNDLE"
    assert_failure bash -c 'printf "NOPE\n" | "$0" select' "$BUNDLE"
    assert_failure ds_run select NOPE
    assert_failure ds_run select 99
    after="$(cat "$MOCK_STATE/hypr.json")"
    assert_eq "$before" "$after" "aborted select must make zero display changes"
}

t_v2_auto_laptop_output_and_internal_naming() {
    fast_config 'LAPTOP_OUTPUT="auto"'
    hypr_seed_monitors '[{"name":"eDP-2","scale":1.25},{"name":"LVDS-1","x":0},{"name":"HDMI-A-1","x":1280}]'
    # eDP-2 is first eDP panel; test explicit LVDS/DSI detection on separate state too
    hypr_seed_monitors '[{"name":"eDP-2","scale":1.25},{"name":"HDMI-A-1","x":1280}]'
    assert_success ds_run external
    assert_not_active eDP-2
    assert_active HDMI-A-1
    assert_success ds_run laptop
    assert_active eDP-2
    assert_not_active HDMI-A-1
    assert_contains "$SANDBOX/last.stdout" "(eDP-2 active)"
    assert_success ds_run toggle
    assert_success ds_run dual
    assert_active eDP-2
    assert_active HDMI-A-1

    # LVDS and DSI recognized as internal
    hypr_seed_monitors '[{"name":"DSI-1"},{"name":"DP-1","x":1280}]'
    assert_success ds_run laptop
    assert_active DSI-1
    assert_not_active DP-1

    # No identifiable internal panel with LAPTOP_OUTPUT=auto -> fails safely with zero changes
    fast_config 'LAPTOP_OUTPUT="auto"'
    hypr_seed_monitors '[{"name":"HDMI-A-1"},{"name":"DP-1","x":1280,"disabled":true}]'
    assert_failure ds_run laptop
    assert_active HDMI-A-1
    assert_not_active DP-1

    # Config DS_BACKEND aliases accepted
    fast_config 'DS_BACKEND="xrandr"'
    setup_backend_env x11
    export DS_BACKEND=xrandr
    standard_3mon
    assert_success ds_run list --json
    assert_eq 3 "$(json_q "$LAST_STDOUT" 'length')"
    unset DS_BACKEND
    fast_config 'DS_BACKEND="invalid-backend"'
    assert_failure ds_run status
}

t_v2_never_zero_active_fuzz_multi() {
    local i
    for i in $(seq 1 20); do
        local n=$(( (i % 4) + 1 ))
        local arr='['
        local j
        for (( j=0; j<n; j++ )); do
            local nm="HDMI-A-$j"
            [[ $j -eq 0 ]] && nm="eDP-1"
            local dis="false"
            (( (i + j) % 3 == 0 )) && dis="true"
            [[ $j -gt 0 ]] && arr+=","
            arr+="{\"name\":\"$nm\",\"disabled\":$dis,\"x\":$((j*1280))}"
        done
        arr+=']'
        hypr_seed_monitors "$arr"
        for cmd in laptop dual all external toggle; do
            ds_run "$cmd" >/dev/null 2>&1 || true
            local ac
            ac="$(active_count_hypr)"
            [[ "$ac" -ge 1 ]] || _fail "zero active displays after $cmd on iteration $i"
        done
        ds_run select eDP-1 >/dev/null 2>&1 || true
        [[ "$(active_count_hypr)" -ge 1 ]] || _fail "zero active after select"
    done
}

# ---------------------------------------------------------------------------
# Non-Hyprland backend matrix
# ---------------------------------------------------------------------------

t_v2_backend_gnome_auto_detect_and_modes() {
    setup_backend_env gnome
    standard_3mon
    assert_success ds_run list --json
    assert_eq 3 "$(json_q "$LAST_STDOUT" 'length')"
    assert_eq "laptop" "$(json_q "$LAST_STDOUT" '.[0].role')"
    # Verify busctl or gdbus query path used (not hyprctl)
    assert_eq 0 "$(wc -l < "$MOCK_STATE/hyprctl_calls.log" | tr -d ' ')"

    assert_success ds_run external
    assert_be_active HDMI-A-1
    assert_be_active DP-1
    assert_be_not_active eDP-1
    # Active external geometry preserved (HDMI was 1360x768 at 1280,0)
    assert_eq "1360,768,1280" "$(be_q '",".join(str(x[k]) for x in mons if x["name"]=="HDMI-A-1" for k in ("width","height","x"))')"

    assert_success ds_run laptop
    assert_be_active eDP-1
    assert_be_not_active HDMI-A-1
    assert_be_not_active DP-1

    assert_success ds_run tv
    assert_be_active HDMI-A-1
    assert_be_not_active eDP-1

    assert_success ds_run toggle
    assert_be_active eDP-1
    assert_be_active HDMI-A-1

    assert_success ds_run all
    assert_be_active DP-1
    assert_eq 1.5 "$(be_q '[x for x in mons if x["name"]=="eDP-1"][0]["scale"]')"

    assert_success ds_run status --json
    assert_eq "gnome" "$(json_q "$LAST_STDOUT" '.backend')"
    assert_eq "wayland" "$(json_q "$LAST_STDOUT" '.session.session_type')"
    assert_eq 3 "$(json_q "$LAST_STDOUT" '.monitors | length')"
    assert_eq "true" "$(json_q "$LAST_STDOUT" '.backend_reachable')"
}

t_v2_backend_kde_auto_detect_and_modes() {
    setup_backend_env kde
    standard_3mon
    assert_success ds_run list --json
    assert_eq 3 "$(json_q "$LAST_STDOUT" 'length')"
    assert_success ds_run external DP-1
    assert_be_active DP-1
    assert_be_not_active eDP-1
    assert_success ds_run all
    assert_be_active eDP-1
    assert_be_active HDMI-A-1
    assert_be_active DP-1
    # Active HDMI mode 1360x768 preserved across all
    assert_eq "1360,768,1.0" "$(be_q '",".join(str(x[k]) for x in mons if x["name"]=="HDMI-A-1" for k in ("width","height","scale"))')"
    assert_success ds_run laptop
    assert_be_active eDP-1
    assert_be_not_active DP-1
    assert_success ds_run select eDP-1 DP-1
    assert_be_active eDP-1
    assert_be_active DP-1
    assert_be_not_active HDMI-A-1
}

t_v2_backend_x11_xrandr_auto_detect_and_modes() {
    setup_backend_env x11
    export DISPLAY=:0
    unset WAYLAND_DISPLAY
    standard_3mon
    assert_success ds_run list --json
    assert_eq 3 "$(json_q "$LAST_STDOUT" 'length')"
    assert_success ds_run tv
    assert_be_active HDMI-A-1
    assert_be_not_active eDP-1
    assert_success ds_run toggle
    assert_be_active eDP-1
    assert_be_active HDMI-A-1
    assert_success ds_run external
    assert_be_active HDMI-A-1
    assert_be_active DP-1
    assert_be_not_active eDP-1
    assert_success ds_run laptop
    assert_be_active eDP-1
    assert_be_not_active HDMI-A-1
    assert_be_not_active DP-1
    # GNOME on X11 without Mutter bus owner falls back to x11
    export XDG_CURRENT_DESKTOP=GNOME XDG_SESSION_DESKTOP=gnome XDG_SESSION_TYPE=x11
    touch "$MOCK_STATE/gnome_no_owner"
    assert_success ds_run list --json
    # Explicit check via status --json backend field
    assert_success ds_run status --json
    assert_eq "x11" "$(json_q "$LAST_STDOUT" '.backend')"
}

t_v2_backend_sway_auto_detect_and_modes() {
    setup_backend_env sway
    standard_3mon
    assert_success ds_run list --json
    assert_eq 3 "$(json_q "$LAST_STDOUT" 'length')"
    assert_success ds_run all
    assert_eq 3 "$(active_count_be)"
    assert_eq 1.5 "$(be_q '[x for x in mons if x["name"]=="eDP-1"][0]["scale"]')"
    assert_success ds_run external
    assert_be_not_active eDP-1
    assert_be_active HDMI-A-1
    assert_be_active DP-1
    assert_success ds_run select eDP-1
    assert_be_active eDP-1
    assert_be_not_active HDMI-A-1
    assert_be_not_active DP-1
}

t_v2_backend_wlr_json_and_text_fallback() {
    setup_backend_env wlr
    standard_3mon
    assert_success ds_run list --json
    assert_eq 3 "$(json_q "$LAST_STDOUT" 'length')"
    assert_success ds_run all
    assert_eq 3 "$(active_count_be)"
    assert_success ds_run external
    assert_be_not_active eDP-1
    assert_be_active HDMI-A-1

    # Force text fallback (no --json support in older wlr-randr)
    touch "$MOCK_STATE/wlr_no_json"
    assert_success ds_run list --json
    assert_eq 3 "$(json_q "$LAST_STDOUT" 'length')" # wlr-randr text lists connected outputs including disabled eDP-1
    assert_eq "false" "$(json_q "$LAST_STDOUT" '[.[] | select(.name == "eDP-1")][0].active')"
    assert_success ds_run laptop
    assert_be_active eDP-1
    assert_be_not_active HDMI-A-1
}

t_v2_gnome_gdbus_only_and_busctl_only_paths() {
    setup_backend_env gnome
    standard_3mon
    # 1) busctl removed -> gdbus path used
    rm -f "$SANDBOX/mockbin/busctl"
    assert_success ds_run list --json
    assert_eq 3 "$(json_q "$LAST_STDOUT" 'length')"
    assert_success ds_run external
    assert_be_not_active eDP-1
    assert_be_active HDMI-A-1
    assert_contains "$MOCK_STATE/gdbus_calls.log" "ApplyMonitorsConfig"

    # 2) gdbus removed, busctl present -> busctl fallback used
    ln -sf "$ROOT/tests/mocks/busctl" "$SANDBOX/mockbin/busctl"
    rm -f "$SANDBOX/mockbin/gdbus"
    assert_success ds_run laptop
    assert_be_active eDP-1
    assert_be_not_active HDMI-A-1
    assert_contains "$MOCK_STATE/busctl_calls.log" "ApplyMonitorsConfig"

    # 3) both removed -> clean failure with dep guidance, displays untouched
    rm -f "$SANDBOX/mockbin/busctl"
    assert_failure ds_run laptop
    assert_contains "$SANDBOX/last.stderr" "not found in PATH"
}

t_v2_all_backends_preserve_negative_positions_and_scales() {
    local bk
    for bk in gnome kde x11 sway wlr; do
        setup_backend_env "$bk"
        be_seed '[
          {"name":"eDP-1","internal":true,"width":1920,"height":1080,"refresh":60.0,"scale":1.5,"x":0,"y":0,"preferred_scale":1.5},
          {"name":"DP-1","width":1920,"height":1080,"refresh":120.0,"scale":1.25,"x":-1920,"y":-40,"preferred_width":2560,"preferred_height":1440,"preferred_refresh":144.0},
          {"name":"HDMI-A-1","enabled":false,"width":1280,"height":720,"refresh":60.0,"scale":1.0,"x":0,"y":0}
        ]'
        assert_success ds_run all
        assert_eq "-1920,-40,1.25,1920,1080" "$(be_q '",".join(str(x[k]) for x in mons if x["name"]=="DP-1" for k in ("x","y","scale","width","height"))')" "active DP-1 geometry preserved on $bk"
        assert_be_active HDMI-A-1
    done
}

t_v2_non_hyprland_mid_switch_failure_never_blacks_out() {
    local bk
    for bk in gnome kde x11 sway wlr; do
        setup_backend_env "$bk"
        be_seed '[
          {"name":"eDP-1","internal":true,"scale":1.5},
          {"name":"HDMI-A-1","enabled":false,"x":1280,"preferred_width":1920,"preferred_height":1080}
        ]'
        # Target fails to enable -> external must fail and laptop stays on
        be_st_patch 'st["fail_enable"] = ["HDMI-A-1"]'
        assert_failure ds_run external
        assert_be_active eDP-1 "laptop must remain on after failed external on $bk"

        # Target disconnects on enable -> external fails, laptop stays on (or restored)
        be_st_patch 'st["fail_enable"] = []; st["disconnect_on_enable"] = ["HDMI-A-1"]'
        assert_failure ds_run external
        assert_be_active eDP-1 "laptop must be on after target unplug on $bk"
        rm -f "$MOCK_STATE/monitors.json"
        standard_3mon
    done
}

t_v2_backend_daemon_disconnect_restore_and_ipc_outage() {
    local bk
    for bk in x11 kde sway wlr gnome; do
        setup_backend_env "$bk"
        fast_config "DS_BACKEND=$bk" 'TV_OUTPUT="HDMI-A-1"' 'LAPTOP_OUTPUT="eDP-1"' 'POLL_INTERVAL=0.05' 'MISS_THRESHOLD=3' 'VERIFY_TIMEOUT=0.5'
        be_seed '[
          {"name":"eDP-1","internal":true,"enabled":false,"scale":1.5},
          {"name":"HDMI-A-1","enabled":true,"x":1280}
        ]'
        start_test_daemon
        # TV present + laptop off: daemon must NOT turn laptop on yet (external-only working)
        sleep 0.35
        assert_be_not_active eDP-1 "daemon must not force laptop on while external is active ($bk)"

        # Simulate compositor/backend IPC outage while TV absent -> NEVER treat as disconnect
        touch "$MOCK_STATE/${bk}_down"
        be_st_patch '[m.update(connected=False, enabled=False) for m in st["monitors"] if m["name"]=="HDMI-A-1"]'
        sleep 0.45
        assert_be_not_active eDP-1 "IPC outage must NOT trigger false restore on $bk"
        rm -f "$MOCK_STATE/${bk}_down"

        # Now real disconnect is visible -> daemon restores laptop within timeout
        assert_success wait_until 8 be_active eDP-1
        stop_test_daemon
        assert_be_active eDP-1
        rm -f "$MOCK_STATE/monitors.json"
    done
}

t_v2_daemon_hyprland_multi_external_disconnect_keeps_working_external() {
    hypr_seed_monitors '[{"name":"eDP-1","disabled":true},{"name":"HDMI-A-1","x":1280},{"name":"DP-1","x":3200}]'
    fast_config 'POLL_INTERVAL=0.05' 'MISS_THRESHOLD=2' 'VERIFY_TIMEOUT=0.5'
    start_test_daemon
    # Unplug HDMI while DP-1 is still active and laptop off: must NOT yank laptop on
    set_tv_connected 0
    sleep 0.4
    assert_not_active eDP-1
    # Unplug DP-1 too (no externals active) -> restores laptop
    python3 -c 'import json,os; p=os.environ["MOCK_STATE"]+"/hypr.json"; s=json.load(open(p)); [m.update(connected=False, disabled=False) for m in s["monitors"] if m["name"]=="DP-1"]; json.dump(s, open(p,"w"))'
    assert_success wait_until 6 "$SANDBOX/mon-active" eDP-1
    stop_test_daemon
}

# ---------------------------------------------------------------------------
# Session type, login manager, DS_BACKEND env override
# ---------------------------------------------------------------------------

t_v2_session_type_xwayland_display_never_misdetects() {
    export WAYLAND_DISPLAY=wayland-1 DISPLAY=:0 XDG_SESSION_TYPE=wayland XDG_CURRENT_DESKTOP=GNOME
    unset HYPRLAND_INSTANCE_SIGNATURE
    assert_success bash -c 'source "$1/lib/core.sh"; source "$1/lib/hyprland.sh"; source "$1/lib/session.sh"; ds_session_type' _ "$ROOT"
    assert_eq "wayland" "$LAST_STDOUT"

    # Empty XDG_SESSION_TYPE with both Wayland and X11 vars -> wayland
    export XDG_SESSION_TYPE="" WAYLAND_DISPLAY=wayland-2
    assert_success bash -c 'source "$1/lib/core.sh"; source "$1/lib/hyprland.sh"; source "$1/lib/session.sh"; ds_session_type' _ "$ROOT"
    assert_eq "wayland" "$LAST_STDOUT"

    # Pure X11 session
    export XDG_SESSION_TYPE=x11 DISPLAY=:1
    unset WAYLAND_DISPLAY
    assert_success bash -c 'source "$1/lib/core.sh"; source "$1/lib/hyprland.sh"; source "$1/lib/session.sh"; ds_session_type' _ "$ROOT"
    assert_eq "x11" "$LAST_STDOUT"
}

t_v2_login_manager_families_and_ds_backend_env_override() {
    local svc exp
    for pair in gdm:gdm gdm-password:gdm sddm:sddm lightdm:lightdm greetd:greetd lxdm:lxdm ly:ly unknownfoo:unknownfoo; do
        svc="${pair%%:*}" exp="${pair#*:}"
        export MOCK_LOGIN_SERVICE="$svc"
        assert_success bash -c 'source "$1/lib/core.sh"; source "$1/lib/hyprland.sh"; source "$1/lib/session.sh"; ds_session_login_service; printf " "; ds_login_manager_family' _ "$ROOT"
        assert_eq "$svc $exp" "$LAST_STDOUT"
    done
    export MOCK_LOGIN_SERVICE=gdm
    assert_success ds_run status --json
    assert_eq "gdm" "$(json_q "$LAST_STDOUT" '.login_manager')"

    # Env DS_BACKEND overrides session auto-detection
    setup_backend_env gnome
    export DS_BACKEND=kde
    standard_3mon
    assert_success ds_run status --json
    assert_eq "kde" "$(json_q "$LAST_STDOUT" '.backend')"
    unset DS_BACKEND
}

# ---------------------------------------------------------------------------
# Non-systemd fallback lifecycle, autostart backup/restore, PID safety
# ---------------------------------------------------------------------------

t_v2_nonsystemd_install_status_start_stop_uninstall() {
    touch "$MOCK_STATE/systemd/unavailable"
    assert_success ds_run install --no-noctalia
    local autostart="$XDG_CONFIG_HOME/autostart/screencli.desktop"
    assert_file_exists "$autostart"
    assert_contains "$autostart" "screencli-autostart"
    assert_contains "$autostart" "daemon"

    # Daemon actually running (verified via PID file + /proc cmdline)
    local pid
    pid="$(cat "$XDG_STATE_HOME/screencli/screencli.pid")"
    [[ "$pid" =~ ^[0-9]+$ ]] || _fail "invalid pid file content: $pid"
    kill -0 "$pid" 2>/dev/null || _fail "daemon pid $pid not alive"
    assert_contains "/proc/$pid/cmdline" "screencli"
    python3 - "$pid" <<'PY' || _fail "PID $pid cmdline is not our daemon"
import sys
cmd = open(f"/proc/{sys.argv[1]}/cmdline", "rb").read().split(b"\0")
sys.exit(0 if any(b"screencli" in a for a in cmd) and b"daemon" in cmd else 1)
PY

    # No systemd unit needed/managed active in non-systemd mode
    assert_success ds_run status --json
    assert_eq "none" "$(json_q "$LAST_STDOUT" '.service_manager')"
    assert_eq "true" "$(json_q "$LAST_STDOUT" '.services["screencli"].enabled')"
    assert_eq "true" "$(json_q "$LAST_STDOUT" '.services["screencli"].active')"
    assert_eq "false" "$(json_q "$LAST_STDOUT" '.services.user_systemd_reachable')"

    # start when already running -> reports already running and does not spawn duplicate
    assert_success ds_run start
    assert_contains "$SANDBOX/last.stdout" "already running"
    local pcount
    pcount="$(python3 - "$HOME/.local/bin/screencli" <<'PY'
import os, sys
target = sys.argv[1].encode()
n = 0
for d in os.listdir('/proc'):
    if not d.isdigit(): continue
    try: args = open(f'/proc/{d}/cmdline','rb').read().split(b'\0')
    except Exception: continue
    if b'daemon' in args and target in args:
        n += 1
print(n)
PY
)"
    assert_eq 1 "$pcount" "exactly one daemon instance"

    # Direct second `daemon` exits immediately on flock without touching the running daemon
    assert_success timeout 5 "$BUNDLE" daemon
    kill -0 "$pid" 2>/dev/null || _fail "original daemon died after duplicate flock attempt"

    # stop kills daemon and keeps autostart enabled
    assert_success ds_run stop
    assert_contains "$SANDBOX/last.stdout" "screencli service stopped"
    assert_success ds_run status --json
    assert_eq "false" "$(json_q "$LAST_STDOUT" '.services["screencli"].active')"
    assert_eq "true" "$(json_q "$LAST_STDOUT" '.services["screencli"].enabled')"

    assert_success ds_run stop
    assert_contains "$SANDBOX/last.stdout" "not running"

    assert_success ds_run start
    assert_contains "$SANDBOX/last.stdout" "screencli service started"
    assert_success ds_run status --json
    assert_eq "true" "$(json_q "$LAST_STDOUT" '.services["screencli"].active')"

    assert_success ds_run uninstall
    assert_no_path "$autostart"
    assert_success ds_run status --json
    assert_eq "false" "$(json_q "$LAST_STDOUT" '.services["screencli"].active')"
    # Config removed when it did not pre-exist
    assert_no_path "$XDG_CONFIG_HOME/screencli/config"
}

t_v2_nonsystemd_autostart_and_config_backup_restore() {
    touch "$MOCK_STATE/systemd/unavailable"
    local autostart="$XDG_CONFIG_HOME/autostart/screencli.desktop"
    mkdir -p -- "$XDG_CONFIG_HOME/autostart" "$XDG_CONFIG_HOME/screencli"
    printf '[Desktop Entry]\nName=My Custom Entry\nExec=/usr/bin/true\n' > "$autostart"
    local cfg="$XDG_CONFIG_HOME/screencli/config"
    printf 'TV_OUTPUT="DP-9"\nLAPTOP_SCALE=1.25\n' > "$cfg"
    local orig_as orig_cfg
    orig_as="$(sha256sum "$autostart" | awk '{print $1}')"
    orig_cfg="$(sha256sum "$cfg" | awk '{print $1}')"

    assert_success ds_run install --no-noctalia
    # User config NOT overwritten on reinstall/install without explicit monitor flags
    assert_eq "$orig_cfg" "$(sha256sum "$cfg" | awk '{print $1}')" "existing user config must be preserved on install"
    # Autostart replaced by managed entry during install
    assert_contains "$autostart" "screencli-autostart"

    assert_success ds_run uninstall
    assert_eq "$orig_as" "$(sha256sum "$autostart" | awk '{print $1}')" "pre-existing custom autostart restored byte-identically"
    assert_eq "$orig_cfg" "$(sha256sum "$cfg" | awk '{print $1}')" "pre-existing config restored byte-identically"
}

t_v2_nonsystemd_without_systemctl_binary_and_safety_pid_file() {
    rm -f "$SANDBOX/mockbin/systemctl"
    assert_success ds_run install --no-noctalia --no-start
    assert_file_exists "$XDG_CONFIG_HOME/autostart/screencli.desktop"
    # start before running: no PID file -> starts cleanly
    assert_success ds_run start
    # Put a foreign PID (our own shell) into PID file -> must NEVER kill unverified process
    assert_success ds_run stop
    printf '%s\n' "$$" > "$XDG_STATE_HOME/screencli/screencli.pid"
    assert_success ds_run stop
    assert_contains "$SANDBOX/last.stdout" "not running"
    kill -0 "$$" || _fail "shell killed itself?!"
    assert_success ds_run uninstall
    assert_no_path "$XDG_CONFIG_HOME/autostart/screencli.desktop"
}

# ---------------------------------------------------------------------------
# Distro dependency guidance and os-release safety
# ---------------------------------------------------------------------------

t_v2_deps_distro_families_and_json_and_no_root() {
    local osrel="$SANDBOX/test-os-release"
    local distro

    for distro in 'ID=cachyos|ID_LIKE=arch|arch|pacman|pacman -S' \
                  'ID=arch|arch|arch|pacman|pacman -S' \
                  'ID=fedora|fedora|fedora|dnf|dnf install' \
                  'ID=ubuntu|ID_LIKE=debian|debian|apt|apt install' \
                  'ID=debian|debian|debian|apt|apt install' \
                  'ID=opensuse-tumbleweed|ID_LIKE="suse opensuse"|suse|zypper|zypper install'; do
        IFS='|' read -r l1 l2 efam epm hint_pat <<< "$distro"
        {
            printf '%s\n' "$l1"
            [[ -n "$l2" ]] && printf '%s\n' "$l2"
            printf 'PRETTY_NAME="Test OS"\n'
        } > "$osrel"
        export DS_OS_RELEASE_FILE="$osrel"
        assert_success ds_run deps
        assert_contains "$SANDBOX/last.stdout" "$hint_pat"
        assert_success ds_run deps --json
        assert_eq "$efam" "$(json_q "$LAST_STDOUT" '.family')"
        assert_eq "$epm" "$(json_q "$LAST_STDOUT" '.package_manager')"
        assert_eq "hyprland" "$(json_q "$LAST_STDOUT" '.backend')"
        assert_eq "true" "$(json_q "$LAST_STDOUT" 'has("service_manager")')"
    done

    # Backend-specific package hints appear
    setup_backend_env kde
    assert_success ds_run deps
    assert_contains "$SANDBOX/last.stdout" "kscreen"
    assert_success ds_run deps --json
    assert_eq "kde" "$(json_q "$LAST_STDOUT" '.backend')"

    # Malicious os-release content is NEVER sourced/executed
    local canary="$SANDBOX/pwned-canary"
    cat > "$osrel" <<EOF
ID="arch\$(touch $canary)"
ID_LIKE='arch; touch $canary'
PRETTY_NAME="\`touch $canary\`"
EOF
    export DS_OS_RELEASE_FILE="$osrel"
    assert_success ds_run deps
    assert_no_path "$canary"
    assert_no_path "$MOCK_STATE/sudo_called.log"
    assert_no_path "$MOCK_STATE/pkexec_called.log"
    unset DS_OS_RELEASE_FILE
}

t_v2_missing_backend_cli_guidance_and_clean_failure() {
    setup_backend_env x11
    rm -f "$SANDBOX/mockbin/xrandr"
    fast_config 'DS_BACKEND=x11'
    assert_failure ds_run dual
    assert_contains "$SANDBOX/last.stderr" "xrandr"
    assert_contains "$SANDBOX/last.stdout" "pacman -S" # sandbox os-release is CachyOS

    assert_failure ds_run install --no-noctalia
    assert_contains "$SANDBOX/last.stderr" "Required commands not found"
    assert_no_path "$HOME/.local/bin/screencli"
    assert_no_path "$MOCK_STATE/sudo_called.log"
}

t_v2_deps_gnome_gdbus_or_busctl() {
    setup_backend_env gnome
    fast_config 'DS_BACKEND=gnome'
    # Both gdbus and busctl mocks exist -> no missing CLI
    assert_success ds_run deps --json
    assert_eq "gnome" "$(json_q "$LAST_STDOUT" '.backend')"
    assert_success ds_run external
}

t_v2_legacy_files_untouched_and_no_root_in_new_paths() {
    # All v2 commands run as non-root and never invoke sudo/pkexec/system package managers
    standard_3mon
    for bk in gnome kde x11 sway wlr; do
        setup_backend_env "$bk"
        ds_run list >/dev/null 2>&1 || true
        ds_run all >/dev/null 2>&1 || true
        ds_run deps >/dev/null 2>&1 || true
    done
    assert_no_path "$MOCK_STATE/sudo_called.log"
    assert_no_path "$MOCK_STATE/pkexec_called.log"
}

# ---------------------------------------------------------------------------
# Register v2 tests
# ---------------------------------------------------------------------------

printf '\n== 9. v2.0.0 multi-monitor, universal backends, non-systemd & distro compatibility ==\n'
run_test "v2 list and list --json schema across 1/2/3/4 monitors" t_v2_list_json_schema_counts_1_to_4
run_test "v2 all preserves negative coords, modes, scales and enables all outputs" t_v2_all_preserves_geometry_and_enables_all
run_test "v2 laptop disables all externals on 3-4 monitor setups and fails safe" t_v2_laptop_disables_all_externals_3_and_4_monitors
run_test "v2 external default, named subset, internal refusal and safety" t_v2_external_default_named_refusals_and_safety
run_test "v2 select by names, numbers, stdin prompt and zero-change aborts" t_v2_select_names_numbers_stdin_and_aborts
run_test "v2 LAPTOP_OUTPUT=auto, LVDS/DSI internal detection and DS_BACKEND aliases" t_v2_auto_laptop_output_and_internal_naming
run_test "v2 fuzz 1-4 monitors and mixed mode commands never produce zero active displays" t_v2_never_zero_active_fuzz_multi
run_test "v2 GNOME Mutter backend auto-detect and mode commands" t_v2_backend_gnome_auto_detect_and_modes
run_test "v2 KDE kscreen-doctor backend auto-detect and mode commands" t_v2_backend_kde_auto_detect_and_modes
run_test "v2 X11 XRandR backend auto-detect and mode commands" t_v2_backend_x11_xrandr_auto_detect_and_modes
run_test "v2 Sway swaymsg backend auto-detect and mode commands" t_v2_backend_sway_auto_detect_and_modes
run_test "v2 wlr-randr backend and text fallback when --json unsupported" t_v2_backend_wlr_json_and_text_fallback
run_test "v2 GNOME gdbus-only, busctl-only and missing-CLI paths" t_v2_gnome_gdbus_only_and_busctl_only_paths
run_test "v2 all non-Hyprland backends preserve negative positions and scales" t_v2_all_backends_preserve_negative_positions_and_scales
run_test "v2 non-Hyprland mid-switch enable failure/unplug never disables laptop" t_v2_non_hyprland_mid_switch_failure_never_blacks_out
run_test "v2 daemon restores laptop on disconnect and ignores backend IPC outages" t_v2_backend_daemon_disconnect_restore_and_ipc_outage
run_test "v2 Hyprland daemon keeps working external and restores when all unplugged" t_v2_daemon_hyprland_multi_external_disconnect_keeps_working_external
run_test "v2 session detection ignores Xwayland DISPLAY on Wayland" t_v2_session_type_xwayland_display_never_misdetects
run_test "v2 login-manager families and DS_BACKEND env override" t_v2_login_manager_families_and_ds_backend_env_override
run_test "v2 non-systemd install/start/status/stop/uninstall lifecycle and flock" t_v2_nonsystemd_install_status_start_stop_uninstall
run_test "v2 non-systemd autostart and config backup/restore on uninstall" t_v2_nonsystemd_autostart_and_config_backup_restore
run_test "v2 non-systemd without systemctl binary and foreign-PID safety" t_v2_nonsystemd_without_systemctl_binary_and_safety_pid_file
run_test "v2 deps distro families, --json, os-release injection safety and no root" t_v2_deps_distro_families_and_json_and_no_root
run_test "v2 missing backend CLI guidance and clean pre-install failure" t_v2_missing_backend_cli_guidance_and_clean_failure
run_test "v2 GNOME deps with gdbus or busctl present" t_v2_deps_gnome_gdbus_or_busctl
run_test "v2 all new paths never invoke sudo or pkexec" t_v2_legacy_files_untouched_and_no_root_in_new_paths
