# shellcheck shell=bash
# lib/install.sh — safe install and complete uninstallation with backups and legacy migration.

ds_repo_root() {
    if [[ -n "${DS_BUNDLED:-}" ]]; then
        return 0
    fi
    local top
    top="$(cd -- "$(dirname -- "${DS_MAIN_SCRIPT:-$0}")" >/dev/null 2>&1 && pwd)"
    printf '%s' "$(dirname -- "$top")"
}

ds_resolve_bundle_source() {
    # Prints path to a self-contained single-file bundle to install.
    if [[ -n "${DS_BUNDLED:-}" ]]; then
        local self
        self="$(readlink -f -- "${DS_MAIN_SCRIPT:-$0}" 2>/dev/null || printf '%s' "${DS_MAIN_SCRIPT:-$0}")"
        if [[ ! -f "$self" ]]; then
            ds_error "Cannot locate running bundle ($self)."
            return 1
        fi
        printf '%s' "$self"
        return 0
    fi

    local root build_out
    root="$(ds_repo_root)"
    if [[ -z "$root" || ! -f "$root/build.sh" ]]; then
        ds_error "Running unbundled without build.sh; cannot produce self-contained binary."
        ds_error "Run 'bash build.sh' in the repository and then './dist/screencli install'."
        return 1
    fi
    if ! build_out="$(bash "$root/build.sh" 2>&1)"; then
        ds_error "Bundle build failed: $build_out"
        return 1
    fi
    if [[ ! -f "$root/dist/screencli" ]]; then
        ds_error "build.sh succeeded but $root/dist/screencli was not created."
        return 1
    fi
    printf '%s' "$root/dist/screencli"
}

ds_install_file_atomic() {
    # ds_install_file_atomic <src> <dest> <mode> — atomic rename so running script never truncates
    local src="$1" dest="$2" mode="$3"
    local dir tmp
    dir="$(dirname -- "$dest")"
    mkdir -p -- "$dir" || {
        ds_error "Cannot create directory $dir"
        return 1
    }
    tmp="$(mktemp "$dir/.ds-install.XXXXXX")" || return 1
    if ! cp -- "$src" "$tmp"; then
        rm -f -- "$tmp"
        ds_error "Failed copying $src"
        return 1
    fi
    chmod "$mode" "$tmp" || { rm -f -- "$tmp"; return 1; }
    if ! mv -f -- "$tmp" "$dest"; then
        rm -f -- "$tmp"
        ds_error "Failed replacing $dest"
        return 1
    fi
    return 0
}

ds_fish_completions_path() {
    printf '%s/fish/completions/screencli.fish' "${XDG_CONFIG_HOME:-$HOME/.config}"
}

ds_bash_completions_path() {
    printf '%s/bash-completion/completions/screencli' "${XDG_DATA_HOME:-$HOME/.local/share}"
}

ds_is_managed_completion_file() {
    local p="$1"
    grep -qE '# (Fish|Bash) completions for (screencli|display-switch)' "$p" 2>/dev/null
}

ds_install_completions() {
    # Uses persistent restore snapshot dir to remember what we created vs overwrote.
    local restore_dir="$1"
    local fish_p bash_p tmpdir
    fish_p="$(ds_fish_completions_path)"
    bash_p="$(ds_bash_completions_path)"
    tmpdir="$(mktemp -d)" || return 1

    ds_fish_completions_text > "$tmpdir/fish"
    ds_bash_completions_text > "$tmpdir/bash"

    local p kind
    for kind in fish bash; do
        if [[ "$kind" == "fish" ]]; then p="$fish_p"; else p="$bash_p"; fi
        if [[ -e "$p" ]]; then
            # Already managed by us? Refresh without touching original pre-install backups.
            if ds_is_managed_completion_file "$p"; then
                if [[ "$kind" == "fish" ]]; then
                    ds_install_file_atomic "$tmpdir/fish" "$p" 0644 || { rm -rf -- "$tmpdir"; return 1; }
                else
                    ds_install_file_atomic "$tmpdir/bash" "$p" 0644 || { rm -rf -- "$tmpdir"; return 1; }
                fi
                continue
            fi
            # Pre-existing non-managed completion file: back up once in restore dir
            local already_listed=0 ep _
            if [[ -f "$restore_dir/completions_orig.list" ]]; then
                while IFS=$'\t' read -r ep _ || [[ -n "$ep" ]]; do
                    if [[ "$ep" == "$p" ]]; then already_listed=1; break; fi
                done < "$restore_dir/completions_orig.list"
            fi
            if (( already_listed == 0 )); then
                mkdir -p -- "$restore_dir/completions_orig"
                local bname
                bname="$(printf '%s' "$p" | sha256sum | cut -c1-16)"
                cp -p -- "$p" "$restore_dir/completions_orig/$bname" || true
                printf '%s\t%s\n' "$p" "$restore_dir/completions_orig/$bname" >> "$restore_dir/completions_orig.list"
            fi
        else
            # Newly created by us: record once so uninstall removes it
            touch "$restore_dir/completions_created.list"
            if ! grep -Fxq -- "$p" "$restore_dir/completions_created.list" 2>/dev/null; then
                printf '%s\n' "$p" >> "$restore_dir/completions_created.list"
            fi
        fi
        if [[ "$kind" == "fish" ]]; then
            ds_install_file_atomic "$tmpdir/fish" "$p" 0644 || { rm -rf -- "$tmpdir"; return 1; }
        else
            ds_install_file_atomic "$tmpdir/bash" "$p" 0644 || { rm -rf -- "$tmpdir"; return 1; }
        fi
    done
    rm -rf -- "$tmpdir"
    return 0
}

