# shellcheck shell=bash
# lib/modes.sh — display modes: toggle, tv (TV-only), laptop (laptop-only), dual (both on).
# Preserves the proven working behaviour of display-mode-toggle and hard safety invariants:
#   * Never disable the laptop display unless the TV is connected AND confirmed active.
#   * Never end an operation with zero active displays; re-enable laptop on uncertainty.

ds_modes_precheck() {
    local bk
    bk="$(ds_backend_name)"
    if ! command -v jq >/dev/null 2>&1; then
        ds_error "jq was not found in PATH. Install 'jq' (required for safe monitor JSON parsing)."
        return 1
    fi
    if ! command -v python3 >/dev/null 2>&1; then
        ds_error "python3 was not found in PATH. Install 'python3' (required for monitor state planning)."
        return 1
    fi
    if [[ "$bk" == "hyprland" ]]; then
        if ! command -v hyprctl >/dev/null 2>&1; then
            ds_error "hyprctl was not found in PATH. ScreenCLI requires Hyprland."
            return 1
        fi
        if ! ds_hyprland_reachable; then
            ds_error "Hyprland session is not reachable via hyprctl."
            ds_error "Run this command inside your active Hyprland session (not from a TTY/SSH without session environment)."
            return 1
        fi
        return 0
    fi
    local miss
    miss="$(ds_backend_cli_missing_for "$bk")"
    if [[ -n "$miss" ]]; then
        ds_error "$miss was not found in PATH for display backend '$bk'."
        ds_print_dep_guidance
        return 1
    fi
    if ! ds_backend_reachable "$bk"; then
        ds_error "Display backend '$bk' is not reachable from this session."
        ds_error "Run this command inside your active graphical session ($(ds_session_type), desktop $(ds_session_desktop))."
        return 1
    fi
    return 0
}

ds_switch_tv_only() {
    # $1 = resolved TV connector name (already verified connected). Laptop still untouched here.
    local tv="$1"

    if [[ -z "$tv" ]]; then
        ds_error "Internal error: empty TV connector."
        return 1
    fi

    # 1. Make sure TV is enabled/active BEFORE touching laptop.
    if ! ds_monitor_is_active "$tv"; then
        ds_info "TV output $tv is connected but disabled; enabling it first..."
        if ! ds_enable_tv "$tv"; then
            ds_error "Could not enable TV output $tv. Laptop display was NOT disabled."
            ds_notify "Display Mode" "${TV_NAME} could not be enabled; laptop display left unchanged."
            return 1
        fi
    fi

    if ! ds_monitor_is_active "$tv"; then
        ds_error "TV output $tv is still not active. Refusing to disable $LAPTOP_OUTPUT."
        ds_notify "Display Mode" "${TV_NAME} is not active; laptop display left unchanged."
        return 1
    fi

    # 2. Now it is safe to disable the laptop display.
    local lap="$LAPTOP_OUTPUT"
    if [[ "$lap" == "auto" ]]; then
        lap="$(ds_laptop_target)"
    fi
    local laptop_disabled_ok=0
    if ds_disable_laptop; then
        laptop_disabled_ok=1
    fi

    # 3. Post-condition & mid-operation disconnect safety net.
    local tv_active=0
    if ds_monitor_is_active "$tv"; then
        tv_active=1
    fi

    if (( tv_active == 0 )); then
        ds_warn "TV ($tv) became unavailable during switch. Restoring laptop display $LAPTOP_OUTPUT immediately."
        if ds_ensure_laptop_on; then
            ds_notify "Display Mode" "${TV_NAME} became unavailable. Laptop display restored."
        else
            ds_error "CRITICAL: Could not re-enable laptop display $LAPTOP_OUTPUT after TV loss!"
            ds_notify "ScreenCLI Error" "URGENT: display switch failed; run 'screencli laptop' or check outputs."
        fi
        return 1
    fi

    if (( laptop_disabled_ok == 0 )) || ds_monitor_is_active "$lap"; then
        ds_error "TV ($tv) is on, but $LAPTOP_OUTPUT could not be disabled. Both displays remain active (safe)."
        ds_notify "Display Mode" "Could not disable laptop display; both displays remain on."
        return 1
    fi

    ds_notify "TV Mode" "${TV_NAME} only."
    ds_out "TV mode: ${TV_NAME} only ($tv active, $LAPTOP_OUTPUT disabled)."
    ds_log INFO "TV-only mode applied ($tv active, $LAPTOP_OUTPUT disabled)"
    return 0
}

