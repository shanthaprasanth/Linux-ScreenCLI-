# shellcheck shell=bash
# lib/hyprland.sh — safe Hyprland session detection, IPC wrappers and monitor control.
# Functions only at top level. No monitor changes happen unless a function is called.

ds_runtime_dir() {
    printf '%s' "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
}

ds_hyprctl() {
    # Wrapper around hyprctl with recovery from stale/unset HYPRLAND_INSTANCE_SIGNATURE.
    # Hyprland 0.57 requires a valid HYPRLAND_INSTANCE_SIGNATURE; systemd user services
    # can retain an old signature if Hyprland restarts. On failure, find live sockets.
    if [[ -z "${XDG_RUNTIME_DIR:-}" ]]; then
        XDG_RUNTIME_DIR="/run/user/$(id -u)"
        export XDG_RUNTIME_DIR
    fi
    if ! command -v hyprctl >/dev/null 2>&1; then
        return 1
    fi

    local out
    if out="$(hyprctl "$@" 2>/dev/null)"; then
        printf '%s' "$out"
        return 0
    fi

    local hypr_dir sock his cand sorted
    hypr_dir="$(ds_runtime_dir)/hypr"
    [[ -d "$hypr_dir" ]] || return 1

    sorted="$(
        for sock in "$hypr_dir"/*/.socket.sock; do
            [[ -S "$sock" ]] || continue
            printf '%s %s\n' "$(stat -c %Y "$(dirname -- "$sock")" 2>/dev/null || printf '0')" "$sock"
        done | sort -rn | cut -d' ' -f2-
    )"

    while IFS= read -r sock; do
        [[ -n "$sock" ]] || continue
        his="$(basename "$(dirname -- "$sock")")"
        if cand="$(HYPRLAND_INSTANCE_SIGNATURE="$his" hyprctl "$@" 2>/dev/null)"; then
            HYPRLAND_INSTANCE_SIGNATURE="$his"
            export HYPRLAND_INSTANCE_SIGNATURE
            printf '%s' "$cand"
            return 0
        fi
    done <<< "$sorted"
    return 1
}

ds_hypr_monitors_active_json() {
    local out
    if ! out="$(ds_hyprctl monitors -j)"; then
        return 1
    fi
    if [[ -z "$out" ]] || ! jq -e 'type == "array"' >/dev/null 2>&1 <<< "$out"; then
        return 1
    fi
    printf '%s' "$out"
    return 0
}

ds_hypr_monitors_all_json() {
    # Prints all known monitors (including disabled ones when `monitors all` is supported).
    # Falls back to active-only list ONLY when `monitors all` syntax is unsupported (rc 0 with
    # non-JSON or explicit unknown-option message). Never falls back on compositor IPC failure,
    # because reading active-only during IPC trouble could misread a disabled TV as unplugged.
    local out rc
    out="$(ds_hyprctl monitors all -j)"
    rc=$?
    if (( rc == 0 )) && [[ -n "$out" ]] && jq -e 'type == "array"' >/dev/null 2>&1 <<< "$out"; then
        printf '%s' "$out"
        return 0
    fi
    if (( rc == 0 )) || grep -qiE 'unknown request|invalid option|unrecognized|unknown command|usage:' <<< "$out"; then
        ds_monitors_active_json
        return $?
    fi
    return 1
}

ds_hyprland_reachable() {
    command -v hyprctl >/dev/null 2>&1 || return 1
    command -v jq >/dev/null 2>&1 || return 1
    local active_json
    active_json="$(ds_hypr_monitors_active_json)" || return 1
    [[ -n "$active_json" ]]
}

ds_session_desktop() {
    printf '%s' "${XDG_CURRENT_DESKTOP:-${XDG_SESSION_DESKTOP:-unknown}}"
}

ds_is_hyprland_session() {
    local desk
    desk="$(ds_session_desktop)"
    if [[ "${desk,,}" == *hyprland* || -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" || -n "${HYPRLAND_CMD:-}" ]]; then
        return 0
    fi
    # Last resort: live Hyprland IPC socket answers
    ds_hyprland_reachable
}

ds_json_has_monitor() {
    # ds_json_has_monitor <json> <name>
    jq -e --arg n "$2" 'any(.[]; .name == $n)' >/dev/null 2>&1 <<< "$1"
}

ds_json_monitor_disabled() {
    # Returns 0 if named monitor appears in JSON with disabled == true
    jq -e --arg n "$2" 'any(.[]; .name == $n and .disabled == true)' >/dev/null 2>&1 <<< "$1"
}

ds_hypr_monitor_is_active() {
    # Active = present in `hyprctl monitors` (which omits disabled outputs).
    local name="$1" active_json
    active_json="$(ds_monitors_active_json)" || return 1
    ds_json_has_monitor "$active_json" "$name"
}

ds_hypr_tv_connected_info() {
    # Sets DS_TV_RESOLVED to resolved TV connector and returns 0 if connected to compositor.
    # Uses `monitors all` so a connected-but-disabled TV is NOT mistaken for an unplugged TV.
    local tv="$1"
    DS_TV_RESOLVED="$tv"
    if [[ "$tv" == "auto" ]]; then
        local all_json found
        all_json="$(ds_monitors_all_json)" || return 1
        found="$(jq -r --arg lap "$LAPTOP_OUTPUT" \
            '[.[] | select(.name != $lap and (.name | test("^(eDP|LVDS|DSI)-?[0-9]*$") | not)) | .name] | first // empty' \
            <<< "$all_json" 2>/dev/null || true)"
        if [[ -z "$found" || ! "$found" =~ ^[A-Za-z0-9._-]+$ ]]; then
            DS_TV_RESOLVED=""
            return 1
        fi
        DS_TV_RESOLVED="$found"
        return 0
    fi

    if [[ ! "$tv" =~ ^[A-Za-z0-9._-]+$ ]]; then
        return 1
    fi
    local json
    if json="$(ds_monitors_all_json)"; then
        if ds_json_has_monitor "$json" "$tv"; then
            return 0
        fi
        # If `monitors all` is unsupported it fell back to active; check active too for clarity.
        local active_json
        active_json="$(ds_monitors_active_json)" || return 1
        ds_json_has_monitor "$active_json" "$tv"
        return $?
    fi
    return 1
}

ds_timeout_tenths() {
    # Convert positive decimal seconds to integer tenths of a second (rounded up), pure bash.
    local t="$1" ip fp
    ip="${t%%.*}"
    if [[ "$t" == *.* ]]; then
        fp="${t#*.}00"
        fp="${fp:0:2}"
    else
        fp="00"
    fi
    local tenths=$(( 10#$ip * 10 + 10#${fp:0:1} ))
    if [[ "${fp:1:1}" != "0" ]]; then
        tenths=$((tenths + 1))
    fi
    if (( tenths < 1 )); then
        tenths=1
    fi
    printf '%s' "$tenths"
}

ds_wait_monitor_active() {
    # ds_wait_monitor_active <name> <want_active:0|1> [timeout_seconds]
    local name="$1" want="$2" timeout="${3:-${VERIFY_TIMEOUT:-4}}"
    local max_tenths t=0 active_json present
    max_tenths="$(ds_timeout_tenths "$timeout")"
    while (( t < max_tenths )); do
        if active_json="$(ds_monitors_active_json)"; then
            if ds_json_has_monitor "$active_json" "$name"; then
                present=1
            else
                present=0
            fi
            if [[ "$present" == "$want" ]]; then
                return 0
            fi
        fi
        sleep 0.1
        t=$((t + 1))
    done
    return 1
}

ds_lua_monitor_expr() {
    # ds_lua_monitor_expr <name> <enabled:0|1> [mode] [position] [scale]
    local name="$1" enabled="$2" mode="${3:-preferred}" pos="${4:-auto}" scale="${5:-auto}"
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    if [[ "$enabled" == "0" ]]; then
        printf 'hl.monitor({ output = "%s", disabled = true })' "$name"
        return 0
    fi
    [[ "$mode" =~ ^[A-Za-z0-9@._-]+$ ]] || return 1
    [[ "$pos" =~ ^[A-Za-z0-9x,_+-]+$ ]] || return 1
    if [[ "$scale" == "auto" ]]; then
        printf 'hl.monitor({ output = "%s", disabled = false, mode = "%s", position = "%s", scale = "auto" })' "$name" "$mode" "$pos"
    else
        ds_is_valid_scale "$scale" || return 1
        printf 'hl.monitor({ output = "%s", disabled = false, mode = "%s", position = "%s", scale = %s })' "$name" "$mode" "$pos" "$scale"
    fi
    return 0
}

ds_detect_monitor_backend() {
    if [[ -n "${DS_MONITOR_BACKEND:-}" ]]; then
        printf '%s' "$DS_MONITOR_BACKEND"
        return 0
    fi
    local out
    if out="$(ds_hyprctl eval 'assert(type(hl) == "table" and type(hl.monitor) == "function")' 2>/dev/null)"; then
        out="$(ds_trim "$out")"
        if [[ "$out" == "ok" ]]; then
            DS_MONITOR_BACKEND="lua"
            printf 'lua'
            return 0
        fi
    fi
    DS_MONITOR_BACKEND="keyword"
    printf 'keyword'
    return 0
}

ds_hypr_apply_monitor() {
    # Applies desired state and verifies via `hyprctl monitors -j` afterwards.
    # ds_apply_monitor <name> <enabled:0|1> [mode] [position] [scale]
    local name="$1" enabled="$2" mode="${3:-preferred}" pos="${4:-auto}" scale="${5:-auto}"
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || {
        ds_error "Refusing invalid monitor output name '$name'."
        return 1
    }

    if (( enabled == 1 )) && [[ "$pos" == "auto" ]]; then
        # Re-applying position="auto" to an ALREADY-ACTIVE output makes Hyprland 0.57 auto-layout
        # relocate it to the first free spot to the right of other outputs (observed live: eDP-1 at
        # 0x0 jumped to x=2640 beside HDMI-A-1 width 1360 at x=1280). Preserve the current position
        # for already-active outputs; only use "auto" when enabling a currently inactive output.
        local active_j cur_pos
        if active_j="$(ds_monitors_active_json 2>/dev/null)"; then
            cur_pos="$(jq -r --arg n "$name" '[.[] | select(.name == $n) | "\(.x)x\(.y)"] | first // empty' <<< "$active_j" 2>/dev/null || true)"
            if [[ "$cur_pos" =~ ^-?[0-9]+x-?[0-9]+$ ]]; then
                pos="$cur_pos"
            fi
        fi
    fi

    local backend lua_expr out_trim keyword_spec
    backend="$(ds_detect_monitor_backend)"
    DS_MONITOR_BACKEND="$backend"

    if [[ "$backend" == "lua" ]]; then
        lua_expr="$(ds_lua_monitor_expr "$name" "$enabled" "$mode" "$pos" "$scale")" || {
            ds_error "Refusing to build monitor rule with unsafe parameters."
            return 1
        }
        if out_trim="$(ds_hyprctl eval "$lua_expr" 2>&1)"; then
            out_trim="$(ds_trim "$out_trim")"
            if [[ "$out_trim" == "ok" ]]; then
                ds_debug "Applied via hl.monitor: $lua_expr"
                if ds_wait_monitor_active "$name" "$enabled"; then
                    return 0
                fi
                ds_debug "hl.monitor returned ok but state did not converge for $name (enabled=$enabled); trying keyword fallback"
            else
                ds_debug "hyprctl eval returned unexpected output: $out_trim"
            fi
        fi
    fi

    # Fallback backend (traditional non-Lua Hyprland keyword monitor rules)
    if [[ "$enabled" == "0" ]]; then
        keyword_spec="$name,disable"
    else
        keyword_spec="$name,$mode,$pos,$scale"
    fi
    if out_trim="$(ds_hyprctl keyword monitor "$keyword_spec" 2>&1)"; then
        case "${out_trim,,}" in
            *"unknown request"*|*error*|*invalid*)
                ds_debug "hyprctl keyword monitor rejected: $out_trim"
                return 1
                ;;
        esac
        if ds_wait_monitor_active "$name" "$enabled"; then
            return 0
        fi
    fi
    return 1
}

ds_hypr_enable_laptop() {
    local lap="$LAPTOP_OUTPUT"
    if [[ "$lap" == "auto" ]]; then
        lap="$(ds_laptop_target)"
    fi
    ds_apply_monitor "$lap" 1 "$LAPTOP_MODE" "$LAPTOP_POSITION" "$LAPTOP_SCALE"
}

ds_hypr_disable_laptop() {
    local lap="$LAPTOP_OUTPUT"
    if [[ "$lap" == "auto" ]]; then
        lap="$(ds_laptop_target)"
    fi
    ds_apply_monitor "$lap" 0
}

ds_hypr_enable_tv() {
    local tv="$1"
    ds_apply_monitor "$tv" 1 "$TV_MODE" "$TV_POSITION" "$TV_SCALE"
}

ds_hypr_disable_tv() {
    local tv="$1"
    ds_apply_monitor "$tv" 0
}

ds_hypr_ensure_laptop_on() {
    # Safety net: best-effort laptop activation with one retry. Returns 0 only when active.
    if ds_enable_laptop; then
        return 0
    fi
    ds_warn "First attempt to enable $LAPTOP_OUTPUT failed; retrying once..."
    sleep 0.2
    ds_enable_laptop
}
