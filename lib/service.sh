# shellcheck shell=bash
# lib/service.sh — systemd user service management and legacy service migration.

ds_systemctl() {
    systemctl --user "$@"
}

ds_systemd_quote_arg() {
    # Quote an argument for systemd unit ExecStart (systemd syntax, not shell).
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '"%s"' "$s"
}

ds_check_user_systemd() {
    if ! command -v systemctl >/dev/null 2>&1; then
        ds_error "systemctl was not found. ScreenCLI requires systemd user services."
        return 1
    fi
    if ! ds_systemctl show-environment >/dev/null 2>&1; then
        ds_error "The systemd user manager is not reachable (systemctl --user failed)."
        ds_error "Run from your logged-in desktop user session (do not use sudo). Check XDG_RUNTIME_DIR and DBUS_SESSION_BUS_ADDRESS."
        return 1
    fi
    return 0
}

ds_render_unit() {
    local bin
    bin="$(ds_bin_path)"
    cat <<EOF
[Unit]
Description=ScreenCLI - restore laptop display when TV disconnects

[Service]
Type=simple
ExecStart=$(ds_systemd_quote_arg "$bin") daemon
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
EOF
}

ds_service_is_active() {
    local name="${1:-$(ds_service_name)}"
    ds_systemctl is-active --quiet "$name" >/dev/null 2>&1
}

ds_service_is_enabled() {
    local name="${1:-$(ds_service_name)}" out
    out="$(ds_systemctl is-enabled "$name" 2>/dev/null || true)"
    [[ "$out" == "enabled" || "$out" == "enabled-runtime" ]]
}

ds_legacy_processes() {
    # Print PIDs of user's running legacy tv-display-fallback script processes.
    # Excludes our own process and ALL ancestor shells, and matches only an exact argv element
    # equal to the legacy script path (never kills a shell whose -c string merely mentions it).
    local legacy_script
    legacy_script="$(ds_legacy_fallback_path)"
    command -v pgrep >/dev/null 2>&1 || return 0

    local -A self_tree=()
    local cur pid ppid stat_line rest
    cur="$$"
    while [[ "$cur" =~ ^[0-9]+$ ]] && (( cur > 1 )) && [[ -z "${self_tree[$cur]:-}" ]]; do
        self_tree[$cur]=1
        stat_line="$(cat "/proc/$cur/stat" 2>/dev/null || true)"
        rest="${stat_line##*) }"
        ppid="${rest%% *}"
        [[ "$ppid" =~ ^[0-9]+$ ]] || break
        cur="$ppid"
    done
    self_tree[$$]=1

    for pid in $(pgrep -u "$(id -u)" -f "tv-display-fallback" 2>/dev/null || true); do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        [[ -n "${self_tree[$pid]:-}" ]] && continue
        [[ -r "/proc/$pid/cmdline" ]] || continue
        if grep -Fxq -- "$legacy_script" < <(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null); then
            local comm
            comm="$(cat "/proc/$pid/comm" 2>/dev/null || true)"
            if [[ "$comm" == "bash" || "$comm" == "sh" || "$comm" == "dash" || "$comm" == tv-display-fall* ]]; then
                printf '%s\n' "$pid"
            fi
        fi
    done
    return 0
}

