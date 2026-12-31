# shellcheck shell=bash
# lib/backend.sh — backend selection, reachability, and unified monitor control dispatch.
# Keeps all legacy Hyprland seams (ds_monitors_all_json, ds_apply_monitor, ds_enable_tv,
# ds_tv_connected_info, ...) intact while supporting GNOME/Mutter, KDE/KScreen, XRandR,
# Sway and generic wlroots (wlr-randr) backends.

ds_backend_name() {
    # Prints canonical backend id: hyprland | gnome | kde | x11 | sway | wlr
    local cfg="${DS_BACKEND:-auto}"
    if [[ -z "$cfg" || "$cfg" == "auto" ]]; then
        # Deterministic compositor session indicators first. Never silently switch backend
        # just because IPC temporarily fails (that could trigger wrong-protocol calls).
        if [[ "${XDG_CURRENT_DESKTOP:-}" == *Hyprland* || "${XDG_CURRENT_DESKTOP:-}" == *hyprland* || "${XDG_SESSION_DESKTOP:-}" == *Hyprland* || -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" || -n "${HYPRLAND_CMD:-}" ]]; then
            printf 'hyprland'
            return 0
        fi
        local st desk dl
        st="$(ds_session_type)"
        desk="$(ds_session_desktop)"
        dl="${desk,,}"
        if [[ -n "${SWAYSOCK:-}" ]]; then
            printf 'sway'
            return 0
        fi
        case "$dl" in
            *sway*) printf 'sway'; return 0 ;;
            *kde*|*plasma*) printf 'kde'; return 0 ;;
            *gnome*)
                # GNOME Wayland always uses Mutter DisplayConfig. On GNOME Xorg, prefer
                # DisplayConfig if the D-Bus name is owned, else fall back to XRandR.
                if [[ "$st" != "x11" ]]; then
                    printf 'gnome'; return 0
                fi
                if ds_gnome_dbus_service_present; then
                    printf 'gnome'
                else
                    printf 'x11'
                fi
                return 0
                ;;
        esac
        if [[ "$st" == "wayland" ]]; then
            printf 'wlr'
            return 0
        fi
        if [[ "$st" == "x11" || ( -n "${DISPLAY:-}" && "$st" != "wayland" ) ]]; then
            printf 'x11'
            return 0
        fi
        if ds_hyprland_reachable; then
            printf 'hyprland'
            return 0
        fi
        if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
            printf 'wlr'
        else
            printf 'x11'
        fi
        return 0
    fi
    case "${cfg,,}" in
        hyprland) printf 'hyprland' ;;
        gnome|mutter) printf 'gnome' ;;
        kde|kscreen) printf 'kde' ;;
        x11|xrandr) printf 'x11' ;;
        sway) printf 'sway' ;;
        wlr|wlr-randr|wlroots) printf 'wlr' ;;
        *) printf 'auto' ;;
    esac
    return 0
}

ds_gnome_dbus_service_present() {
    if command -v busctl >/dev/null 2>&1; then
        local out
        out="$(busctl --user --json=short call org.freedesktop.DBus /org/freedesktop/DBus org.freedesktop.DBus NameHasOwner s org.gnome.Mutter.DisplayConfig 2>/dev/null || true)"
        [[ "$out" == *"true"* ]] && return 0
    fi
    if command -v gdbus >/dev/null 2>&1; then
        local out
        out="$(gdbus call --session --dest org.freedesktop.DBus --object-path /org/freedesktop/DBus --method org.freedesktop.DBus.NameHasOwner org.gnome.Mutter.DisplayConfig 2>/dev/null || true)"
        [[ "$out" == *"true"* ]] && return 0
    fi
    return 1
}

ds_backend_required_cli_missing() {
    local bk="${1:-$(ds_backend_name)}"
    ds_backend_cli_missing_for "$bk"
}

