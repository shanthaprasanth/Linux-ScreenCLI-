# shellcheck shell=bash
# lib/status.sh — `status` (human / --json) and `test` (mocked self-tests + diagnostics + optional live).

ds_current_mode_label() {
    # Uses active monitor list; sets DS_MODE_LABEL and DS_MODE_DETAIL
    local active_json="$1"
    local lap_name="$LAPTOP_OUTPUT"
    if [[ "$lap_name" == "auto" ]]; then
        lap_name="$(ds_laptop_target)"
    fi
    local lap=0 tv_name="" tv=0
    if ds_json_has_monitor "$active_json" "$lap_name"; then lap=1; fi
    if [[ "$TV_OUTPUT" == "auto" ]]; then
        tv_name="$(jq -r --arg lap "$LAPTOP_OUTPUT" '[.[] | select(.name != $lap and (.name | test("^(eDP|LVDS|DSI)-?[0-9]*$") | not)) | .name] | first // empty' <<< "$active_json" 2>/dev/null || true)"
    else
        tv_name="$TV_OUTPUT"
    fi
    if [[ -n "$tv_name" ]] && ds_json_has_monitor "$active_json" "$tv_name"; then tv=1; fi

    if (( lap == 1 && tv == 1 )); then
        DS_MODE_LABEL="dual"
        DS_MODE_DETAIL="Both $lap_name and $tv_name are active."
    elif (( lap == 0 && tv == 1 )); then
        DS_MODE_LABEL="tv-only"
        DS_MODE_DETAIL="Only TV ($tv_name) is active ($lap_name disabled)."
    elif (( lap == 1 && tv == 0 )); then
        DS_MODE_LABEL="laptop-only"
        DS_MODE_DETAIL="$lap_name is active; TV ($TV_OUTPUT) is not active."
    else
        DS_MODE_LABEL="none"
        DS_MODE_DETAIL="No known outputs appear active."
    fi
}

ds_noctalia_current_action_value() {
    python3 - "$(ds_noctalia_config_file)" "$(ds_noctalia_settings_file)" "$NOCTALIA_WIDGET" 2>/dev/null <<'PY' || printf ''
import sys, json, os, tomllib

def merge(a, b):
    out = dict(a)
    for k, v in b.items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = merge(out[k], v)
        else:
            out[k] = v
    return out

merged = {}
for p in sys.argv[1:3]:
    if os.path.exists(p):
        with open(p, 'rb') as f:
            merged = merge(merged, tomllib.load(f))
val = merged.get('widget', {}).get(sys.argv[3], {}).get('actions', {}).get('left', '')
if isinstance(val, str):
    print(val)
PY
}

ds_session_login_info() {
    # Best-effort read-only login session info from loginctl (Service=, Type=, Desktop=).
    if ! command -v loginctl >/dev/null 2>&1; then
        return 0
    fi
    local sid="${XDG_SESSION_ID:-}"
    if [[ -z "$sid" ]] && [[ "$(loginctl list-sessions --no-legend 2>/dev/null | wc -l)" == "1" ]]; then
        sid="$(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1; exit}')"
    fi
    [[ -n "$sid" ]] || return 0
    loginctl show-session "$sid" -p Service -p Type -p Desktop -p Class 2>/dev/null || true
}