ds_migrate_legacy_service() {
    # ds_migrate_legacy_service <backup_dir>
    # Stops, disables and backs up the legacy tv-display-fallback.service so only ONE
    # background fallback monitor runs. Leaves legacy scripts untouched on disk (backed up too).
    # Sets DS_MIGRATED_LEGACY=0 or 1 (and writes legacy unit backup path into DS_LEGACY_UNIT_BACKUP).
    local backup_dir="$1"
    DS_MIGRATED_LEGACY=0
    DS_LEGACY_UNIT_BACKUP=""

    local legacy_name legacy_path wants_link
    legacy_name="$(ds_legacy_service_name)"
    legacy_path="$(ds_legacy_service_path)"
    wants_link="$(ds_systemd_user_dir)/default.target.wants/$legacy_name"

    local found=0
    if [[ -f "$legacy_path" || -L "$legacy_path" || -L "$wants_link" ]]; then
        found=1
    fi
    if ds_service_is_active "$legacy_name" || ds_service_is_enabled "$legacy_name"; then
        found=1
    fi

    # Also catch stray running legacy fallback processes started manually outside systemd
    local stray_pids
    stray_pids="$(ds_legacy_processes | tr '\n' ' ')"
    stray_pids="$(ds_trim "$stray_pids")"

    if (( found == 0 )) && [[ -z "$stray_pids" ]]; then
        return 0
    fi

    ds_info "Migrating legacy TV fallback setup (preventing duplicate background monitors)..."
    mkdir -p -- "$backup_dir/legacy" || return 1
    if [[ -f "$legacy_path" || -L "$legacy_path" ]]; then
        if ! ds_copy_backup "$legacy_path" "$backup_dir/legacy/$legacy_name"; then
            ds_error "Failed to back up legacy unit $legacy_path before migration. Aborting migration."
            return 1
        fi
        DS_LEGACY_UNIT_BACKUP="$backup_dir/legacy/$legacy_name"
    fi
    ds_copy_backup "$(ds_legacy_toggle_path)" "$backup_dir/legacy/display-mode-toggle" || true
    ds_copy_backup "$(ds_legacy_fallback_path)" "$backup_dir/legacy/tv-display-fallback" || true

    ds_systemctl stop "$legacy_name" >/dev/null 2>&1 || true
    ds_systemctl disable "$legacy_name" >/dev/null 2>&1 || true
    rm -f -- "$wants_link" 2>/dev/null || true

    # Move unit file out of systemd user unit search path (already backed up).
    if [[ -f "$legacy_path" || -L "$legacy_path" ]]; then
        if ! rm -f -- "$legacy_path"; then
            ds_error "Could not remove migrated legacy unit file $legacy_path"
            return 1
        fi
        DS_MIGRATED_LEGACY=1
    fi

    if [[ -n "$stray_pids" ]]; then
        local pid
        for pid in $stray_pids; do
            if [[ "$pid" =~ ^[0-9]+$ ]]; then
                ds_warn "Stopping stray legacy tv-display-fallback process (pid $pid)."
                kill "$pid" 2>/dev/null || true
            fi
        done
    fi

    ds_systemctl daemon-reload >/dev/null 2>&1 || true

    if ds_service_is_active "$legacy_name"; then
        ds_error "Legacy service $legacy_name is still active after stopping it."
        return 1
    fi

    ds_info "Legacy $legacy_name is stopped and disabled; backup saved in $backup_dir/legacy."
    return 0
}

ds_restore_legacy_service() {
    # Restore the pre-install legacy tv-display-fallback.service from backup (default uninstall).
    # Sets DS_LEGACY_RESTORE_STATE to: active | file_only | failed.
    local unit_backup="$1"
    local legacy_name legacy_path tmp
    legacy_name="$(ds_legacy_service_name)"
    legacy_path="$(ds_legacy_service_path)"
    DS_LEGACY_RESTORE_STATE="failed"

    if [[ -z "$unit_backup" || ! -f "$unit_backup" ]]; then
        ds_error "Cannot restore legacy unit: backup not found ($unit_backup). Legacy script files remain untouched."
        return 1
    fi

    if ! mkdir -p -- "$(dirname -- "$legacy_path")"; then
        ds_error "Failed creating directory for legacy unit: $(dirname -- "$legacy_path")"
        return 1
    fi
    if [[ -e "$legacy_path" || -L "$legacy_path" ]]; then
        ds_warn "$legacy_path already exists; leaving it in place."
    else
        tmp="${legacy_path}.ds-restore.$$"
        if ! { cp -p -- "$unit_backup" "$tmp" 2>/dev/null || cp -- "$unit_backup" "$tmp"; }; then
            rm -f -- "$tmp" 2>/dev/null || true
            ds_error "Failed copying legacy unit backup to $legacy_path"
            return 1
        fi
        if ! mv -f -- "$tmp" "$legacy_path"; then
            rm -f -- "$tmp" 2>/dev/null || true
            ds_error "Failed installing restored legacy unit at $legacy_path"
            return 1
        fi
    fi
    if ! ds_user_systemd_available; then
        ds_info "Restored $legacy_path (systemd user manager unavailable; legacy unit file restored on disk)."
        DS_LEGACY_RESTORE_STATE="file_only"
        return 0
    fi
    if ! ds_systemctl daemon-reload >/dev/null 2>&1; then
        ds_error "Restored $legacy_path but 'systemctl --user daemon-reload' failed."
        return 1
    fi
    if ds_systemctl enable --now "$legacy_name" >/dev/null 2>&1 && ds_service_is_active "$legacy_name"; then
        ds_info "Restored your previous $legacy_name (enabled and running with original legacy scripts)."
        DS_LEGACY_RESTORE_STATE="active"
        return 0
    fi
    ds_error "Restored $legacy_path but could not enable/start $legacy_name. Check: systemctl --user status $legacy_name"
    return 1
}