ds_uninstall_completions() {
    local restore_dir="$1"
    local p orig_bak tmp failed=0

    if [[ -f "$restore_dir/completions_orig.list" ]]; then
        while IFS=$'\t' read -r p orig_bak || [[ -n "$p" ]]; do
            [[ -n "$p" ]] || continue
            if [[ -z "$orig_bak" || ! -f "$orig_bak" ]]; then
                ds_error "Missing backup for pre-existing completion file $p (${orig_bak:-unset}); cannot restore."
                failed=1
                continue
            fi
            if [[ ! -f "$p" && ! -L "$p" ]] || ds_is_managed_completion_file "$p"; then
                if ! mkdir -p -- "$(dirname -- "$p")"; then
                    ds_error "Failed creating directory for completion file: $p"
                    failed=1
                    continue
                fi
                tmp="${p}.ds-restore"
                if cp -p -- "$orig_bak" "$tmp" 2>/dev/null && mv -f -- "$tmp" "$p"; then
                    ds_info "Restored pre-existing completion file: $p"
                else
                    rm -f -- "$tmp" 2>/dev/null || true
                    ds_error "Failed restoring pre-existing completion file: $p"
                    failed=1
                fi
            else
                ds_warn "Completion file $p was replaced by user; leaving current file in place."
            fi
        done < "$restore_dir/completions_orig.list"
    fi

    if [[ -f "$restore_dir/completions_created.list" ]]; then
        while IFS= read -r p || [[ -n "$p" ]]; do
            [[ -n "$p" ]] || continue
            [[ -f "$p" ]] || continue
            if ds_is_managed_completion_file "$p"; then
                if rm -f -- "$p"; then
                    ds_info "Removed managed completion file: $p"
                else
                    ds_error "Failed removing managed completion file: $p"
                    failed=1
                fi
            else
                ds_warn "Completion file $p was modified; leaving it in place."
            fi
        done < "$restore_dir/completions_created.list"
    fi
    return "$failed"
}