ds_cmd_status() {
    local json=0
    while (( $# > 0 )); do
        case "$1" in
            --json) json=1; shift ;;
            -h|--help) ds_out "Usage: screencli status [--json]"; return 0 ;;
            *) ds_error "Unknown option for status: $1"; return 2 ;;
        esac
    done

    local bin_path cfg_file installed=0 cfg_exists=0 cfg_valid=1
    bin_path="$(ds_bin_path)"
    cfg_file="$(ds_config_read_path)"
    [[ -x "$bin_path" ]] && installed=1
    [[ -f "$cfg_file" ]] && cfg_exists=1
    if ! ds_load_config; then
        cfg_valid=0
        ds_config_defaults
        return 1
    fi

    local session_desktop session_info hypr_ok=0 backend_name backend_ok=0 session_type_guess
    session_desktop="$(ds_session_desktop)"
    session_info="$(ds_session_login_info)"
    backend_name="$(ds_backend_name)"
    session_type_guess="$(ds_session_type)"
    local active_json="" active_names="" monitors_json="[]" all_monitors_json=""

    if ds_hyprland_reachable; then
        hypr_ok=1
    fi
    if ds_backend_reachable "$backend_name"; then
        backend_ok=1
        active_json="$(ds_monitors_active_json 2>/dev/null || true)"
        all_monitors_json="$(ds_monitors_all_json 2>/dev/null || true)"
        if [[ -n "$active_json" ]]; then
            active_names="$(jq -r '[.[] | .name + "(" + (.width|tostring) + "x" + (.height|tostring) + ")" ] | join(", ")' <<< "$active_json" 2>/dev/null || true)"
            ds_current_mode_label "$active_json"
        else
            DS_MODE_LABEL="unknown" DS_MODE_DETAIL="Could not parse active monitor list."
        fi
        if [[ -n "$all_monitors_json" ]]; then
            monitors_json="$(ds_monitors_summary_json "$all_monitors_json" "$(ds_laptop_target)")" || monitors_json="[]"
        fi
    else
        DS_MODE_LABEL="unavailable" DS_MODE_DETAIL="Display backend ($backend_name) is not reachable from this environment."
    fi

    local tv_connected=0 tv_state="not-connected"
    if (( backend_ok == 1 )); then
        if ds_tv_connected_info "$TV_OUTPUT"; then
            tv_connected=1
            if ds_monitor_is_active "$DS_TV_RESOLVED"; then
                tv_state="active"
            else
                tv_state="connected-disabled"
            fi
        fi
    fi

    local name legacy_name
    name="$(ds_service_name)"
    legacy_name="$(ds_legacy_service_name)"
    local svc_en=0 svc_act=0 leg_en=0 leg_act=0 userd_ok=0
    if ds_user_systemd_available; then
        userd_ok=1
        ds_service_is_enabled "$name" && svc_en=1
        ds_service_is_active "$name" && svc_act=1
        ds_service_is_enabled "$legacy_name" && leg_en=1
        ds_service_is_active "$legacy_name" && leg_act=1
    else
        ds_autostart_is_enabled && svc_en=1
        ds_nonsystemd_is_active && svc_act=1
    fi
    local svc_mgr
    svc_mgr="$(ds_service_manager)"

    local noc_installed=0 noc_action=""
    ds_noctalia_is_installed && noc_installed=1
    if command -v python3 >/dev/null 2>&1; then
        noc_action="$(ds_noctalia_current_action_value)"
    fi

    local session_service session_type session_class
    session_service="$(sed -n 's/^Service=//p' <<< "$session_info" | head -n 1)"
    session_type="$(sed -n 's/^Type=//p' <<< "$session_info" | head -n 1)"
    session_class="$(sed -n 's/^Class=//p' <<< "$session_info" | head -n 1)"

    if (( json == 1 )); then
        jq -n \
            --arg version "$DS_VERSION" \
            --argjson installed "$installed" \
            --arg bin "$bin_path" \
            --arg cfg "$cfg_file" \
            --argjson cfg_exists "$cfg_exists" \
            --argjson cfg_valid "$cfg_valid" \
            --arg tv_output "$TV_OUTPUT" \
            --arg lap_output "$LAPTOP_OUTPUT" \
            --arg poll "$POLL_INTERVAL" \
            --arg misses "$MISS_THRESHOLD" \
            --arg backend "$backend_name"             --argjson backend_reachable "$backend_ok"             --arg svc_mgr "$svc_mgr"             --arg lm_family "$(ds_login_manager_family "${session_service:-}")"             --arg stype_guess "$session_type_guess"             --argjson monitors "$monitors_json"             --arg desktop "$session_desktop" \
            --arg service "${session_service:-}" \
            --arg stype "${session_type:-}" \
            --arg sclass "${session_class:-}" \
            --argjson hypr_reachable "$hypr_ok" \
            --arg active_names "$active_names" \
            --arg mode "$DS_MODE_LABEL" \
            --arg mode_detail "$DS_MODE_DETAIL" \
            --argjson tv_connected "$tv_connected" \
            --arg tv_state "$tv_state" \
            --argjson user_systemd "$userd_ok" \
            --argjson svc_enabled "$svc_en" \
            --argjson svc_active "$svc_act" \
            --argjson legacy_enabled "$leg_en" \
            --argjson legacy_active "$leg_act" \
            --argjson noc_installed "$noc_installed" \
            --arg noc_action "$noc_action" \
            '{
                version: $version,
                installed: ($installed == 1),
                bin_path: $bin,
                config: { path: $cfg, exists: ($cfg_exists == 1), valid: ($cfg_valid == 1), tv_output: $tv_output, laptop_output: $lap_output, poll_interval: $poll, miss_threshold: $misses },
                backend: $backend,
                backend_reachable: ($backend_reachable == 1),
                service_manager: $svc_mgr,
                login_manager: $lm_family,
                session: { desktop: $desktop, login_service: $service, login_manager_family: $lm_family, type: $stype, session_type: $stype_guess, class: $sclass },
                hyprland: { reachable: ($hypr_reachable == 1), active_monitors: $active_names, mode: $mode, mode_detail: $mode_detail, tv_connected: ($tv_connected == 1), tv_state: $tv_state },
                monitors: $monitors,
                services: { user_systemd_reachable: ($user_systemd == 1), manager: $svc_mgr, "screencli": { enabled: ($svc_enabled == 1), active: ($svc_active == 1) }, "display-switch": { enabled: ($svc_enabled == 1), active: ($svc_active == 1) }, "tv-display-fallback": { enabled: ($legacy_enabled == 1), active: ($legacy_active == 1) } },
                noctalia: { detected: ($noc_installed == 1), widget_action: $noc_action }
            }'
        return 0
    fi

    ds_out "ScreenCLI $DS_VERSION"
    ds_out "==============="
    printf 'Installed        : %s' "$([[ $installed == 1 ]] && printf yes || printf 'no (binary not found at '"$bin_path"')')"
    printf '\n'
    printf 'Config           : %s (%s)\n' "$cfg_file" "$(if (( cfg_exists == 0 )); then printf 'not created yet — using built-in defaults'; elif (( cfg_valid == 1 )); then printf 'valid'; else printf 'INVALID'; fi)"
    printf '  TV output      : %s\n' "$TV_OUTPUT"
    printf '  Laptop output  : %s (scale %s)\n' "$LAPTOP_OUTPUT" "$LAPTOP_SCALE"
    printf '  Fallback timing: poll %ss, %s consecutive misses\n' "$POLL_INTERVAL" "$MISS_THRESHOLD"
    ds_out ""
    ds_out "Session"
    printf '  Desktop        : %s\n' "$session_desktop"
    printf '  Login manager  : %s (family=%s, type=%s, class=%s)\n' "${session_service:-unknown}" "$(ds_login_manager_family "${session_service:-}")" "${session_type:-unknown}" "${session_class:-unknown}"
    ds_out "Display backend: $backend_name (session type: $session_type_guess)"
    if (( backend_ok == 1 )); then
        printf '  Reachable      : yes\n'
        printf '  Active outputs : %s\n' "$active_names"
        printf '  Current mode   : %s — %s\n' "$DS_MODE_LABEL" "$DS_MODE_DETAIL"
        printf '  TV (%s)  : %s\n' "$TV_OUTPUT" "$tv_state"
    else
        printf '  Reachable      : no (run inside your graphical session for live monitor info)\n'
    fi
    ds_out "Services (manager: $svc_mgr)"
    if (( userd_ok == 0 )); then
        ds_out "  User manager   : unreachable (using non-systemd autostart + PID file)"
        printf '  %-22s : enabled=%s, active=%s\n' "$name" "$([[ $svc_en == 1 ]] && printf yes || printf no)" "$([[ $svc_act == 1 ]] && printf yes || printf no)"
    else
        printf '  %-22s : enabled=%s, active=%s\n' "$name" "$([[ $svc_en == 1 ]] && printf yes || printf no)" "$([[ $svc_act == 1 ]] && printf yes || printf no)"
        printf '  %-22s : enabled=%s, active=%s%s\n' "$legacy_name" "$([[ $leg_en == 1 ]] && printf yes || printf no)" "$([[ $leg_act == 1 ]] && printf yes || printf no)" \
            "$(if (( leg_act == 1 && svc_act == 1 )); then printf '  [WARNING: BOTH ACTIVE!]'; fi)"
    fi
    ds_out "Noctalia"
    if (( noc_installed == 0 )); then
        ds_out "  Not detected on this system."
    else
        printf '  Widget (%s): %s\n' "$NOCTALIA_WIDGET" "${noc_action:-<not configured>}"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Built-in self-tests (isolated, mocked — never touch real monitors/services)