ds_migrate_prev_service() {
    # ds_migrate_prev_service <backup_dir>
    # Safely stops, disables and backs up the pre-rename display-switch.service so only ONE
    # background fallback monitor runs. Does NOT delete ~/.config/display-switch or
    # ~/.local/state/display-switch files.
    local backup_dir="$1"
    DS_MIGRATED_PREV=0
    DS_PREV_UNIT_BACKUP=""

    local prev_name prev_path wants_link
    prev_name="$(ds_prev_service_name)"
    prev_path="$(ds_prev_service_path)"
    wants_link="$(ds_systemd_user_dir)/default.target.wants/$prev_name"

    local found=0
    if [[ -f "$prev_path" || -L "$prev_path" || -L "$wants_link" ]]; then
        found=1
    fi
    if ds_service_is_active "$prev_name" || ds_service_is_enabled "$prev_name"; then
        found=1
    fi
    if (( found == 0 )); then
        return 0
    fi

    ds_info "Migrating previous $prev_name to $(ds_service_name) (keeping old config/state intact)..."
    mkdir -p -- "$backup_dir/prev" || return 1
    if [[ -f "$prev_path" || -L "$prev_path" ]]; then
        if ! ds_copy_backup "$prev_path" "$backup_dir/prev/$prev_name"; then
            ds_error "Failed to back up previous unit $prev_path before migration."
            return 1
        fi
        DS_PREV_UNIT_BACKUP="$backup_dir/prev/$prev_name"
    fi

    ds_systemctl stop "$prev_name" >/dev/null 2>&1 || true
    ds_systemctl disable "$prev_name" >/dev/null 2>&1 || true
    rm -f -- "$wants_link" 2>/dev/null || true

    if [[ -f "$prev_path" || -L "$prev_path" ]]; then
        if ! rm -f -- "$prev_path"; then
            ds_error "Could not remove migrated unit file $prev_path"
            return 1
        fi
        DS_MIGRATED_PREV=1
    fi

    ds_systemctl daemon-reload >/dev/null 2>&1 || true
    if ds_service_is_active "$prev_name"; then
        ds_error "Previous service $prev_name is still active after stopping it."
        return 1
    fi
    ds_info "Previous $prev_name is stopped and disabled; backup saved in $backup_dir/prev."
    return 0
}

ds_cmd_start() {
    if ! ds_user_systemd_available; then
        if [[ ! -f "$(ds_autostart_path)" && ! -x "$(ds_bin_path)" ]]; then
            ds_error "screencli service is not installed. Run 'screencli install' first."
            return 1
        fi
        ds_nonsystemd_start
        return $?
    fi
    if ! ds_check_user_systemd; then
        return 1
    fi
    local name unit_path
    name="$(ds_service_name)"
    unit_path="$(ds_service_path)"

    if [[ ! -f "$unit_path" ]] && ! ds_systemctl cat "$name" >/dev/null 2>&1; then
        ds_error "screencli service is not installed. Run 'screencli install' first."
        return 1
    fi

    # Avoid duplicate fallback watchers if legacy or previous unit is still active
    local legacy_name prev_name
    legacy_name="$(ds_legacy_service_name)"
    prev_name="$(ds_prev_service_name)"
    if ds_service_is_active "$legacy_name"; then
        ds_warn "Legacy $legacy_name is running; stopping it so only one fallback monitor runs."
        ds_systemctl stop "$legacy_name" >/dev/null 2>&1 || true
    fi
    if ds_service_is_active "$prev_name"; then
        ds_warn "Previous $prev_name is running; stopping it so only one fallback monitor runs."
        ds_systemctl stop "$prev_name" >/dev/null 2>&1 || true
    fi

    if ds_service_is_active "$name"; then
        ds_out "screencli service is already running (active)."
        return 0
    fi

    ds_systemctl daemon-reload >/dev/null 2>&1 || true
    if ! ds_systemctl start "$name" >/dev/null 2>&1; then
        ds_error "Failed to start $name. Check logs: journalctl --user -u $name -n 50"
        return 1
    fi
    if ! ds_service_is_active "$name"; then
        ds_error "$name did not become active after start. Check: journalctl --user -u $name -n 50"
        return 1
    fi
    ds_out "screencli service started (active)."
    return 0
}