ds_switch_dual() {
    # Always ensures laptop is ON. Also turns TV ON when TV is connected.
    local tv="" tv_connected=0

    if ! ds_ensure_laptop_on; then
        ds_error "CRITICAL: Failed to enable laptop display $LAPTOP_OUTPUT!"
        ds_notify "ScreenCLI Error" "Failed to enable laptop display ($LAPTOP_OUTPUT). Please check monitor configuration."
        return 1
    fi

    if ds_tv_connected_info "$TV_OUTPUT"; then
        tv_connected=1
        tv="$DS_TV_RESOLVED"
    fi

    if (( tv_connected == 0 )); then
        ds_warn "TV ($TV_OUTPUT) is not connected. Laptop display $LAPTOP_OUTPUT is on."
        ds_notify "Dual Mode" "${TV_NAME} is not connected; laptop display is on."
        return 1
    fi

    if ! ds_monitor_is_active "$tv"; then
        if ! ds_enable_tv "$tv"; then
            ds_warn "Laptop display $LAPTOP_OUTPUT is on, but TV $tv could not be enabled."
            ds_notify "Dual Mode" "${TV_NAME} could not be enabled; laptop display is on."
            return 1
        fi
    fi

    if ! ds_monitor_is_active "$tv"; then
        ds_warn "Laptop display $LAPTOP_OUTPUT is on, but TV $tv is not active."
        return 1
    fi

    ds_notify "Dual Mode" "Both displays ON."
    ds_out "Dual mode: both displays ON ($tv and $LAPTOP_OUTPUT active)."
    ds_log INFO "Dual mode applied ($tv and $LAPTOP_OUTPUT active)"
    return 0
}

ds_cmd_toggle() {
    if ! ds_modes_precheck; then
        return 1
    fi

    if ! ds_tv_connected_info "$TV_OUTPUT"; then
        ds_notify "Display Mode" "${TV_NAME} is not connected or active."
        ds_error "${TV_NAME} is not connected or active ($TV_OUTPUT). Laptop display left unchanged."
        return 1
    fi
    local tv="$DS_TV_RESOLVED"

    local active_json
    if ! active_json="$(ds_monitors_active_json)"; then
        ds_error "Could not read active monitors from Hyprland."
        return 1
    fi

    local lap="$LAPTOP_OUTPUT"
    if [[ "$lap" == "auto" ]]; then
        lap="$(ds_laptop_target)"
    fi
    if ds_json_has_monitor "$active_json" "$lap"; then
        # Laptop currently on -> switch to TV-only (legacy toggle behaviour).
        ds_switch_tv_only "$tv"
        return $?
    else
        # Laptop currently off (TV-only) -> switch back to dual (legacy toggle behaviour).
        ds_switch_dual
        return $?
    fi
}

ds_cmd_tv() {
    if ! ds_modes_precheck; then
        return 1
    fi
    if ! ds_tv_connected_info "$TV_OUTPUT"; then
        ds_notify "Display Mode" "${TV_NAME} is not connected or active."
        ds_error "${TV_NAME} is not connected ($TV_OUTPUT). Refusing TV-only mode; laptop display is untouched."
        return 1
    fi
    ds_switch_tv_only "$DS_TV_RESOLVED"
    return $?
}

ds_cmd_laptop() {
    if ! ds_modes_precheck; then
        return 1
    fi

    local lap="$LAPTOP_OUTPUT"
    if ! ds_resolve_laptop_output; then
        ds_error "Could not identify an internal laptop display (LAPTOP_OUTPUT=$LAPTOP_OUTPUT). External displays left untouched."
        return 1
    fi
    lap="$DS_LAPTOP_RESOLVED"

    # Laptop-only: laptop MUST be confirmed on before disabling any external monitor.
    if ! ds_ensure_laptop_on; then
        # Safety: re-enable all connected externals so the user is not left
        # with disabled displays when the laptop cannot be turned on.
        local _ext_json _ext
        _ext_json="$(ds_external_names_json 2>/dev/null || printf '[]')"
        while IFS= read -r _ext; do
            [[ -n "$_ext" ]] || continue
            if ! ds_monitor_is_active "$_ext"; then
                ds_apply_monitor "$_ext" 1 >/dev/null 2>&1 || true
            fi
        done < <(jq -r '.[]' <<< "$_ext_json")
        ds_error "Could not enable laptop display $lap. External displays left untouched."
        ds_notify "ScreenCLI Error" "Could not enable laptop display ($lap)"
        return 1
    fi
    if ! ds_monitor_is_active "$lap"; then
        ds_error "Laptop display $lap is not active after enable attempt. External displays left untouched."
        ds_notify "ScreenCLI Error" "Laptop display ($lap) is not active."
        return 1
    fi

    local allj ext_json tv="" tv_connected=0 to_disable target rc=0
    allj="$(ds_monitors_all_json 2>/dev/null || printf '[]')"
    ext_json="$(ds_external_names_json "$allj")"
    if ds_tv_connected_info "$TV_OUTPUT"; then
        tv_connected=1
        tv="$DS_TV_RESOLVED"
    fi
    to_disable="$(jq -cn --argjson ext "$ext_json" --arg tv "$tv" --argjson tvc "$tv_connected" \
        '($ext + (if $tvc == 1 and $tv != "" then [$tv] else [] end)) | unique')"

    while IFS= read -r target; do
        [[ -n "$target" ]] || continue
        [[ "$target" != "$lap" ]] || continue
        if ds_monitor_is_active "$target"; then
            if ! ds_apply_monitor "$target" 0; then
                ds_warn "Laptop display is on, but $target could not be disabled (both displays remain on)."
                rc=1
            fi
        fi
    done < <(jq -r '.[]' <<< "$to_disable")

    if (( rc == 0 )); then
        ds_notify "Laptop Mode" "Laptop display only."
        ds_out "Laptop mode: laptop display only ($lap active)."
        ds_log INFO "Laptop-only mode applied ($lap active)"
        return 0
    fi
    return 1
}

ds_cmd_dual() {
    if ! ds_modes_precheck; then
        return 1
    fi
    ds_switch_dual
    return $?
}