# ---------------------------------------------------------------------------

ds_cmd_builtin_selftests() {
    local pass=0 fail=0
    local -a tests=()

    _st_lua_disable() { [[ "$(ds_lua_monitor_expr eDP-1 0)" == 'hl.monitor({ output = "eDP-1", disabled = true })' ]]; }
    _st_lua_enable_scale() { [[ "$(ds_lua_monitor_expr eDP-1 1 preferred auto 1.5)" == 'hl.monitor({ output = "eDP-1", disabled = false, mode = "preferred", position = "auto", scale = 1.5 })' ]]; }
    _st_lua_autoscale() { [[ "$(ds_lua_monitor_expr HDMI-A-1 1 preferred auto auto)" == *'scale = "auto"'* ]]; }
    _st_lua_inject_name() { ! ds_lua_monitor_expr 'eDP-1", disabled=true }); os.execute("id' 1 >/dev/null 2>&1; }
    _st_lua_inject_scale() { ! ds_lua_monitor_expr eDP-1 1 preferred auto '1.5});os.execute("id")' >/dev/null 2>&1; }
    _st_lua_inject_mode() { ! ds_lua_monitor_expr eDP-1 1 'preferred"; x=1' auto auto >/dev/null 2>&1; }

    tests+=(
        "_st_lua_disable:Lua disable rule matches legacy format"
        "_st_lua_enable_scale:Lua enable rule preserves scale 1.5"
        "_st_lua_autoscale:Lua auto scale quotes 'auto'"
        "_st_lua_inject_name:Rejects Lua injection in monitor name"
        "_st_lua_inject_scale:Rejects Lua injection in scale"
        "_st_lua_inject_mode:Rejects Lua injection in mode"
    )

    _st_cfg_no_exec() {
        local tmp rc expected
        tmp="$(mktemp -d)" || return 1
        expected="\$(touch $tmp/PWNED)"
        {
            printf 'TV_OUTPUT="HDMI-A-2" # comment\n'
            printf 'LAPTOP_SCALE=1.25\n'
            printf "TV_NAME='%s'\n" "\$(touch $tmp/PWNED)"
        } > "$tmp/config"
        DISPLAY_SWITCH_CONFIG="$tmp/config" ds_load_config >/dev/null 2>&1
        rc=$?
        if (( rc == 0 )); then
            [[ "$TV_OUTPUT" == "HDMI-A-2" && "$LAPTOP_SCALE" == "1.25" && ! -e "$tmp/PWNED" && "$TV_NAME" == "$expected" ]] || rc=1
        fi
        rm -rf "$tmp"
        return $rc
    }
    _st_cfg_bad_scale() {
        ! ( ds_config_defaults; LAPTOP_SCALE='0'; ds_validate_config >/dev/null 2>&1 )
    }
    _st_cfg_same_outputs() {
        ! ( ds_config_defaults; TV_OUTPUT="eDP-1"; LAPTOP_OUTPUT="eDP-1"; ds_validate_config >/dev/null 2>&1 )
    }
    _st_arr_add() {
        [[ "$(ds_toml_array_add_item '[ "launcher", "clock" ]' display_mode)" == '[ "launcher", "clock", "display_mode" ]' ]]
    }
    _st_arr_idempotent() {
        [[ "$(ds_toml_array_add_item '[ "launcher", "display_mode" ]' display_mode)" == '[ "launcher", "display_mode" ]' ]]
    }
    _st_arr_remove() {
        [[ "$(ds_toml_array_remove_item '[ "launcher", "display_mode", "clock" ]' display_mode)" == '[ "launcher", "clock" ]' ]]
    }
    tests+=(
        "_st_cfg_no_exec:Config parser never executes command substitution"
        "_st_cfg_bad_scale:Config rejects zero/negative scale"
        "_st_cfg_same_outputs:Config rejects TV_OUTPUT == LAPTOP_OUTPUT"
        "_st_arr_add:TOML array add appends widget"
        "_st_arr_idempotent:TOML array add is idempotent"
        "_st_arr_remove:TOML array remove removes widget"
    )

    _st_toggle_tv_absent() (
        ds_config_defaults
        local mark
        mark="$(mktemp)" || exit 1
        ds_modes_precheck() { return 0; }
        ds_tv_connected_info() { return 1; }
        ds_apply_monitor() { echo "TOUCHED" >> "$mark"; return 0; }
        ds_notify() { return 0; }
        ds_cmd_toggle >/dev/null 2>&1
        local rc=$? touched=0
        [[ -s "$mark" ]] && touched=1
        rm -f "$mark"
        [[ $rc -ne 0 && $touched -eq 0 ]]
    )
    _st_tv_only_never_black_screen() (
        ds_config_defaults
        TV_OUTPUT="HDMI-A-1"; LAPTOP_OUTPUT="eDP-1"
        local st_dir; st_dir="$(mktemp -d)" || exit 1
        # Laptop ON, TV connected but currently disabled (not active); enabling TV fails.
        echo lap_on_tv_off > "$st_dir/state"
        ds_monitor_is_active() {
            case "$1:$(cat "$st_dir/state")" in
                eDP-1:lap_on_tv_off) return 0 ;;
                *) return 1 ;;
            esac
        }
        ds_disable_laptop() { echo tv_only > "$st_dir/state"; echo disabled >> "$st_dir/calls"; return 0; }
        ds_enable_laptop() { echo lap_on_tv_off > "$st_dir/state"; return 0; }
        ds_enable_tv() { return 1; }
        ds_notify() { return 0; }
        ds_switch_tv_only "HDMI-A-1" >/dev/null 2>&1
        local rc=$?
        local ok=1
        [[ $rc -ne 0 && ! -e "$st_dir/calls" && "$(cat "$st_dir/state")" == "lap_on_tv_off" ]] && ok=0
        rm -rf "$st_dir"
        return $ok
    )
    _st_tv_disconnect_during_switch_recovers() (
        ds_config_defaults
        TV_OUTPUT="HDMI-A-1"; LAPTOP_OUTPUT="eDP-1"; VERIFY_TIMEOUT=0.5
        local st_dir; st_dir="$(mktemp -d)" || exit 1
        touch "$st_dir/lap_on" "$st_dir/tv_on"
        ds_monitor_is_active() {
            case "$1" in
                eDP-1) [[ -f "$st_dir/lap_on" ]] ;;
                HDMI-A-1) [[ -f "$st_dir/tv_on" ]] ;;
            esac
        }
        ds_disable_laptop() {
            rm -f "$st_dir/lap_on"
            # Simulate physical HDMI unplug occurring right as laptop display turns off
            rm -f "$st_dir/tv_on"
            return 0
        }
        ds_enable_laptop() { touch "$st_dir/lap_on"; return 0; }
        ds_enable_tv() { touch "$st_dir/tv_on"; return 0; }
        ds_notify() { return 0; }
        ds_switch_tv_only "HDMI-A-1" >/dev/null 2>&1
        local rc=$?
        local ok=1
        [[ $rc -ne 0 && -f "$st_dir/lap_on" ]] && ok=0
        rm -rf "$st_dir"
        return $ok
    )
    tests+=(
        "_st_toggle_tv_absent:toggle with TV absent exits nonzero and never touches outputs"
        "_st_tv_only_never_black_screen:TV-only never disables laptop when TV enable fails"
        "_st_tv_disconnect_during_switch_recovers:TV disconnect during switch immediately restores laptop"
    )

    _st_noc_toml_edit_cycle() {
        command -v python3 >/dev/null 2>&1 || return 0
        local td cfg set m ok
        td="$(mktemp -d)" || return 1
        cfg="$td/config.toml"; set="$td/settings.toml"; m="$td/manifest.json"
        cat > "$cfg" <<'EOF'
[bar.default]
start = [ "launcher", "clock" ]
thickness = 35

[widget.display_mode]
type = "custom_button"
glyph = "device-tv"
label = "TV"
tooltip = "Custom tooltip"

[widget.display_mode.actions]
left = "exec old-toggle"

[shell.launcher]
layout = "simple"
EOF
        ds_noc_py install "$m" "$cfg" "$set" display_mode default start "exec /tmp/ds toggle" >/dev/null 2>&1 || { rm -rf "$td"; return 1; }
        ds_noc_py install "$m" "$cfg" "$set" display_mode default start "exec /tmp/ds toggle" >/dev/null 2>&1 || { rm -rf "$td"; return 1; }
        ds_noc_py uninstall "$m" >/dev/null 2>&1 || { rm -rf "$td"; return 1; }
        python3 - "$cfg" >/dev/null 2>&1 <<'PY'
import sys, tomllib
with open(sys.argv[1], 'rb') as f:
    d = tomllib.load(f)
assert d['bar']['default']['start'] == ['launcher', 'clock'], d['bar']['default']['start']
assert d['bar']['default']['thickness'] == 35
assert d['widget']['display_mode']['label'] == 'TV'
assert d['widget']['display_mode']['tooltip'] == 'Custom tooltip'
assert d['widget']['display_mode']['actions']['left'] == 'exec old-toggle'
assert d['shell']['launcher']['layout'] == 'simple'
PY
        ok=$?
        rm -rf "$td"
        return $ok
    }
    tests+=( "_st_noc_toml_edit_cycle:Noctalia TOML install/reinstall/uninstall round-trip preserves user values" )

    local entry fn desc
    for entry in "${tests[@]}"; do
        fn="${entry%%:*}"
        desc="${entry#*:}"
        if ( "$fn" ) >/dev/null 2>&1; then
            pass=$((pass + 1))
            printf '  [PASS] %s\n' "$desc"
        else
            fail=$((fail + 1))
            printf '  [FAIL] %s\n' "$desc"
        fi
    done

    ds_out ""
    ds_out "Built-in self-tests: $pass passed, $fail failed."
    [[ $fail -eq 0 ]]
}