ds_cmd_stop() {
    if ! ds_user_systemd_available; then
        ds_nonsystemd_stop
        return $?
    fi
    if ! ds_check_user_systemd; then
        return 1
    fi
    local name
    name="$(ds_service_name)"
    if ! ds_service_is_active "$name"; then
        ds_out "screencli service is not running."
        return 0
    fi
    if ! ds_systemctl stop "$name" >/dev/null 2>&1 || ds_service_is_active "$name"; then
        ds_error "Failed to stop $name. Check: systemctl --user status $name"
        return 1
    fi
    ds_out "screencli service stopped (still enabled for future logins; run 'screencli start' to start it again)."
    return 0
}

# ---------------------------------------------------------------------------
# Non-systemd fallback: XDG autostart + flock/PID-file daemon lifecycle.
# Used automatically whenever `systemctl --user` is unavailable (elogind, runit,
# OpenRC, or sessions without a reachable user systemd manager).
# ---------------------------------------------------------------------------

ds_user_systemd_available() {
    command -v systemctl >/dev/null 2>&1 || return 1
    ds_systemctl show-environment >/dev/null 2>&1
}

ds_service_manager() {
    if ds_user_systemd_available; then
        printf 'systemd'
    else
        printf 'none'
    fi
}

ds_autostart_dir() {
    printf '%s/autostart' "${XDG_CONFIG_HOME:-$HOME/.config}"
}

ds_autostart_path() {
    printf '%s/screencli.desktop' "$(ds_autostart_dir)"
}

ds_pid_file() {
    printf '%s/screencli.pid' "$(ds_state_dir)"
}

ds_render_autostart() {
    local bin
    bin="$(ds_bin_path)"
    cat <<EOF
[Desktop Entry]
Type=Application
Name=ScreenCLI Fallback
Comment=Restores laptop display when external monitor disconnects
# Managed by screencli (marker: screencli-autostart)
Exec=$(ds_systemd_quote_arg "$bin") daemon
Terminal=false
X-GNOME-Autostart-enabled=true
EOF
}

ds_autostart_is_managed() {
    local p="${1:-$(ds_autostart_path)}"
    [[ -f "$p" ]] && grep -qE 'screencli-autostart|display-switch-autostart' "$p" 2>/dev/null
}

ds_autostart_is_enabled() {
    ds_autostart_is_managed "$(ds_autostart_path)"
}

ds_install_autostart() {
    # ds_install_autostart <restore_dir>
    local restore_dir="$1" p orig_list created_list
    p="$(ds_autostart_path)"
    orig_list="$restore_dir/autostart_orig.list"
    created_list="$restore_dir/autostart_created.list"
    mkdir -p -- "$restore_dir" "$(ds_autostart_dir)" || return 1

    if [[ -f "$p" ]] && ! ds_autostart_is_managed "$p"; then
        local listed=0 ep _rest
        if [[ -f "$orig_list" ]]; then
            while IFS=$'\t' read -r ep _rest || [[ -n "$ep" ]]; do
                [[ "$ep" == "$p" ]] && listed=1
            done < "$orig_list"
        fi
        if (( listed == 0 )); then
            cp -p -- "$p" "$restore_dir/autostart.orig" || return 1
            printf '%s\t%s\n' "$p" "$restore_dir/autostart.orig" >> "$orig_list"
        fi
    elif [[ ! -e "$p" ]]; then
        if [[ ! -f "$created_list" ]] || ! grep -Fxq -- "$p" "$created_list" 2>/dev/null; then
            printf '%s\n' "$p" >> "$created_list"
        fi
    fi

    ds_render_autostart | ds_atomic_write "$p" 0644
}

ds_uninstall_autostart() {
    local restore_dir="$1" p orig_bak tmp failed=0
    if [[ ! -d "$restore_dir" ]]; then
        if ds_autostart_is_enabled; then
            local ap
            ap="$(ds_autostart_path)"
            if ! rm -f -- "$ap"; then
                ds_error "Failed to remove managed autostart file: $ap"
                return 1
            fi
        fi
        return 0
    fi
    if [[ -f "$restore_dir/autostart_orig.list" ]]; then
        while IFS=$'\t' read -r p orig_bak || [[ -n "$p" ]]; do
            [[ -n "$p" ]] || continue
            if [[ -z "$orig_bak" || ! -f "$orig_bak" ]]; then
                ds_error "Missing backup for pre-existing autostart file $p (${orig_bak:-unset}); cannot restore."
                failed=1
                continue
            fi
            if [[ ! -e "$p" && ! -L "$p" ]] || ds_autostart_is_managed "$p"; then
                if ! mkdir -p -- "$(dirname -- "$p")"; then
                    ds_error "Failed creating directory for autostart file: $p"
                    failed=1
                    continue
                fi
                tmp="${p}.ds-restore"
                if cp -p -- "$orig_bak" "$tmp" 2>/dev/null && mv -f -- "$tmp" "$p"; then
                    ds_info "Restored pre-existing autostart file: $p"
                else
                    rm -f -- "$tmp" 2>/dev/null || true
                    ds_error "Failed restoring pre-existing autostart file: $p"
                    failed=1
                fi
            else
                ds_warn "Autostart file $p was replaced by user; leaving current file in place."
            fi
        done < "$restore_dir/autostart_orig.list"
    fi
    if [[ -f "$restore_dir/autostart_created.list" ]]; then
        while IFS= read -r p || [[ -n "$p" ]]; do
            [[ -n "$p" ]] || continue
            if [[ -f "$p" ]] && ds_autostart_is_managed "$p"; then
                if ! rm -f -- "$p"; then
                    ds_error "Failed removing managed autostart file: $p"
                    failed=1
                fi
            fi
        done < "$restore_dir/autostart_created.list"
    fi
    return "$failed"
}