ds_backend_reachable() {
    local bk="${1:-$(ds_backend_name)}"
    command -v jq >/dev/null 2>&1 || return 1
    command -v python3 >/dev/null 2>&1 || return 1
    case "$bk" in
        hyprland) ds_hyprland_reachable ;;
        gnome)
            if ! command -v busctl >/dev/null 2>&1 && ! command -v gdbus >/dev/null 2>&1; then
                return 1
            fi
            local j
            j="$(ds_be_gnome_query 2>/dev/null)" || return 1
            jq -e 'type == "array" and length >= 1' >/dev/null 2>&1 <<< "$j"
            ;;
        kde|x11|sway|wlr)
            local j
            j="$(ds_be_query "$bk" 2>/dev/null)" || return 1
            jq -e 'type == "array" and length >= 1' >/dev/null 2>&1 <<< "$j"
            ;;
        *) return 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Internal panel and laptop resolution
# ---------------------------------------------------------------------------

ds_json_monitor_is_internal() {
    # ds_json_monitor_is_internal <monitor_json_object>
    # Uses backend internal flag when present, else connector naming convention.
    jq -e '((.internal // false) == true) or ((.name // "") | test("^(eDP|LVDS|DSI)-?[0-9]*$"))' >/dev/null 2>&1 <<< "$1"
}