# ---------------------------------------------------------------------------
# Non-disruptive live diagnostics
# ---------------------------------------------------------------------------

ds_cmd_live_diagnostics() {
    if ! ds_load_config >/dev/null 2>&1; then
        ds_config_defaults
    fi
    local pass=0 warn=0 fail=0
    _ok()   { printf '  [OK]   %s\n' "$*"; pass=$((pass + 1)); }
    _wn()   { printf '  [WARN] %s\n' "$*"; warn=$((warn + 1)); }
    _bad()  { printf '  [FAIL] %s\n' "$*"; fail=$((fail + 1)); }

    ds_out "Live session diagnostics (read-only — never changes displays or services):"
    local bk
    bk="$(ds_backend_name)"
    if ds_backend_reachable "$bk"; then
        _ok "Display backend '$bk' reachable ($(ds_session_type) session, desktop=$(ds_session_desktop))"
        local aj allj lap
        aj="$(ds_monitors_active_json 2>/dev/null || true)"
        allj="$(ds_monitors_all_json 2>/dev/null || true)"
        if [[ -n "$aj" ]] && jq -e 'type == "array" and length >= 1' >/dev/null <<< "$aj"; then
            _ok "Active monitor list readable ($(jq 'length' <<< "$aj") active output(s))"
        else
            _bad "Active monitor list empty or invalid JSON"
        fi
        lap="$LAPTOP_OUTPUT"
        if [[ "$lap" == "auto" ]] || ! ds_json_has_monitor "$allj" "$lap"; then
            lap="$(ds_laptop_target)"
        fi
        if ds_json_has_monitor "$allj" "$lap" || ds_json_has_monitor "$aj" "$lap"; then
            _ok "Laptop display $lap found"
        else
            _bad "Laptop display ($lap) NOT found in monitors (check LAPTOP_OUTPUT in config)"
        fi
        if ds_tv_connected_info "$TV_OUTPUT"; then
            _ok "External target (${DS_TV_RESOLVED}) is connected"
        else
            _wn "External target ($TV_OUTPUT) is not connected right now (toggle/tv will refuse safely; this is fine when unplugged)"
        fi
        if [[ "$bk" == "hyprland" ]]; then
            _ok "Monitor control backend available: $(ds_detect_monitor_backend)"
        else
            _ok "Monitor control backend available: $bk"
        fi
    else
        _wn "Display backend '$bk' not reachable from this environment (expected outside an active graphical session)"
    fi

    if ds_load_config; then
        _ok "Configuration is valid ($(ds_config_path))"
    else
        _bad "Configuration failed validation"
    fi

    if command -v systemctl >/dev/null 2>&1 && ds_systemctl show-environment >/dev/null 2>&1; then
        _ok "systemd user manager reachable"
        local n lname
        n="$(ds_service_name)"; lname="$(ds_legacy_service_name)"
        if ds_service_is_active "$n"; then _ok "$n is active"; else _wn "$n is not active (start with 'screencli start')"; fi
        if ds_service_is_active "$lname"; then
            if ds_service_is_active "$n"; then
                _bad "Both legacy $lname and $n are active (duplicate fallback loops!)"
            else
                _wn "Legacy $lname is active (run 'screencli install' to migrate it)"
            fi
        else
            _ok "Legacy $lname is not running alongside ScreenCLI"
        fi
    else
        _wn "systemd user manager not reachable from this shell"
    fi

    if command -v notify-send >/dev/null 2>&1; then _ok "notify-send is available"; else _wn "notify-send not found (notifications will be skipped)"; fi
    if command -v python3 >/dev/null 2>&1; then _ok "python3 available for Noctalia TOML editing"; else _wn "python3 not found (optional Noctalia integration needs python3)"; fi

    ds_out ""
    ds_out "Live diagnostics summary: $pass OK, $warn warning(s), $fail failure(s)."
    [[ $fail -eq 0 ]]
}

