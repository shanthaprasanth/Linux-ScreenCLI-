# shellcheck shell=bash
# lib/multi.sh — multi-monitor commands: list, all, external, select, and helpers.
# Safety invariants shared with legacy modes:
#   * Never disable every display; never disable laptop without a confirmed active external target.
#   * Preserve geometry (position, resolution, refresh rate, scale) of already-active outputs.

ds_monitors_summary_json() {
    # Builds normalized, uniform summary list from current backend's monitor JSON.
    local all_json="$1" lap="$2"
    jq -c --arg lap "$lap" '
        to_entries | map(
            .key as $i | .value as $m |
            ($m.connected != false) as $conn |
            (($m.enabled != false) and (($m.disabled // false) | not) and $conn) as $act |
            ($m.refresh // $m.refreshRate // 0) as $r |
            ($m.name // "") as $n |
            (($m.internal // false) or ($n | test("^(eDP|LVDS|DSI)-?[0-9]*$"))) as $int |
            {
                index: ($i + 1),
                name: $n,
                label: (if (($m.description // "") | length) > 0 then $m.description elif (($m.label // "") | length) > 0 then $m.label else $n end),
                connected: $conn,
                active: $act,
                enabled: $act,
                internal: $int,
                role: (if $n == $lap then "laptop" elif $int then "internal" else "external" end),
                width: ($m.width // 0),
                height: ($m.height // 0),
                refresh: $r,
                mode: (if ($m.width // 0) > 0 and ($m.height // 0) > 0 then "\($m.width)x\($m.height)@\($r * 100 | round / 100)" else null end),
                x: ($m.x // 0),
                y: ($m.y // 0),
                scale: ($m.scale // 1)
            }
        )
    ' <<< "$all_json"
}

ds_cmd_list() {
    local json=0
    while (( $# > 0 )); do
        case "$1" in
            --json) json=1; shift ;;
            -h|--help) ds_out "Usage: screencli list [--json]"; return 0 ;;
            *) ds_error "Unknown option for list: $1"; return 2 ;;
        esac
    done

    ds_load_config >/dev/null 2>&1 || ds_config_defaults
    local bk
    bk="$(ds_backend_name)"
    if ! ds_backend_reachable "$bk"; then
        ds_error "Display backend '$bk' is not reachable from this session (session type: $(ds_session_type), desktop: $(ds_session_desktop))."
        ds_error "Run inside your graphical session, or set DS_BACKEND. Run 'screencli deps' for package requirements."
        return 1
    fi
    local allj
    if ! allj="$(ds_monitors_all_json)" || [[ -z "$allj" ]]; then
        ds_error "Failed to read monitor list from $bk backend."
        return 1
    fi
    local lap summary
    lap="$(ds_laptop_target)"
    summary="$(ds_monitors_summary_json "$allj" "$lap")" || return 1

    if (( json == 1 )); then
        printf '%s\n' "$summary"
        return 0
    fi

    python3 - "$summary" "$bk" "$(ds_session_type)" <<'PY'
import json, sys
items = json.loads(sys.argv[1])
bk, stype = sys.argv[2], sys.argv[3]
print(f"Monitors (backend: {bk}, session: {stype}):")
for m in items:
    state = "active" if m["active"] else ("disabled" if m["connected"] else "disconnected")
    mode = m["mode"] or "-"
    pos = f"{m['x']}x{m['y']}" if m["connected"] else "-"
    sc = ("%g" % m["scale"]) if m["connected"] else "-"
    tags = []
    if m["role"] == "laptop": tags.append("laptop")
    if m["internal"]: tags.append("internal")
    if not tags: tags.append("external")
    tag_s = ",".join(tags)
    print(f"  {m['index']}. {m['name']:<12} [{tag_s:<15}] {state:<12} {mode:<16} pos {pos:<10} scale {sc}")
PY
    return 0
}

ds_multi_build_plan() {
    # ds_multi_build_plan <all_json> <want_names_json_array> [disable_unlisted:0|1]
    # Emits desired plan for all connected monitors:
    #   * names in want_names -> enabled=true with current geometry if already active,
    #     else preferred mode and non-overlapping position to the right of active monitors.
    #   * connected monitors not in want_names -> enabled=false (if disable_unlisted=1), else omitted.
    local all_json="$1" want_json="$2" disable_unlisted="${3:-1}"
    python3 - "$all_json" "$want_json" "$disable_unlisted" <<'PY'
import json, sys
mons = json.loads(sys.argv[1])
want = set(json.loads(sys.argv[2]))
disable_unlisted = sys.argv[3] == "1"

connected = [m for m in mons if m.get("connected", True)]
by_name = {m["name"]: m for m in connected}
active = [m for m in connected if m.get("enabled", True) and not m.get("disabled", False) and m["name"] in want]

plan = []
placed_right = 0
seen = set()

def logical_right(m):
    w = m.get("width") or m.get("preferred_width") or 1920
    sc = m.get("scale") or 1.0
    return int(m.get("x", 0)) + int(round(w / sc))

# Keep active wanted monitors at their exact current positions/modes/scales
for m in active:
    plan.append({
        "name": m["name"], "enabled": True,
        "width": m.get("width"), "height": m.get("height"),
        "refresh": m.get("refresh") or m.get("refreshRate") or 60.0,
        "mode_id": m.get("mode_id") or "",
        "x": int(m.get("x", 0)), "y": int(m.get("y", 0)),
        "scale": m.get("scale") or 1.0, "transform": m.get("transform") or 0,
        "primary": bool(m.get("primary", False)),
    })
    seen.add(m["name"])
    placed_right = max(placed_right, logical_right(m))

# Newly enabled monitors placed sequentially to the right of already-placed ones
for m in connected:
    n = m["name"]
    if n not in want or n in seen:
        continue
    w = m.get("preferred_width") or m.get("width") or 1920
    h = m.get("preferred_height") or m.get("height") or 1080
    r = m.get("preferred_refresh") or m.get("refresh") or m.get("refreshRate") or 60.0
    sc = m.get("preferred_scale") or 1.0
    plan.append({
        "name": n, "enabled": True, "width": w, "height": h, "refresh": r,
        "mode_id": m.get("preferred_mode_id") or m.get("mode_id") or "",
        "x": placed_right, "y": 0, "scale": sc, "transform": m.get("transform") or 0,
        "primary": False,
    })
    placed_right += int(round(w / sc))
    seen.add(n)

if disable_unlisted:
    for m in connected:
        if m["name"] not in want:
            plan.append({"name": m["name"], "enabled": False})

# Ensure exactly one primary among enabled entries (prefer laptop/first active)
enabled_entries = [e for e in plan if e["enabled"]]
if enabled_entries and not any(e.get("primary") for e in enabled_entries):
    enabled_entries[0]["primary"] = True

print(json.dumps(plan))
PY
}

ds_monitors_restore_snapshot() {
    # Best-effort restore of previously active monitors by name using ds_apply_monitor.
    local names_json="$1" n
    for n in $(jq -r '.[]' <<< "$names_json" 2>/dev/null); do
        [[ "$n" =~ ^[A-Za-z0-9._-]+$ ]] || continue
        ds_apply_monitor "$n" 1 preferred auto auto >/dev/null 2>&1 || true
    done
}

ds_cmd_all() {
    ds_require_no_args "$@" || return $?
    ds_load_config || { ds_error "Invalid configuration."; return 1; }
    if ! ds_modes_precheck; then
        return 1
    fi
    local allj
    if ! allj="$(ds_monitors_all_json)"; then
        ds_error "Could not read connected monitors."
        return 1
    fi
    local connected_json want_json plan
    connected_json="$(jq -c '[.[] | select(.connected != false) | .name]' <<< "$allj")"
    if [[ "$(jq 'length' <<< "$connected_json")" == "0" ]]; then
        ds_error "No connected monitors found."
        return 1
    fi
    want_json="$connected_json"
    plan="$(ds_multi_build_plan "$allj" "$want_json" 0)" || return 1
    if ! ds_apply_plan_json "$plan"; then
        ds_error "Failed to enable all displays (laptop safety unchanged)."
        return 1
    fi
    local active_names
    active_names="$(jq -r '.[]' <<< "$connected_json" | tr '\n' ',' | sed 's/,$//; s/,/, /g')"
    ds_notify "All displays" "All connected displays enabled."
    ds_out "All displays mode: all connected displays ON ($active_names)."
    ds_log INFO "All mode applied ($active_names)"
    return 0
}

ds_cmd_external() {
    local json_targets=()
    while (( $# > 0 )); do
        case "$1" in
            -h|--help) ds_out "Usage: screencli external [NAME...]  (external-only mode; enables and confirms external target(s) before disabling laptop)"; return 0 ;;
            -*) ds_error "Unknown option for external: $1"; return 2 ;;
            *) json_targets+=("$1"); shift ;;
        esac
    done

    ds_load_config || { ds_error "Invalid configuration."; return 1; }
    if ! ds_modes_precheck; then
        return 1
    fi
    local allj lap
    if ! allj="$(ds_monitors_all_json)"; then
        ds_error "Could not read connected monitors."
        return 1
    fi
    lap="$(ds_laptop_target)"

    local want_json
    if (( ${#json_targets[@]} == 0 )); then
        want_json="$(ds_external_names_json "$allj")"
    else
        want_json="$(printf '%s\n' "${json_targets[@]}" | jq -R . | jq -sc 'unique')"
    fi

    local n_want
    n_want="$(jq 'length' <<< "$want_json" 2>/dev/null || printf '0')"
    if [[ ! "$n_want" =~ ^[0-9]+$ ]] || (( n_want == 0 )); then
        ds_error "No connected external monitors available. Laptop display left unchanged."
        ds_notify "Display Mode" "No external monitors connected; laptop display left unchanged."
        return 1
    fi

    # Validate every requested target BEFORE changing anything
    local t
    for t in $(jq -r '.[]' <<< "$want_json"); do
        if [[ ! "$t" =~ ^[A-Za-z0-9._-]+$ ]]; then
            ds_error "Invalid monitor name '$t'."
            return 1
        fi
        if ! jq -e --arg n "$t" 'any(.[]; .name == $n and (.connected != false))' >/dev/null 2>&1 <<< "$allj"; then
            ds_error "Requested external monitor '$t' is not connected. Nothing was changed."
            return 1
        fi
        # Refuse laptop/internal panel as external target
        local is_int
        is_int="$(jq -r --arg n "$t" '[.[] | select(.name == $n)][0] | if ((.internal // false) == true or (.name | test("^(eDP|LVDS|DSI)-?[0-9]*$"))) then "1" else "0" end' <<< "$allj")"
        if [[ "$is_int" == "1" || "$t" == "$lap" ]]; then
            ds_error "'$t' is an internal/laptop display, not an external monitor. Nothing was changed."
            return 1
        fi
    done

    # Pre-state snapshot for safe rollback
    local pre_active_json pre_active_names
    pre_active_json="$(ds_monitors_active_json 2>/dev/null || printf '[]')"
    pre_active_names="$(jq -c '[.[].name]' <<< "$pre_active_json" 2>/dev/null || printf '[]')"

    # Phase 1: build a plan that ONLY enables missing external targets and touches NO other display yet.
    local enable_only_plan
    enable_only_plan="$(ds_multi_build_plan "$allj" "$want_json" 0)" || return 1
    if ! ds_apply_plan_json "$enable_only_plan"; then
        ds_warn "One or more external targets could not be enabled. Laptop display was NOT disabled."
        ds_monitors_restore_snapshot "$pre_active_names"
    fi

    # Phase 2: confirm external target(s) active BEFORE disabling laptop
    local missing_targets=0 active_ext=0
    for t in $(jq -r '.[]' <<< "$want_json"); do
        if ds_monitor_is_active "$t"; then
            active_ext=$((active_ext + 1))
        else
            missing_targets=$((missing_targets + 1))
        fi
    done
    if (( active_ext == 0 )); then
        ds_error "No external target became active. Laptop display was NOT disabled."
        ds_notify "Display Mode" "External display could not be enabled; laptop display left unchanged."
        ds_monitors_restore_snapshot "$pre_active_names"
        return 1
    fi
    if (( missing_targets > 0 )); then
        ds_error "$missing_targets requested external monitor(s) failed to become active; refusing to disable laptop display."
        ds_monitors_restore_snapshot "$pre_active_names"
        return 1
    fi

    # Phase 3: now disable laptop/internal panel(s) (keep at least target externals active).
    local rc=0
    if [[ -n "$lap" ]] && jq -e --arg lap "$lap" 'any(.[]; .name == $lap and (.connected != false))' >/dev/null 2>&1 <<< "$allj"; then
        if ds_monitor_is_active "$lap"; then
            if ! ds_disable_laptop; then
                ds_warn "External display(s) are on, but laptop display $lap could not be disabled (all remain on — safe)."
                rc=1
            fi
        fi
    fi
    # Also disable any additional internal panels if explicitly configured different from resolved laptop
    if (( rc == 0 )); then
        local names_txt
        names_txt="$(jq -r 'join(", ")' <<< "$want_json")"
        ds_notify "External Mode" "External display(s) only ($names_txt)."
        ds_out "External mode: ${names_txt} active; laptop display ($lap) disabled."
        ds_log INFO "External-only mode applied ($names_txt active)"
        return 0
    fi
    return 1
}

ds_cmd_select() {
    while (( $# > 0 )); do
        case "$1" in
            -h|--help)
                ds_out "Usage: screencli select [NAME... | NUMBER...]"
                ds_out "  With names/numbers: switch to exactly those connected monitors active."
                ds_out "  Without arguments: interactive numbered selection (comma/space separated)."
                return 0 ;;
            --) shift; break ;;
            -*) ds_error "Unknown option for select: $1"; return 2 ;;
            *) break ;;
        esac
    done

    ds_load_config || { ds_error "Invalid configuration."; return 1; }
    if ! ds_modes_precheck; then
        return 1
    fi
    local allj lap
    if ! allj="$(ds_monitors_all_json)"; then
        ds_error "Could not read connected monitors."
        return 1
    fi
    lap="$(ds_laptop_target)"
    local summary
    summary="$(ds_monitors_summary_json "$allj" "$lap")"

    local selected_names=""
    if (( $# > 0 )); then
        local tok resolved_toks=()
        for tok in "$@"; do
            # Support comma-separated tokens too (e.g. "1,3")
            local part
            IFS=',' read -r -a _parts <<< "$tok"
            for part in "${_parts[@]}"; do
                [[ -n "$part" ]] || continue
                resolved_toks+=("$part")
            done
        done
        selected_names="$(ds_select_resolve_tokens "$summary" "${resolved_toks[@]}")" || return 1
    else
        # Interactive mode
        python3 - "$summary" <<'PY'
import json, sys
items = [m for m in json.loads(sys.argv[1]) if m["connected"]]
print("Select monitors to keep active:")
for m in items:
    mark = "active" if m["active"] else "off"
    role = "laptop" if m["role"] == "laptop" else "external"
    print(f"  {m['index']}) {m['name']} ({role}, {mark})")
PY
        ds_out "Enter monitor numbers or names separated by spaces/commas (empty input cancels):"
        local input="" input_line
        if [[ -t 0 && -r /dev/tty ]]; then
            printf 'Selection: ' > /dev/tty 2>/dev/null || true
            IFS= read -r input_line < /dev/tty || input_line=""
        else
            IFS= read -r input_line || input_line=""
        fi
        input="$(ds_trim "$input_line")"
        if [[ -z "$input" ]]; then
            ds_error "Empty selection; cancelled. No display settings were changed."
            return 1
        fi
        local -a parts=()
        local tok2
        input="${input//,/ }"
        for tok2 in $input; do parts+=("$tok2"); done
        selected_names="$(ds_select_resolve_tokens "$summary" "${parts[@]}")" || return 1
    fi

    local n_sel
    n_sel="$(jq 'length' <<< "$selected_names" 2>/dev/null || printf '0')"
    if [[ ! "$n_sel" =~ ^[0-9]+$ ]] || (( n_sel == 0 )); then
        ds_error "Empty selection; refusing to change displays."
        return 1
    fi

    local pre_active_json pre_active_names
    pre_active_json="$(ds_monitors_active_json 2>/dev/null || printf '[]')"
    pre_active_names="$(jq -c '[.[].name]' <<< "$pre_active_json" 2>/dev/null || printf '[]')"

    # Build plan with only selected connected monitors active
    local plan
    plan="$(ds_multi_build_plan "$allj" "$selected_names" 1)" || return 1

    if ! ds_apply_plan_json "$plan"; then
        ds_warn "Selection could not be fully applied; restoring previously active displays."
        ds_monitors_restore_snapshot "$pre_active_names"
        return 1
    fi

    # Post-check: every selected monitor must be active; otherwise restore previous set
    local n
    for n in $(jq -r '.[]' <<< "$selected_names"); do
        if ! ds_monitor_is_active "$n"; then
            ds_warn "Selected monitor $n is not active after switch; restoring previous display state."
            ds_monitors_restore_snapshot "$pre_active_names"
            return 1
        fi
    done
    # Never end with zero active monitors
    local cur_active
    cur_active="$(ds_monitors_active_json 2>/dev/null || printf '[]')"
    if ! jq -e 'length >= 1' >/dev/null 2>&1 <<< "$cur_active"; then
        ds_error "No displays reported active after selection; restoring laptop display."
        ds_monitors_restore_snapshot "$pre_active_names"
        ds_ensure_laptop_on >/dev/null 2>&1 || true
        return 1
    fi

    local names_txt
    names_txt="$(jq -r 'join(", ")' <<< "$selected_names")"
    ds_notify "Select Mode" "Active displays: $names_txt."
    ds_out "Select mode: $names_txt active."
    ds_log INFO "Select mode applied ($names_txt active)"
    return 0
}

ds_select_resolve_tokens() {
    # ds_select_resolve_tokens <summary_json> <token...> -> JSON array of validated unique names.
    local summary="$1"
    shift
    python3 - "$summary" "$@" <<'PY'
import json, sys
items = [m for m in json.loads(sys.argv[1]) if m["connected"]]
by_name = {m["name"]: m for m in items}
# Only allow unambiguous numeric index or exact unique name
connected_pos = {str(m["index"]): m for m in items}

out = []
seen = set()
for tok in sys.argv[2:]:
    m = None
    if tok in by_name:
        # Ensure name is unique among connected monitors
        matches = [x for x in items if x["name"] == tok]
        if len(matches) != 1:
            sys.stderr.write(f"Ambiguous monitor name '{tok}'.\n")
            sys.exit(1)
        m = by_name[tok]
    elif tok.isdigit() and tok in connected_pos:
        m = connected_pos[tok]
    else:
        sys.stderr.write(f"Unknown monitor '{tok}' (use a listed name or number).\n")
        sys.exit(1)
    if m["name"] not in seen:
        seen.add(m["name"])
        out.append(m["name"])

if not out:
    sys.stderr.write("Empty selection.\n")
    sys.exit(1)
print(json.dumps(out))
PY
}
