# shellcheck shell=bash
# lib/daemon.sh — background TV disconnection fallback monitor (run by systemd user service).

ds_daemon_tv_present_in_json() {
    # ds_daemon_tv_present_in_json <monitors_json>
    local json="$1" lap="$LAPTOP_OUTPUT"
    if [[ "$lap" == "auto" ]]; then
        lap="$(ds_laptop_target)"
    fi
    if [[ "$TV_OUTPUT" == "auto" ]]; then
        jq -e --arg lap "$lap" \
            'any(.[]; .name != $lap and (.connected != false) and ((.internal // false) == false) and (.name | test("^(eDP|LVDS|DSI)-?[0-9]*$") | not))' \
            >/dev/null 2>&1 <<< "$json"
        return $?
    fi
    jq -e --arg tv "$TV_OUTPUT" 'any(.[]; .name == $tv and (.connected != false))' >/dev/null 2>&1 <<< "$json"
}

ds_daemon_other_external_active() {
    # True if some connected external display other than TV_OUTPUT is currently active
    # (so unplugging one external of several does not disturb a working external-only setup).
    local aj lap="$LAPTOP_OUTPUT"
    if [[ "$lap" == "auto" ]]; then lap="$(ds_laptop_target)"; fi
    aj="$(ds_monitors_active_json 2>/dev/null || true)"
    [[ -n "$aj" ]] || return 1
    jq -e --arg lap "$lap" --arg tv "$TV_OUTPUT" \
        'any(.[]; .name != $lap and .name != $tv and ((.internal // false) == false) and (.name | test("^(eDP|LVDS|DSI)-?[0-9]*$") | not))' \
        >/dev/null 2>&1 <<< "$aj"
}

ds_cmd_daemon() {
    if ! command -v flock >/dev/null 2>&1; then
        ds_error "flock (util-linux) is required for single-instance daemon protection."
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1 || ! command -v python3 >/dev/null 2>&1; then
        ds_error "jq, python3 and the backend CLI are required for the screencli daemon (hyprctl and jq for Hyprland)."
        return 1
    fi
    local ds_bk
    ds_bk="$(ds_backend_name)"
    if [[ "$ds_bk" == "hyprland" ]] && ! command -v hyprctl >/dev/null 2>&1; then
        ds_error "hyprctl and jq are required for the screencli daemon."
        return 1
    fi

    local lock_base lock_file
    lock_base="$(ds_runtime_dir)"
    if [[ ! -d "$lock_base" || ! -w "$lock_base" ]]; then
        lock_base="$(ds_state_dir)"
        mkdir -p -- "$lock_base" 2>/dev/null || true
    fi
    lock_file="$lock_base/screencli-daemon.lock"

    # fd 9 stays open for lifetime of daemon, holding the exclusive flock.
    if ! { exec 9>"$lock_file"; } 2>/dev/null; then
        ds_error "Cannot open daemon lock file: $lock_file"
        return 1
    fi
    if ! flock -n 9; then
        ds_warn "Another screencli daemon is already running (lock held on $lock_file). Exiting cleanly."
        return 0
    fi

    local cfg_file last_cfg_sum=""
    cfg_file="$(ds_config_read_path)"
    if [[ -f "$cfg_file" ]]; then
        last_cfg_sum="$(cksum < "$cfg_file" 2>/dev/null || true)"
    fi

    ds_info "screencli daemon started (pid $$, TV=$TV_OUTPUT, laptop=$LAPTOP_OUTPUT, poll=${POLL_INTERVAL}s, misses=$MISS_THRESHOLD)"

    trap 'ds_info "screencli daemon exiting on signal"; trap - TERM INT; exit 0' TERM INT

    local fallback_done=0
    local missing_count=0
    local all_json cur_sum

    while true; do
        # Reload configuration live if the config file changed on disk (keep last good config on error).
        # Uses cksum rather than second-granularity mtime so rapid edits are never missed.
        cur_sum=""
        if [[ -f "$cfg_file" ]]; then
            cur_sum="$(cksum < "$cfg_file" 2>/dev/null || true)"
        fi
        if [[ "$cur_sum" != "$last_cfg_sum" ]]; then
            if ( ds_load_config ) >/dev/null 2>&1; then
                ds_load_config >/dev/null 2>&1 || true
                last_cfg_sum="$cur_sum"
                ds_info "Reloaded configuration from $cfg_file"
            else
                ds_log_throttled "daemon-config-invalid" 60 WARN "Config file $cfg_file has invalid settings; keeping last known-good configuration."
                last_cfg_sum="$cur_sum"
            fi
        fi

        if ! all_json="$(ds_monitors_all_json)" || [[ -z "$all_json" ]] || ! jq -e 'type == "array"' >/dev/null 2>&1 <<< "$all_json"; then
            # Compositor/backend IPC unreachable or restarting is NEVER treated as monitor disconnection.
            if [[ "$(ds_backend_name)" == "hyprland" ]]; then
                ds_log_throttled "daemon-hypr-unreachable" 60 WARN "Hyprland IPC not reachable; fallback monitor waiting (no display changes)."
            else
                ds_log_throttled "daemon-backend-unreachable" 60 WARN "Display backend $(ds_backend_name) not reachable; fallback monitor waiting (no display changes)."
            fi
            sleep "$POLL_INTERVAL"
            continue
        fi

        if ds_daemon_tv_present_in_json "$all_json" || ds_daemon_other_external_active; then
            missing_count=0
            fallback_done=0
        else
            missing_count=$((missing_count + 1))
            if (( missing_count >= 10#$MISS_THRESHOLD && fallback_done == 0 )); then
                if ds_ensure_laptop_on; then
                    ds_notify "Display fallback" "${TV_NAME} disconnected. Laptop screen restored."
                    ds_info "Confirmed ${TV_NAME} disconnection ($TV_OUTPUT absent for $missing_count checks). Laptop display $(ds_laptop_target) restored."
                    fallback_done=1
                else
                    ds_log_throttled "daemon-restore-failed" 15 ERROR "Failed to restore laptop display $LAPTOP_OUTPUT after confirmed TV disconnection; retrying on next poll."
                fi
            fi
        fi

        sleep "$POLL_INTERVAL"
    done
}