ds_resolve_laptop_output() {
    # Sets DS_LAPTOP_RESOLVED. Prefers connected LAPTOP_OUTPUT (unless "auto"), else
    # falls back to detected internal panel (eDP-*/LVDS-*/DSI-* or backend internal flag).
    local all_json="${1:-}"
    DS_LAPTOP_RESOLVED="$LAPTOP_OUTPUT"
    if [[ -z "$all_json" ]]; then
        all_json="$(ds_monitors_all_json 2>/dev/null || true)"
    fi
    if [[ -z "$all_json" ]] || ! jq -e 'type == "array"' >/dev/null 2>&1 <<< "$all_json"; then
        return 1
    fi
    if [[ -n "$LAPTOP_OUTPUT" && "$LAPTOP_OUTPUT" != "auto" ]]; then
        if jq -e --arg n "$LAPTOP_OUTPUT" 'any(.[]; .name == $n and (.connected != false))' >/dev/null 2>&1 <<< "$all_json"; then
            DS_LAPTOP_RESOLVED="$LAPTOP_OUTPUT"
            return 0
        fi
    fi
    local found
    found="$(jq -r '
        [.[] | select((.connected != false) and (((.internal // false) == true) or ((.name // "") | test("^(eDP|LVDS|DSI)-?[0-9]*$")))) | .name]
        | sort_by(. as $n | if ($n | test("^(eDP|LVDS|DSI)")) then 0 else 1 end) | first // empty
    ' <<< "$all_json" 2>/dev/null || true)"
    if [[ -n "$found" ]]; then
        DS_LAPTOP_RESOLVED="$found"
        return 0
    fi
    # Fallback: any monitor explicitly marked internal
    found="$(jq -r '[.[] | select((.connected != false) and ((.internal // false) == true)) | .name] | first // empty' <<< "$all_json" 2>/dev/null || true)"
    if [[ -n "$found" ]]; then
        DS_LAPTOP_RESOLVED="$found"
        return 0
    fi
    DS_LAPTOP_RESOLVED="$LAPTOP_OUTPUT"
    return 1
}

ds_laptop_target() {
    ds_resolve_laptop_output >/dev/null 2>&1 || true
    printf '%s' "$DS_LAPTOP_RESOLVED"
}

ds_external_names_json() {
    # Prints JSON array of connected external monitor names (excludes laptop target & internal panels).
    local all_json="${1:-}"
    if [[ -z "$all_json" ]]; then
        all_json="$(ds_monitors_all_json 2>/dev/null || printf '[]')"
    fi
    local lap
    lap="$(ds_laptop_target)"
    jq -c --arg lap "$lap" \
        '[.[] | select((.connected != false) and .name != $lap and ((.internal // false) == false) and ((.name // "") | test("^(eDP|LVDS|DSI)-?[0-9]*$") | not)) | .name]' \
        <<< "$all_json" 2>/dev/null || printf '[]\n'
}

# ---------------------------------------------------------------------------
# Public monitor query seam dispatchers
# ---------------------------------------------------------------------------

ds_monitors_active_json() {
    local bk
    bk="$(ds_backend_name)"
    if [[ "$bk" == "hyprland" ]]; then
        ds_hypr_monitors_active_json
        return $?
    fi
    local allj
    allj="$(ds_monitors_all_json)" || return 1
    jq -c '[.[] | select((.connected != false) and ((.disabled // false) | not))]' <<< "$allj" 2>/dev/null
}

ds_monitors_all_json() {
    local bk
    bk="$(ds_backend_name)"
    if [[ "$bk" == "hyprland" ]]; then
        ds_hypr_monitors_all_json
        return $?
    fi
    ds_be_query "$bk"
}

ds_monitor_is_active() {
    local name="$1" bk
    bk="$(ds_backend_name)"
    if [[ "$bk" == "hyprland" ]]; then
        ds_hypr_monitor_is_active "$name"
        return $?
    fi
    local active_json
    active_json="$(ds_monitors_active_json)" || return 1
    ds_json_has_monitor "$active_json" "$name"
}

# ---------------------------------------------------------------------------
# Single-output control seam (legacy tv/laptop/toggle/dual + self-test stubs)
# ---------------------------------------------------------------------------

ds_apply_monitor() {
    local name="$1" enabled="$2" mode="${3:-preferred}" pos="${4:-auto}" scale="${5:-auto}"
    local bk
    bk="$(ds_backend_name)"
    if [[ "$bk" == "hyprland" ]]; then
        ds_hypr_apply_monitor "$@"
        return $?
    fi
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || {
        ds_error "Refusing invalid monitor output name '$name'."
        return 1
    }
    local allj plan_json
    allj="$(ds_monitors_all_json)" || {
        ds_error "Could not read monitor list from $bk backend."
        return 1
    }
    if ! jq -e --arg n "$name" 'any(.[]; .name == $n and (.connected != false))' >/dev/null 2>&1 <<< "$allj"; then
        ds_error "Monitor '$name' is not connected (or not found by $bk backend)."
        return 1
    fi
    plan_json="$(jq -c --arg n "$name" --arg en "$enabled" --arg mode "$mode" --arg pos "$pos" --arg scale "$scale" '
        def ison: ((.enabled != false) and ((.disabled // false) | not) and (.connected != false));
        (map(select(ison and .name != $n)) | map({
            name: .name, enabled: true, width: .width, height: .height,
            refresh: (.refresh // .refreshRate // 60), mode_id: (.mode_id // ""),
            x: (.x // 0), y: (.y // 0), scale: (.scale // 1), transform: (.transform // 0),
            primary: (.primary // false)
        })) as $keep |
        ([.[] | select(.name == $n)][0]) as $t |
        (if $en == "0" then
            $keep + [{name: $t.name, enabled: false}]
         else
            (if (($t.enabled != false) and (($t.disabled // false) | not)) then
                {w: ($t.width), h: ($t.height), r: ($t.refresh // $t.refreshRate // 60), mid: ($t.mode_id // "")}
             else
                {w: ($t.preferred_width // $t.width // 1920), h: ($t.preferred_height // $t.height // 1080), r: ($t.preferred_refresh // 60), mid: ($t.preferred_mode_id // "")}
             end) as $cur |
            (if ($mode | test("^[0-9]+x[0-9]+(@[0-9.]+)?$")) then
                ($mode | capture("^(?<w>[0-9]+)x(?<h>[0-9]+)(@(?<r>[0-9.]+))?$")) |
                 {w: (.w | tonumber), h: (.h | tonumber), r: (if .r then (.r | tonumber) else ($t.preferred_refresh // 60) end)}
             else $cur end) as $m |
            (if ($pos | test("^-?[0-9]+x-?[0-9]+$")) then
                ($pos | split("x") | map(tonumber)) | {x: .[0], y: .[1]}
             elif (($t.enabled != false) and (($t.disabled // false) | not)) then
                {x: ($t.x // 0), y: ($t.y // 0)}
             else
                {x: (([$keep[] | (.x + ((.width / (.scale // 1)) | round))] | max) // 0), y: 0}
             end) as $p |
            (if ($scale != "auto" and $scale != "") then ($scale | tonumber? // ($t.preferred_scale // 1))
             elif (($t.enabled != false) and (($t.disabled // false) | not)) then ($t.scale // 1)
             else ($t.preferred_scale // 1) end) as $sc |
            $keep + [{
                name: $t.name, enabled: true, width: $m.w, height: $m.h, refresh: $m.r,
                mode_id: ($m.mid // ""), x: $p.x, y: $p.y, scale: $sc,
                transform: ($t.transform // 0), primary: ($t.primary // false)
            }]
         end)
    ' <<< "$allj" 2>/dev/null)" || {
        ds_error "Failed to compute monitor configuration plan."
        return 1
    }
    # Safety: never produce a plan with zero enabled displays
    if ! jq -e '[.[] | select(.enabled == true)] | length >= 1' >/dev/null 2>&1 <<< "$plan_json"; then
        ds_error "Refusing configuration that would leave zero active displays."
        return 1
    fi
    ds_be_apply_plan "$bk" "$plan_json" || return 1
    ds_wait_monitor_active "$name" "$enabled" "${VERIFY_TIMEOUT:-4}"
}

ds_tv_connected_info() {
    local tv="$1" bk
    bk="$(ds_backend_name)"
    if [[ "$bk" == "hyprland" ]]; then
        ds_hypr_tv_connected_info "$tv"
        return $?
    fi
    DS_TV_RESOLVED="$tv"
    local all_json found
    all_json="$(ds_monitors_all_json)" || return 1
    if [[ "$tv" == "auto" ]]; then
        found="$(jq -r '[.[] | select((.connected != false) and ((.internal // false) == false) and ((.name // "") | test("^(eDP|LVDS|DSI)-?[0-9]*$") | not)) | .name] | first // empty' <<< "$all_json" 2>/dev/null || true)"
        if [[ -z "$found" || ! "$found" =~ ^[A-Za-z0-9._-]+$ ]]; then
            DS_TV_RESOLVED=""
            return 1
        fi
        DS_TV_RESOLVED="$found"
        return 0
    fi
    [[ "$tv" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    if jq -e --arg n "$tv" 'any(.[]; .name == $n and (.connected != false))' >/dev/null 2>&1 <<< "$all_json"; then
        return 0
    fi
    return 1
}

ds_enable_laptop() {
    local bk
    bk="$(ds_backend_name)"
    if [[ "$bk" == "hyprland" ]]; then
        ds_hypr_enable_laptop
        return $?
    fi
    local lap
    lap="$(ds_laptop_target)"
    [[ -n "$lap" ]] || return 1
    ds_apply_monitor "$lap" 1 "$LAPTOP_MODE" auto auto
}

ds_disable_laptop() {
    local bk
    bk="$(ds_backend_name)"
    if [[ "$bk" == "hyprland" ]]; then
        ds_hypr_disable_laptop
        return $?
    fi
    local lap
    lap="$(ds_laptop_target)"
    [[ -n "$lap" ]] || return 1
    ds_apply_monitor "$lap" 0
}

ds_enable_tv() {
    local tv="$1" bk
    bk="$(ds_backend_name)"
    if [[ "$bk" == "hyprland" ]]; then
        ds_hypr_enable_tv "$tv"
        return $?
    fi
    ds_apply_monitor "$tv" 1 "$TV_MODE" auto "$TV_SCALE"
}

ds_disable_tv() {
    local tv="$1" bk
    bk="$(ds_backend_name)"
    if [[ "$bk" == "hyprland" ]]; then
        ds_hypr_disable_tv "$tv"
        return $?
    fi
    ds_apply_monitor "$tv" 0
}

ds_ensure_laptop_on() {
    local bk
    bk="$(ds_backend_name)"
    if [[ "$bk" == "hyprland" ]]; then
        ds_hypr_ensure_laptop_on
        return $?
    fi
    if ds_enable_laptop; then
        return 0
    fi
    ds_warn "First attempt to enable laptop display failed; retrying once..."
    sleep 0.2
    ds_enable_laptop
}

# ---------------------------------------------------------------------------
# Batched plan application for multi-monitor commands (all/external/laptop/select)
# ---------------------------------------------------------------------------

ds_apply_plan_json() {
    # ds_apply_plan_json <plan_json_array> — enables listed outputs (preserving geometry given in plan)
    # then disables listed disabled outputs; guarantees laptop safety is caller's responsibility.
    local plan_json="$1" bk
    bk="$(ds_backend_name)"
    if ! jq -e 'type == "array" and ([.[] | select(.enabled == true)] | length) >= 1' >/dev/null 2>&1 <<< "$plan_json"; then
        ds_error "Refusing invalid or all-disabled monitor plan."
        return 1
    fi
    if [[ "$bk" == "hyprland" ]]; then
        local entry name mode pos scale rc=0
        # Enable phase first (so we never disable before new targets are confirmed)
        while IFS= read -r entry; do
            [[ -n "$entry" ]] || continue
            name="$(jq -r '.name' <<< "$entry")"
            mode="$(jq -r 'if (.mode != null and .mode != "") then .mode elif (.width != null and .height != null) then "\(.width)x\(.height)@\(.refresh // 60)" else "preferred" end' <<< "$entry")"
            pos="$(jq -r 'if .x != null and .y != null then "\(.x)x\(.y)" else (.pos // "auto") end' <<< "$entry")"
            scale="$(jq -r '.scale // "auto" | tostring' <<< "$entry")"
            if ! ds_apply_monitor "$name" 1 "$mode" "$pos" "$scale"; then
                ds_warn "Could not enable monitor $name."
                rc=1
            fi
        done < <(jq -c '.[] | select(.enabled == true)' <<< "$plan_json")
        (( rc == 0 )) || return "$rc"
        # Disable phase second
        while IFS= read -r entry; do
            [[ -n "$entry" ]] || continue
            name="$(jq -r '.name' <<< "$entry")"
            # Never disable if no other active monitor remains
            local active_now
            active_now="$(ds_monitors_active_json 2>/dev/null || printf '[]')"
            local other_count
            other_count="$(jq --arg n "$name" '[.[] | select(.name != $n)] | length' <<< "$active_now" 2>/dev/null || printf '0')"
            if [[ "$other_count" =~ ^[0-9]+$ ]] && (( other_count < 1 )); then
                ds_warn "Refusing to disable $name: it is the only active display."
                rc=1
                continue
            fi
            if ! ds_apply_monitor "$name" 0; then
                ds_warn "Could not disable monitor $name."
                rc=1
            fi
        done < <(jq -c '.[] | select(.enabled != true)' <<< "$plan_json")
        return "$rc"
    fi

    # Non-Hyprland backends: one atomic batched backend transaction + convergence check
    ds_be_apply_plan "$bk" "$plan_json" || return 1
    local max_tenths t=0 want_json
    max_tenths="$(ds_timeout_tenths "${VERIFY_TIMEOUT:-4}")"
    want_json="$(jq -c '[.[] | select(.enabled == true) | .name]' <<< "$plan_json")"
    while (( t < max_tenths )); do
        local aj
        if aj="$(ds_monitors_active_json 2>/dev/null)"; then
            if jq -e --argjson want "$want_json" '. as $aj | all($want[]; . as $w | any($aj[]; .name == $w))' <<< "$aj" >/dev/null 2>&1; then
                return 0
            fi
        fi
        sleep 0.1
        t=$((t + 1))
    done
    return 1
}