ds_pid_is_our_daemon() {
    # Strictly verifies PID belongs to a live screencli/display-switch daemon process before any signal.
    local pid="$1" arg found_bin=0 found_daemon=0
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    (( pid > 1 )) || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    [[ -r "/proc/$pid/cmdline" ]] || return 1
    while IFS= read -r -d '' arg; do
        case "$arg" in
            *screencli*|*display-switch*) found_bin=1 ;;
            daemon) found_daemon=1 ;;
        esac
    done < "/proc/$pid/cmdline" 2>/dev/null
    (( found_bin == 1 && found_daemon == 1 ))
}

ds_nonsystemd_pid() {
    local pf pid
    pf="$(ds_pid_file)"
    [[ -f "$pf" ]] || return 1
    pid="$(head -n 1 "$pf" 2>/dev/null | tr -d '[:space:]' || true)"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$pid"
}

ds_nonsystemd_is_active() {
    local pid
    pid="$(ds_nonsystemd_pid)" || return 1
    if ds_pid_is_our_daemon "$pid"; then
        return 0
    fi
    rm -f -- "$(ds_pid_file)" 2>/dev/null || true
    return 1
}

ds_nonsystemd_start() {
    local bin pid_file log_file
    bin="$(ds_bin_path)"
    pid_file="$(ds_pid_file)"
    log_file="$(ds_log_file)"
    mkdir -p -- "$(ds_state_dir)" "$(dirname -- "$log_file")" || return 1

    if ds_nonsystemd_is_active; then
        ds_out "screencli service is already running (active)."
        return 0
    fi

    local launch_bin="$bin"
    if [[ ! -x "$launch_bin" ]]; then
        if [[ -n "${DS_MAIN_SCRIPT:-}" && -f "${DS_MAIN_SCRIPT:-}" ]]; then
            launch_bin="$DS_MAIN_SCRIPT"
        else
            ds_error "screencli service is not installed. Run 'screencli install' first."
            return 1
        fi
    fi

    rm -f -- "$pid_file" 2>/dev/null || true
    setsid bash -c '
        pf="$1"; shift
        printf "%s\n" "$$" > "$pf.tmp.$$" && mv -f -- "$pf.tmp.$$" "$pf"
        exec "$@"
    ' _ "$pid_file" "$launch_bin" daemon >> "$log_file" 2>&1 < /dev/null &

    local i
    for (( i = 0; i < 30; i++ )); do
        if ds_nonsystemd_is_active; then
            ds_out "screencli service started (active, non-systemd PID $(ds_nonsystemd_pid))."
            return 0
        fi
        sleep 0.1
    done
    ds_error "Failed to start screencli daemon in non-systemd mode. Check logs: $log_file"
    return 1
}

ds_nonsystemd_stop() {
    local pid pf
    pf="$(ds_pid_file)"
    if ! ds_nonsystemd_is_active; then
        rm -f -- "$pf" 2>/dev/null || true
        ds_out "screencli service is not running."
        return 0
    fi
    pid="$(ds_nonsystemd_pid)"
    if ds_pid_is_our_daemon "$pid"; then
        kill "$pid" 2>/dev/null || true
        local i
        for (( i = 0; i < 30; i++ )); do
            if ! ds_pid_is_our_daemon "$pid"; then break; fi
            sleep 0.1
        done
        if ds_pid_is_our_daemon "$pid"; then
            kill -9 "$pid" 2>/dev/null || true
        fi
    fi
    rm -f -- "$pf" 2>/dev/null || true
    ds_out "screencli service stopped (still enabled for future logins; run 'screencli start' to start it again)."
    return 0
}