# ---------------------------------------------------------------------------
# Opt-in live switching tests (--live --yes). Always restores pre-test state.
# ---------------------------------------------------------------------------

_ds_monitor_geometry() {
    # Prints "mode<TAB>pos<TAB>scale" for a connected monitor from `monitors all -j` (or nothing).
    local name="$1" j
    j="$(ds_monitors_all_json 2>/dev/null || true)"
    [[ -n "$j" ]] || return 0
    jq -r --arg n "$name" '
        [.[] | select(.name == $n)] | first // empty |
        if (.width // 0) > 0 then
            "\(.width)x\(.height)@\((.refreshRate // 60) * 1000 | round / 1000)\t\(.x // 0)x\(.y // 0)\t\(.scale // 1)"
        else empty end
    ' <<< "$j" 2>/dev/null || true
}

ds_cmd_live_switch_tests() {
    if (( ${DS_TEST_YES:-0} == 0 )); then
        ds_error "--live performs real monitor switching. Re-run with BOTH --live and --yes to confirm."
        return 1
    fi
    if ! ds_modes_precheck; then
        return 1
    fi
    if ! ds_tv_connected_info "$TV_OUTPUT"; then
        ds_error "Cannot run live switching tests: TV ($TV_OUTPUT) is not connected."
        ds_error "Connect and turn on the TV first (or run without --live for safe non-disruptive tests)."
        return 1
    fi
    local tv="$DS_TV_RESOLVED"

    local pre_lap=0 pre_tv=0
    ds_monitor_is_active "$LAPTOP_OUTPUT" && pre_lap=1
    ds_monitor_is_active "$tv" && pre_tv=1
    ds_out "Pre-test state: $LAPTOP_OUTPUT active=$pre_lap, $tv active=$pre_tv"

    local pre_geom_lap pre_geom_tv
    pre_geom_lap="$(_ds_monitor_geometry "$LAPTOP_OUTPUT")"
    pre_geom_tv="$(_ds_monitor_geometry "$tv")"

    _ds_apply_saved_geometry() {
        # $1 name, $2 enabled_before(0/1), $3 saved "mode<TAB>pos<TAB>scale" (or empty)
        local name="$1" was_on="$2" geom="$3" m p s
        if [[ -z "$geom" ]]; then
            if [[ "$was_on" == "1" ]]; then
                ds_apply_monitor "$name" 1 preferred auto auto >/dev/null 2>&1 || true
            else
                ds_apply_monitor "$name" 0 >/dev/null 2>&1 || true
            fi
            return 0
        fi
        IFS=$'\t' read -r m p s <<< "$geom"
        if [[ "$was_on" == "1" ]]; then
            ds_apply_monitor "$name" 1 "$m" "$p" "$s" >/dev/null 2>&1 || true
        else
            ds_apply_monitor "$name" 0 >/dev/null 2>&1 || true
        fi
    }

    _ds_restore_after_live_tests() {
        trap - EXIT INT TERM
        set +e
        ds_out "Restoring original display state (safety trap)..."
        # 1. Never leave laptop dark: enable laptop at safe defaults first.
        ds_apply_monitor "$LAPTOP_OUTPUT" 1 preferred auto "$LAPTOP_SCALE" >/dev/null 2>&1 || true
        # 2. Apply laptop saved geometry before TV so explicit TV position cannot push laptop away.
        _ds_apply_saved_geometry "$LAPTOP_OUTPUT" "$pre_lap" "$pre_geom_lap"
        # 3. Restore TV state/geometry (only disable TV if it was inactive AND laptop is active).
        _ds_apply_saved_geometry "$tv" "$pre_tv" "$pre_geom_tv"
        # 4. Re-assert laptop position once more; if TV is off/unavailable, guarantee laptop is active.
        _ds_apply_saved_geometry "$LAPTOP_OUTPUT" "$pre_lap" "$pre_geom_lap"
        if ! ds_monitor_is_active "$tv"; then
            ds_ensure_laptop_on >/dev/null 2>&1 || true
        elif (( pre_lap == 0 )); then
            ds_disable_laptop >/dev/null 2>&1 || true
        fi
        ds_out "Restore step finished."
    }
    trap '_ds_restore_after_live_tests' EXIT
    trap '_ds_restore_after_live_tests; exit 130' INT
    trap '_ds_restore_after_live_tests; exit 143' TERM

    local fails=0
    _state_summary() {
        local l=0 t=0
        ds_monitor_is_active "$LAPTOP_OUTPUT" && l=1
        ds_monitor_is_active "$tv" && t=1
        printf '%s active=%s, %s active=%s' "$LAPTOP_OUTPUT" "$l" "$tv" "$t"
    }
    _check_state() {
        local want_lap="$1" want_tv="$2" desc="$3"
        local l=0 t=0
        ds_monitor_is_active "$LAPTOP_OUTPUT" && l=1
        ds_monitor_is_active "$tv" && t=1
        if [[ "$l" == "$want_lap" && "$t" == "$want_tv" ]]; then
            printf '  [PASS] %s (%s)\n' "$desc" "$(_state_summary)"
            return 0
        else
            printf '  [FAIL] %s (got: %s; expected laptop=%s, tv=%s)\n' "$desc" "$(_state_summary)" "$want_lap" "$want_tv"
            fails=$((fails + 1))
            return 1
        fi
    }

    ds_out "Running live switching sequence..."
    if ds_cmd_dual >/dev/null 2>&1; then
        _check_state 1 1 "dual enables both displays" || true
    else
        printf '  [FAIL] dual command returned nonzero (%s)\n' "$(_state_summary)"
        fails=$((fails + 1))
    fi

    if ds_cmd_tv >/dev/null 2>&1; then
        _check_state 0 1 "tv disables laptop only after TV confirmed active" || true
    else
        printf '  [FAIL] tv command returned nonzero (%s)\n' "$(_state_summary)"
        fails=$((fails + 1))
        # If tv failed and left laptop off without TV on, recover immediately
        if ! ds_monitor_is_active "$tv"; then
            ds_ensure_laptop_on >/dev/null 2>&1 || true
        fi
    fi

    if ds_cmd_toggle >/dev/null 2>&1; then
        _check_state 1 1 "toggle from TV-only returns to dual" || true
    else
        printf '  [FAIL] toggle from TV-only returned nonzero (%s)\n' "$(_state_summary)"
        fails=$((fails + 1))
        if ! ds_monitor_is_active "$LAPTOP_OUTPUT"; then
            ds_ensure_laptop_on >/dev/null 2>&1 || true
        fi
    fi

    if ds_cmd_laptop >/dev/null 2>&1; then
        _check_state 1 0 "laptop mode disables TV after confirming laptop on" || true
    else
        printf '  [FAIL] laptop mode returned nonzero (%s)\n' "$(_state_summary)"
        fails=$((fails + 1))
        ds_ensure_laptop_on >/dev/null 2>&1 || true
    fi

    ds_cmd_dual >/dev/null 2>&1 || true
    _ds_restore_after_live_tests
    trap - EXIT INT TERM

    ds_out ""
    ds_out "Live switching tests complete ($fails failure(s)); original state restored."
    ds_out "Manual physical test still required: unplug HDMI cable for ~8 seconds and verify laptop turns on."
    [[ $fails -eq 0 ]]
}

ds_cmd_test() {
    local run_live=0 yes=0 selftests_only=0 run_repo_suite=0
    while (( $# > 0 )); do
        case "$1" in
            --live) run_live=1; shift ;;
            --yes) yes=1; shift ;;
            --selftests-only) selftests_only=1; shift ;;
            --repo-suite) run_repo_suite=1; shift ;;
            -h|--help)
                ds_out "Usage: screencli test [--selftests-only] [--repo-suite] [--live --yes]"
                ds_out "  Default: runs fast isolated self-tests + read-only live diagnostics (never switches displays)."
                ds_out "  --selftests-only: runs ONLY built-in isolated self-tests (no live session queries)."
                ds_out "  --repo-suite: also runs the full repository sandbox suite (tests/run-tests.sh, if present)."
                ds_out "  --live --yes: also runs real monitor switching tests (restores pre-test display state afterwards)."
                return 0 ;;
            *) ds_error "Unknown option for test: $1"; return 2 ;;
        esac
    done

    local overall_rc=0
    if ! ds_load_config >/dev/null 2>&1; then
        ds_config_defaults
    fi
    ds_out "ScreenCLI $DS_VERSION — test suite"
    ds_out ""

    if (( selftests_only == 1 )); then
        ds_out "Running built-in isolated self-tests..."
        ds_cmd_builtin_selftests || overall_rc=1
        ds_out ""
        return $overall_rc
    fi

    ds_out "Running built-in isolated self-tests..."
    ds_cmd_builtin_selftests || overall_rc=1
    ds_out ""
    # Restore configured globals cleanly after self-tests before touching live diagnostics
    if ! ds_load_config >/dev/null 2>&1; then
        ds_config_defaults
    fi

    if (( run_repo_suite == 1 )); then
        local repo_tests="" candidate
        for candidate in "$(ds_repo_root)/tests/run-tests.sh" "$(dirname -- "${DS_MAIN_SCRIPT:-$0}")/../tests/run-tests.sh"; do
            [[ "$candidate" == /tests/run-tests.sh ]] && continue
            if [[ -f "$candidate" ]]; then
                repo_tests="$(cd -- "$(dirname -- "$candidate")" && pwd)/$(basename -- "$candidate")"
                break
            fi
        done
        if [[ -n "$repo_tests" ]]; then
            # Guard against re-entrant invocation (test --repo-suite inside test --repo-suite)
            if [[ "${DS_IN_REPO_SUITE:-0}" == "1" ]]; then
                ds_error "Already running inside repository test suite; skipping recursive --repo-suite."
            else
                ds_out "Running repository test suite ($repo_tests)..."
                ds_out ""
                DS_IN_REPO_SUITE=1 bash "$repo_tests" || overall_rc=1
                ds_out ""
            fi
        else
            ds_warn "Repository test suite (tests/run-tests.sh) not found (only available in source checkout); ran built-in self-tests instead."
        fi
    fi

    ds_cmd_live_diagnostics || overall_rc=1
    ds_out ""

    if (( run_live == 1 )); then
        if ! ds_load_config >/dev/null 2>&1; then
            ds_error "Cannot run --live switching tests with invalid configuration."
            overall_rc=1
        else
            DS_TEST_YES=$yes ds_cmd_live_switch_tests || overall_rc=1
        fi
        ds_out ""
    else
        ds_out "Note: live display switching and physical HDMI unplug were not performed."
        ds_out "      Run 'screencli test --live --yes' for automated live switching (with TV connected)."
    fi

    return $overall_rc
}