ds_cmd_install() {
    local usage="Usage: screencli install [--noctalia | --no-noctalia] [--no-start] [--tv-output NAME] [--laptop-output NAME] [--laptop-scale SCALE]"
    local noc_override="" no_start=0 opt_tv="" opt_lap="" opt_scale=""

    while (( $# > 0 )); do
        case "$1" in
            --noctalia) noc_override="yes"; shift ;;
            --no-noctalia) noc_override="no"; shift ;;
            --no-start) no_start=1; shift ;;
            --tv-output)
                [[ $# -ge 2 ]] || { ds_error "--tv-output requires a value."; return 2; }
                opt_tv="$2"; shift 2 ;;
            --laptop-output)
                [[ $# -ge 2 ]] || { ds_error "--laptop-output requires a value."; return 2; }
                opt_lap="$2"; shift 2 ;;
            --laptop-scale)
                [[ $# -ge 2 ]] || { ds_error "--laptop-scale requires a value."; return 2; }
                opt_scale="$2"; shift 2 ;;
            -h|--help) ds_out "$usage"; return 0 ;;
            *) ds_error "Unknown option for install: $1"; ds_out "$usage"; return 2 ;;
        esac
    done

    if ! ds_require_non_root "install"; then
        return 1
    fi

    local missing=()
    local c bk_miss bk
    for c in jq python3 flock; do
        if ! command -v "$c" >/dev/null 2>&1; then
            missing+=("$c")
        fi
    done
    bk_miss="$(ds_backend_cli_missing_for "$(ds_backend_name)")"
    if [[ -n "$bk_miss" ]]; then
        for c in $bk_miss; do missing+=("$c"); done
    fi
    if (( ${#missing[@]} > 0 )); then
        ds_error "Required commands not found in PATH: ${missing[*]}"
        ds_print_dep_guidance
        ds_error "Install the packages above manually as admin, then re-run this installer as your normal user WITHOUT sudo."
        return 1
    fi
    if ds_user_systemd_available; then
        ds_check_user_systemd || return 1
    else
        ds_info "systemd user manager not reachable: using non-systemd fallback (XDG autostart + PID-file daemon)."
    fi

    # Load and validate configuration (existing file + env/CLI overrides)
    if ! ds_load_config; then
        ds_error "Invalid existing configuration. Please fix it or remove $(ds_config_path) before installing."
        return 1
    fi
    [[ -n "$opt_tv" ]] && TV_OUTPUT="$opt_tv"
    [[ -n "$opt_lap" ]] && LAPTOP_OUTPUT="$opt_lap"
    [[ -n "$opt_scale" ]] && LAPTOP_SCALE="$opt_scale"
    if [[ -n "$noc_override" ]]; then
        NOCTALIA_INTEGRATION="$noc_override"
    fi
    if ! ds_validate_config; then
        return 1
    fi

    local cfg_file cfg_existed_now=0 legacy_cfg_file
    cfg_file="$(ds_config_path)"
    legacy_cfg_file="$(ds_legacy_config_path)"
    [[ -f "$cfg_file" ]] && cfg_existed_now=1

    # 1. Timestamped safety backup of everything that could change
    local ts_backup
    ts_backup="$(ds_new_backup_dir)" || {
        ds_error "Could not create backup directory under $(ds_backups_dir)."
        return 1
    }
    ds_info "Backup directory: $ts_backup"
    ds_copy_backup "$cfg_file" "$ts_backup/config" || { ds_error "Failed backing up config."; return 1; }
    if (( cfg_existed_now == 0 )) && [[ -f "$legacy_cfg_file" ]]; then
        ds_copy_backup "$legacy_cfg_file" "$ts_backup/legacy-display-switch-config" || true
    fi
    ds_copy_backup "$(ds_bin_path)" "$ts_backup/screencli" || true
    ds_copy_backup "$(ds_compat_bin_path)" "$ts_backup/display-switch" || true
    ds_copy_backup "$(ds_service_path)" "$ts_backup/screencli.service" || true
    ds_copy_backup "$(ds_prev_service_path)" "$ts_backup/display-switch.service" || true
    ds_copy_backup "$(ds_fish_completions_path)" "$ts_backup/completions-fish" || true
    ds_copy_backup "$(ds_bash_completions_path)" "$ts_backup/completions-bash" || true
    ds_copy_backup "$(ds_autostart_path)" "$ts_backup/screencli.desktop" || true
    ds_noctalia_backup_files "$ts_backup/noctalia-pre" || true

    # 2. Persistent pre-first-install restore snapshot (never clobbered by reinstall)
    local restore_dir
    restore_dir="$(ds_state_dir)/restore"
    mkdir -p -- "$restore_dir" || return 1
    chmod 0700 "$restore_dir" 2>/dev/null || true

    if [[ ! -f "$restore_dir/config_existed" ]]; then
        printf '%s\n' "$cfg_existed_now" > "$restore_dir/config_existed"
        if (( cfg_existed_now == 1 )); then
            ds_copy_backup "$cfg_file" "$restore_dir/config.orig" || true
        fi
    fi

    # 3. Migrate legacy fallback service and previous display-switch.service
    #    (prevents duplicate background loops; keeps old config/state files untouched)
    local legacy_migrated_now=0
    ds_migrate_legacy_service "$ts_backup" || {
        ds_error "Legacy service migration failed. No further changes were made to your new service."
        return 1
    }
    legacy_migrated_now="$DS_MIGRATED_LEGACY"
    if (( legacy_migrated_now == 1 )) || [[ -n "${DS_LEGACY_UNIT_BACKUP:-}" ]]; then
        if [[ ! -f "$restore_dir/legacy_migrated" ]]; then
            printf '1\n' > "$restore_dir/legacy_migrated"
            if [[ -n "${DS_LEGACY_UNIT_BACKUP:-}" && -f "$DS_LEGACY_UNIT_BACKUP" ]]; then
                mkdir -p -- "$restore_dir/legacy"
                cp -p -- "$DS_LEGACY_UNIT_BACKUP" "$restore_dir/legacy/$(ds_legacy_service_name)"
                printf '1\n' > "$restore_dir/legacy_unit_existed"
            else
                printf '0\n' > "$restore_dir/legacy_unit_existed"
            fi
        fi
    elif [[ ! -f "$restore_dir/legacy_migrated" ]]; then
        printf '0\n' > "$restore_dir/legacy_migrated"
    fi

    ds_migrate_prev_service "$ts_backup" || {
        ds_error "Previous display-switch.service migration failed. No further changes were made to your new service."
        return 1
    }
    if (( ${DS_MIGRATED_PREV:-0} == 1 )) || [[ -n "${DS_PREV_UNIT_BACKUP:-}" ]]; then
        if [[ ! -f "$restore_dir/prev_migrated" ]]; then
            printf '1\n' > "$restore_dir/prev_migrated"
            if [[ -n "${DS_PREV_UNIT_BACKUP:-}" && -f "$DS_PREV_UNIT_BACKUP" ]]; then
                mkdir -p -- "$restore_dir/prev"
                cp -p -- "$DS_PREV_UNIT_BACKUP" "$restore_dir/prev/$(ds_prev_service_name)"
            fi
        fi
    fi

    # 4. Write configuration file (preserve existing config unless new / CLI monitor overrides given.
    #    If migrating from ~/.config/display-switch/config, copy it safely without deleting the old file.
    #    --noctalia/--no-noctalia are install-time actions and do not rewrite an existing config file.)
    if (( cfg_existed_now == 0 )) && [[ -z "$opt_tv$opt_lap$opt_scale" ]] && [[ -f "$legacy_cfg_file" ]]; then
        if ! ds_install_file_atomic "$legacy_cfg_file" "$cfg_file" 0644; then
            ds_error "Failed copying legacy configuration from $legacy_cfg_file to $cfg_file"
            return 1
        fi
        ds_load_config || return 1
        ds_info "Migrated configuration to $cfg_file (original preserved at $legacy_cfg_file)."
    elif (( cfg_existed_now == 0 )) || [[ -n "$opt_tv$opt_lap$opt_scale" ]]; then
        if ! ds_save_config; then
            ds_error "Failed writing configuration file $cfg_file"
            return 1
        fi
        ds_info "Configuration written to $cfg_file"
    else
        # Keep user's existing config file untouched, but ensure runtime variables reflect it
        ds_load_config || return 1
        ds_info "Keeping existing configuration at $cfg_file (backed up in $ts_backup)."
    fi

    # 5. Build/locate self-contained binary and install atomically + compatibility alias symlink
    local bundle_src target_bin compat_bin
    bundle_src="$(ds_resolve_bundle_source)" || return 1
    target_bin="$(ds_bin_path)"
    compat_bin="$(ds_compat_bin_path)"
    if ! ds_install_file_atomic "$bundle_src" "$target_bin" 0755; then
        ds_error "Failed installing executable to $target_bin"
        return 1
    fi
    ds_info "Installed executable: $target_bin"
    if [[ ! -e "$compat_bin" && ! -L "$compat_bin" ]]; then
        if ln -sf -- "screencli" "$compat_bin"; then
            ds_info "Installed compatibility alias: $compat_bin -> screencli"
        else
            ds_warn "Could not create compatibility alias symlink $compat_bin (non-fatal)."
        fi
    elif [[ -L "$compat_bin" && "$(readlink "$compat_bin" 2>/dev/null || true)" == "screencli" ]]; then
        :
    elif [[ -f "$compat_bin" ]] && { grep -q 'DS_VERSION=' "$compat_bin" 2>/dev/null || grep -q 'display-switch daemon' "$compat_bin" 2>/dev/null; }; then
        if ln -sf -- "screencli" "$compat_bin"; then
            ds_info "Updated compatibility alias: $compat_bin -> screencli (previous binary backed up in $ts_backup)."
        else
            ds_warn "Could not replace $compat_bin with compatibility alias symlink (non-fatal)."
        fi
    else
        ds_warn "$compat_bin exists and is not managed by ScreenCLI; left untouched."
    fi

    # 6. Install background fallback service (systemd user unit OR XDG autostart + PID daemon)
    if ds_user_systemd_available; then
        if ! ds_render_unit | ds_atomic_write "$(ds_service_path)" 0644; then
            ds_error "Failed writing systemd unit $(ds_service_path)"
            return 1
        fi
        if command -v systemd-analyze >/dev/null 2>&1; then
            local verify_out
            if ! verify_out="$(systemd-analyze --user verify "$(ds_service_path)" 2>&1)"; then
                ds_warn "systemd-analyze reported a warning for the unit: $verify_out"
            fi
        fi

        ds_systemctl daemon-reload >/dev/null 2>&1 || true
        if ! ds_systemctl enable "$(ds_service_name)" >/dev/null 2>&1; then
            ds_error "Failed to enable $(ds_service_name) with systemctl --user."
            return 1
        fi

        local name
        name="$(ds_service_name)"
        if (( no_start == 0 )); then
            if ! ds_systemctl restart "$name" >/dev/null 2>&1; then
                ds_error "Failed to start $name. Check logs: journalctl --user -u $name -n 50"
                return 1
            fi
            sleep 0.3
            if ! ds_service_is_active "$name"; then
                ds_error "$name did not become active. Check: systemctl --user status $name and journalctl --user -u $name"
                return 1
            fi
        else
            ds_info "Service enabled but not started (--no-start)."
        fi

        # Safety double-check: legacy fallback service must not run alongside ours
        local legacy_name
        legacy_name="$(ds_legacy_service_name)"
        if ds_service_is_active "$legacy_name"; then
            ds_warn "Legacy $legacy_name became active; stopping it to prevent duplicate fallback loops."
            ds_systemctl stop "$legacy_name" >/dev/null 2>&1 || true
        fi
    else
        if ! ds_install_autostart "$restore_dir"; then
            ds_error "Failed writing XDG autostart file $(ds_autostart_path)"
            return 1
        fi
        if (( no_start == 0 )); then
            if ! ds_nonsystemd_start; then
                ds_error "Failed to start screencli daemon in non-systemd mode."
                return 1
            fi
        else
            ds_info "Autostart entry installed but daemon not started (--no-start)."
        fi
    fi

    # 7. Completions
    ds_install_completions "$restore_dir" || ds_warn "Could not install shell completions (non-fatal)."

    # 8. Noctalia integration (optional)
    if ds_noctalia_install "$noc_override"; then
        :
    else
        if [[ "$noc_override" == "yes" ]]; then
            ds_error "Noctalia integration was explicitly requested (--noctalia) but failed."
            return 1
        fi
        ds_warn "Noctalia button integration encountered a problem (core display switching and service are installed)."
    fi

    # 9. Record install metadata for `status`
    {
        printf 'VERSION=%s\n' "$(ds_toml_quote "$DS_VERSION")"
        printf 'INSTALLED_AT=%s\n' "$(ds_toml_quote "$(date '+%Y-%m-%d %H:%M:%S')")"
        printf 'BIN_PATH=%s\n' "$(ds_toml_quote "$target_bin")"
    } | ds_atomic_write "$(ds_install_state_path)" 0644 || true

    if ! ds_backend_reachable "$(ds_backend_name)"; then
        ds_warn "Display backend $(ds_backend_name) is not reachable from this shell right now. Mode switching requires an active graphical session."
    fi

    ds_out ""
    ds_out "ScreenCLI $DS_VERSION installed successfully."
    ds_out "  Executable : $target_bin (alias: $compat_bin)"
    ds_out "  Config     : $cfg_file"
    if ds_user_systemd_available; then
        ds_out "  User unit  : $(ds_service_path) ($(if (( no_start == 0 )); then printf 'enabled, active'; else printf 'enabled, stopped'; fi))"
    else
        ds_out "  Autostart  : $(ds_autostart_path) ($(if (( no_start == 0 )); then printf 'enabled, active'; else printf 'enabled, stopped'; fi))"
        ds_out "  Service mgr: non-systemd (PID file $(ds_pid_file))"
    fi
    if [[ -f "$restore_dir/legacy_migrated" ]] && grep -qx '1' "$restore_dir/legacy_migrated"; then
        ds_out "  Legacy     : tv-display-fallback.service migrated (backed up; legacy scripts left untouched)"
    fi
    if [[ -f "$restore_dir/prev_migrated" ]] && grep -qx '1' "$restore_dir/prev_migrated"; then
        ds_out "  Migrated   : display-switch.service migrated to screencli.service (old config/state preserved)"
    fi
    ds_out "  Backups    : $ts_backup"
    ds_out ""
    ds_out "Commands: screencli toggle | tv | laptop | dual | all | external | select | list | start | stop | status | test"
    ds_out "Alias: display-switch remains available for backward compatibility."
    ds_out "Note: run 'hash -r' in bash if your shell cached an old path, or open a new terminal."
    return 0
}

ds_cmd_uninstall() {
    local usage="Usage: screencli uninstall [--keep-config] [--no-restore-legacy] [--purge]"
    local keep_config=0 no_restore_legacy=0 purge=0

    while (( $# > 0 )); do
        case "$1" in
            --keep-config) keep_config=1; shift ;;
            --no-restore-legacy) no_restore_legacy=1; shift ;;
            --purge) purge=1; shift ;;
            -h|--help) ds_out "$usage"; return 0 ;;
            *) ds_error "Unknown option for uninstall: $1"; ds_out "$usage"; return 2 ;;
        esac
    done

    if ! ds_require_non_root "uninstall"; then
        return 1
    fi

    local name legacy_name
    name="$(ds_service_name)"
    legacy_name="$(ds_legacy_service_name)"
    local uninstall_failed=0

    # 1. Backup everything we manage before stopping services or removing anything.
    #    Essential files (if present) MUST back up cleanly or uninstall aborts with zero changes.
    #    Optional files (install.state, log) warn on backup failure but do not block uninstall.
    local ts_backup
    ts_backup="$(ds_new_backup_dir)" || {
        ds_error "Could not create backup directory for uninstall safety backup."
        return 1
    }
    local bdir="$ts_backup/uninstall"
    mkdir -p -- "$bdir" || {
        ds_error "Could not create uninstall safety backup directory: $bdir"
        return 1
    }
    chmod 0700 "$bdir" 2>/dev/null || true

    local bak_pair bak_src bak_dest
    for bak_pair in \
        "$(ds_bin_path):$bdir/screencli" \
        "$(ds_service_path):$bdir/screencli.service" \
        "$(ds_config_path):$bdir/config" \
        "$(ds_state_dir)/restore:$bdir/restore-snapshot"; do
        bak_src="${bak_pair%%:*}"
        bak_dest="${bak_pair#*:}"
        if ! ds_copy_backup "$bak_src" "$bak_dest"; then
            ds_error "Failed creating safety backup for essential path $bak_src; aborting uninstall before making any changes."
            return 1
        fi
    done
    if ! ds_noctalia_backup_files "$bdir/noctalia"; then
        ds_error "Failed creating safety backup for Noctalia files; aborting uninstall before making any changes."
        return 1
    fi
    ds_copy_backup "$(ds_install_state_path)" "$bdir/install.state" || \
        ds_warn "Could not back up optional install state file ($(ds_install_state_path)); continuing uninstall."
    ds_copy_backup "$(ds_log_file)" "$bdir/screencli.log" || \
        ds_warn "Could not back up optional log file ($(ds_log_file)); continuing uninstall."

    # 2. Stop & disable our background service (systemd unit and/or non-systemd daemon + autostart)
    local svc_failed=0 wants_link unit_path
    wants_link="$(ds_systemd_user_dir)/default.target.wants/$name"
    unit_path="$(ds_service_path)"
    if ! ds_nonsystemd_stop >/dev/null 2>&1; then
        ds_error "Failed to stop non-systemd screencli daemon."
        svc_failed=1
    fi
    if ds_user_systemd_available; then
        if ds_service_is_active "$name"; then
            if ! ds_systemctl stop "$name" >/dev/null 2>&1 || ds_service_is_active "$name"; then
                ds_error "Failed to stop $name with systemctl --user."
                svc_failed=1
            fi
        fi
        if ds_service_is_enabled "$name" || [[ -L "$wants_link" ]]; then
            if ! ds_systemctl disable "$name" >/dev/null 2>&1 || ds_service_is_enabled "$name"; then
                ds_error "Failed to disable $name with systemctl --user."
                svc_failed=1
            fi
        fi
    fi
    if [[ -e "$wants_link" || -L "$wants_link" ]]; then
        if ! rm -f -- "$wants_link"; then
            ds_error "Failed to remove unit symlink: $wants_link"
            svc_failed=1
        fi
    fi
    if [[ -e "$unit_path" || -L "$unit_path" ]]; then
        if ! rm -f -- "$unit_path"; then
            ds_error "Failed to remove unit file: $unit_path"
            svc_failed=1
        fi
    fi
    if ds_user_systemd_available; then
        if ! ds_systemctl daemon-reload >/dev/null 2>&1; then
            ds_error "Failed to run 'systemctl --user daemon-reload'."
            svc_failed=1
        fi
        ds_systemctl reset-failed "$name" >/dev/null 2>&1 || true
    fi
    if (( svc_failed == 0 )); then
        ds_info "Removed $name unit (and stopped/disabled it)."
    else
        uninstall_failed=1
    fi

    # 3. Remove our executable (only if it is genuinely a ScreenCLI / Display Switch binary)
    local bin_path compat_path
    bin_path="$(ds_bin_path)"
    compat_path="$(ds_compat_bin_path)"
    if [[ -f "$bin_path" ]]; then
        if grep -q 'DS_VERSION=' "$bin_path" 2>/dev/null || grep -q 'screencli daemon' "$bin_path" 2>/dev/null || grep -q 'display-switch daemon' "$bin_path" 2>/dev/null; then
            if rm -f -- "$bin_path"; then
                ds_info "Removed $bin_path"
            else
                ds_error "Failed to remove executable: $bin_path"
                uninstall_failed=1
            fi
        else
            ds_warn "$bin_path does not look like a ScreenCLI binary; left it untouched."
        fi
    fi
    if [[ -L "$compat_path" && "$(readlink "$compat_path" 2>/dev/null || true)" == "screencli" ]]; then
        if rm -f -- "$compat_path"; then
            ds_info "Removed compatibility alias symlink: $compat_path"
        else
            ds_error "Failed to remove compatibility alias symlink: $compat_path"
            uninstall_failed=1
        fi
    fi

    # 4. Restore Noctalia settings (surgical per-key restore)
    if ! ds_noctalia_uninstall; then
        ds_error "Noctalia restore failed; backups are in $bdir/noctalia."
        uninstall_failed=1
    fi

    # 5. Completions & autostart
    local restore_dir
    restore_dir="$(ds_state_dir)/restore"
    if [[ -d "$restore_dir" ]]; then
        if ! ds_uninstall_completions "$restore_dir"; then
            ds_error "Failed to restore/remove shell completions cleanly."
            uninstall_failed=1
        fi
    fi
    if ! ds_uninstall_autostart "$restore_dir"; then
        ds_error "Failed to restore/remove autostart entry cleanly."
        uninstall_failed=1
    fi

    # 6. Restore migrated legacy service so HDMI-disconnect protection remains after uninstall
    local legacy_restored=0 legacy_restore_state=""
    if (( no_restore_legacy == 0 )); then
        if [[ -f "$restore_dir/legacy_migrated" ]] && grep -qx '1' "$restore_dir/legacy_migrated" 2>/dev/null; then
            if [[ -f "$restore_dir/legacy_unit_existed" ]] && grep -qx '0' "$restore_dir/legacy_unit_existed" 2>/dev/null; then
                ds_warn "Legacy service was active via symlink only at install time; not recreating unit file."
            else
                DS_LEGACY_RESTORE_STATE=""
                if ds_restore_legacy_service "$restore_dir/legacy/$legacy_name"; then
                    legacy_restored=1
                    legacy_restore_state="$DS_LEGACY_RESTORE_STATE"
                else
                    ds_error "Legacy service restore failed ($legacy_name)."
                    uninstall_failed=1
                fi
            fi
        else
            ds_info "No migrated legacy fallback service to restore."
        fi
    else
        ds_info "Skipping legacy service restore (--no-restore-legacy)."
    fi

    # 7. Configuration: keep if requested, restore user's pre-install config if they had one,
    #    otherwise remove the config file we created (a safety copy is in $bdir/config).
    local cfg_dir cfg_target
    cfg_dir="$(ds_config_dir)"
    cfg_target="$(ds_config_path)"
    if (( keep_config == 1 )); then
        ds_info "Kept configuration file (--keep-config): $cfg_target"
    elif [[ -f "$restore_dir/config_existed" ]] && grep -qx '1' "$restore_dir/config_existed" 2>/dev/null; then
        if [[ -f "$restore_dir/config.orig" ]]; then
            if ds_install_file_atomic "$restore_dir/config.orig" "$cfg_target" 0644; then
                ds_info "Restored your pre-install configuration file ($cfg_target)."
            else
                ds_error "Failed restoring pre-install configuration file ($cfg_target)."
                uninstall_failed=1
            fi
        else
            ds_error "Pre-install config backup missing ($restore_dir/config.orig); leaving current $cfg_target untouched."
            uninstall_failed=1
        fi
    else
        if [[ -e "$cfg_target" || -L "$cfg_target" ]]; then
            if rm -f -- "$cfg_target"; then
                rmdir "$cfg_dir" 2>/dev/null || true
                ds_info "Removed configuration file ($cfg_target) (backup saved in $bdir/config)."
            else
                ds_error "Failed removing configuration file ($cfg_target)."
                uninstall_failed=1
            fi
        else
            rmdir "$cfg_dir" 2>/dev/null || true
        fi
    fi

    # 8. Clean restore metadata and state ONLY when all uninstall/restore steps succeeded
    if (( uninstall_failed == 0 )); then
        if [[ -d "$restore_dir" ]]; then
            rm -rf -- "$restore_dir" || {
                ds_error "Failed removing restore metadata directory: $restore_dir"
                uninstall_failed=1
            }
        fi
        rm -f -- "$(ds_install_state_path)" 2>/dev/null || true
    fi

    ds_out ""
    if (( uninstall_failed != 0 )); then
        ds_error "ScreenCLI uninstall completed with errors; restoration metadata was preserved so you can retry."
        ds_out "ScreenCLI uninstall incomplete (see errors above)."
        if [[ -d "$restore_dir" ]]; then
            ds_out "  - Restoration metadata preserved for retry: $restore_dir"
        fi
        if (( legacy_restored == 1 )); then
            if [[ "$legacy_restore_state" == "active" ]]; then
                ds_out "  - Restored legacy $legacy_name (enabled and active)."
            elif [[ "$legacy_restore_state" == "file_only" ]]; then
                ds_out "  - Restored legacy $legacy_name unit file on disk (systemd user manager unavailable)."
            fi
        fi
        ds_out "  - Safety backup of removed files and Noctalia state: $bdir"
        if [[ -d "$(ds_backups_dir)" ]]; then
            ds_out "  - All backups retained in: $(ds_backups_dir)"
        fi
        if (( purge == 1 )); then
            ds_warn "Skipping --purge because uninstall encountered errors; restore metadata and backups were preserved."
        fi
        return 1
    fi

    ds_out "ScreenCLI uninstalled."
    ds_out "  - Removed screencli binary, compatibility alias symlink, background service/autostart, and managed completions."
    if (( legacy_restored == 1 )); then
        if [[ "$legacy_restore_state" == "active" ]]; then
            ds_out "  - Restored legacy $legacy_name (legacy fallback loop active again)."
        elif [[ "$legacy_restore_state" == "file_only" ]]; then
            ds_out "  - Restored legacy $legacy_name unit file on disk (systemd user manager unavailable)."
        fi
    fi
    ds_out "  - Safety backup of removed files and Noctalia state: $bdir"
    if [[ -d "$(ds_backups_dir)" ]]; then
        ds_out "  - All backups retained in: $(ds_backups_dir)"
        ds_out "    (To delete all traces completely, also run: rm -rf \"$(ds_state_dir)\")"
    fi

    if (( purge == 1 )); then
        # Log before deleting so ds_log does not recreate screencli.log afterwards.
        ds_info "Purging logs and runtime state (backups preserved in $(ds_backups_dir))."
        # Remove logs and state files, but NEVER delete safety backups silently.
        local throttle_base
        for throttle_base in "$(ds_runtime_dir)/screencli-throttle" "$(ds_state_dir)/screencli-throttle"; do
            rm -rf -- "$throttle_base" 2>/dev/null || true
        done
        # Remove state files and subdirectories except backups/
        find "$(ds_state_dir)" -mindepth 1 -maxdepth 1 ! -name backups -type d -exec rm -rf {} + 2>/dev/null || true
        find "$(ds_state_dir)" -mindepth 1 -maxdepth 1 ! -name backups -type f -delete 2>/dev/null || true
        ds_out "  - Purged logs and runtime state (backups preserved in $(ds_backups_dir))."
    fi
    return 0
}
