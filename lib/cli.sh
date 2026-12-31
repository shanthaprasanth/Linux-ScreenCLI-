# shellcheck shell=bash
# lib/cli.sh — CLI dispatch, help, and top-level entry function.

ds_usage() {
    cat <<EOF
ScreenCLI $DS_VERSION — multi-monitor display switching and disconnect fallback for Linux

Usage: screencli [--debug] [--config PATH] <command> [options]
Alias: display-switch (kept for backward compatibility during migration)

Commands:
  toggle      Toggle between TV-only and dual-display mode (same as legacy display-mode-toggle)
  tv          TV-only mode (enables and confirms TV first, then disables laptop; safe fallback)
  laptop      Laptop-only mode (enables and confirms laptop first, then disables TV if active)
  dual        Dual-display mode (turns laptop and TV on; always ensures laptop stays on)
  list        List connected/available monitors (with role, state, mode, position, scale)
                --json              Output monitor list as machine-readable JSON
  all         Enable all connected displays (preserving positions, modes and scales)
  external    External-only mode: enable and confirm external target(s), then disable laptop
                [NAME...]           Optional specific external output name(s) (default: all connected externals)
  select      Switch to a chosen subset of monitors
                [NAME...|NUM...]    Names or numbers from 'list'; no args = interactive numbered prompt
  deps        Show distro-specific package guidance for required tools (never runs sudo)
                --json              Output dependency/distro info as JSON
  start       Start the fallback monitor (systemd user service, or non-systemd PID daemon)
  stop        Stop the fallback monitor (stays enabled for next login/autostart)
  status      Show installation, session, service, monitor, and Noctalia status
                --json              Output status as machine-readable JSON
  test        Run automated self-tests and read-only live diagnostics (never switches displays)
                --selftests-only    Only run built-in isolated self-tests
                --repo-suite        Also run the full sandbox test suite (tests/run-tests.sh)
                --live --yes        Also run real display-switching tests (restores prior state)
  install     Install binary, config, completions, user service; migrate legacy fallback;
              optionally configure Noctalia button
                --noctalia          Force-enable Noctalia custom button integration
                --no-noctalia       Disable/skip Noctalia button integration
                --no-start          Enable service but do not start it immediately
                --tv-output NAME    Set TV output connector (default: HDMI-A-1)
                --laptop-output NAME Set laptop output connector (default: eDP-1)
                --laptop-scale S    Set laptop scale (default: 1.5)
  uninstall   Remove screencli and restore pre-install state (backups kept)
                --keep-config       Keep ~/.config/screencli/config
                --no-restore-legacy Do not restore migrated tv-display-fallback.service
                --purge             Also remove logs and state files (backups are kept)
  help        Show this help message
  version     Show version information

Internal command:
  daemon      Run the foreground fallback loop (used by systemd user service or XDG autostart)

Options:
  -h, --help      Show help
  -V, --version   Show version
  --debug         Enable debug stderr messages
  --config PATH   Use an alternate KEY=VALUE configuration file for this invocation

Safety guarantees:
  * Never disables the laptop display unless the TV is connected and confirmed active.
  * If the TV disappears mid-switch or fails to become active, the laptop display is restored.
  * Automatically restores the laptop display when the TV physically disconnects (debounced).
  * Backends: Hyprland, GNOME (Mutter), KDE (KScreen), X11 (XRandR), Sway, wlroots (wlr-randr).
  * Uses systemd user service when available, else XDG autostart + PID file. Never touches PAM/display managers.

Configuration: ~/.config/screencli/config (KEY=VALUE; falls back to ~/.config/display-switch/config).
Logs: ~/.local/state/screencli/screencli.log (also journalctl --user -u screencli.service).
EOF
}

ds_require_no_args() {
    if (( $# > 0 )); then
        ds_error "Unexpected argument(s) for command: $*"
        ds_out "Run 'screencli --help' for usage."
        return 2
    fi
    return 0
}

ds_main() {
    set -o pipefail
    DS_DEBUG="${DS_DEBUG:-0}"

    while (( $# > 0 )); do
        case "$1" in
            -h|--help) ds_usage; return 0 ;;
            -V|--version) ds_out "screencli $DS_VERSION"; return 0 ;;
            --debug) DS_DEBUG=1; export DS_DEBUG; shift ;;
            --config)
                [[ $# -ge 2 ]] || { ds_error "--config requires a file path."; return 2; }
                SCREENCLI_CONFIG="$2"
                DISPLAY_SWITCH_CONFIG="$2"
                export SCREENCLI_CONFIG DISPLAY_SWITCH_CONFIG
                shift 2 ;;
            --config=*) SCREENCLI_CONFIG="${1#--config=}"; DISPLAY_SWITCH_CONFIG="$SCREENCLI_CONFIG"; export SCREENCLI_CONFIG DISPLAY_SWITCH_CONFIG; shift ;;
            --) shift; break ;;
            -*) ds_error "Unknown global option: $1"; ds_out "Run 'screencli --help' for usage."; return 2 ;;
            *) break ;;
        esac
    done

    if (( $# == 0 )); then
        ds_usage
        return 2
    fi

    local cmd="$1"
    shift

    case "$cmd" in
        help) ds_usage; return 0 ;;
        version) ds_out "screencli $DS_VERSION"; return 0 ;;
        install) ds_cmd_install "$@"; return $? ;;
        uninstall) ds_cmd_uninstall "$@"; return $? ;;
        status) ds_cmd_status "$@"; return $? ;;
        test) ds_cmd_test "$@"; return $? ;;
        toggle)
            ds_require_no_args "$@" || return $?
            ds_load_config || { ds_error "Invalid configuration."; return 1; }
            ds_cmd_toggle
            ;;
        tv)
            ds_require_no_args "$@" || return $?
            ds_load_config || { ds_error "Invalid configuration."; return 1; }
            ds_cmd_tv
            ;;
        laptop)
            ds_require_no_args "$@" || return $?
            ds_load_config || { ds_error "Invalid configuration."; return 1; }
            ds_cmd_laptop
            ;;
        dual)
            ds_require_no_args "$@" || return $?
            ds_load_config || { ds_error "Invalid configuration."; return 1; }
            ds_cmd_dual
            ;;
        list)
            ds_cmd_list "$@"
            ;;
        all)
            ds_cmd_all "$@"
            ;;
        external)
            ds_cmd_external "$@"
            ;;
        select)
            ds_cmd_select "$@"
            ;;
        deps)
            ds_cmd_deps "$@"
            ;;
        start)
            ds_require_no_args "$@" || return $?
            ds_cmd_start
            ;;
        stop)
            ds_require_no_args "$@" || return $?
            ds_cmd_stop
            ;;
        daemon)
            ds_require_no_args "$@" || return $?
            ds_load_config || { ds_error "Invalid configuration."; return 1; }
            ds_cmd_daemon
            ;;
        *)
            ds_error "Unknown command: $cmd"
            ds_out "Run 'screencli --help' for a list of commands."
            return 2
            ;;
    esac
}
