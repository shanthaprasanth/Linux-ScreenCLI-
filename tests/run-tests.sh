#!/usr/bin/env bash
# tests/run-tests.sh — isolated automated test suite for ScreenCLI.
# Pure Bash + python3 stdlib (for JSON/TOML assertions and real AF_UNIX socket inodes).
# Never touches real $HOME, real systemd, real Hyprland, real Noctalia, or host processes:
# every test runs in a subshell with sandboxed HOME, XDG_* and mock binaries in PATH.

set -o pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd)"
export ROOT
# shellcheck source=tests/helpers.sh
source "$ROOT/tests/helpers.sh"

# Always build fresh bundle before running tests
if ! bash "$ROOT/build.sh" >/dev/null; then
    printf 'FATAL: build.sh failed before tests\n' >&2
    exit 1
fi

TEST_TMP_BASE="${TMPDIR:-/tmp}"
if [[ ! -d "$TEST_TMP_BASE" || ! -w "$TEST_TMP_BASE" ]]; then
    TEST_TMP_BASE="/tmp"
fi

DS_TEST_SAFEBIN="$(mktemp -d "${TMPDIR:-/tmp}/ds-safebin.XXXXXX")" || exit 1
ds_make_safebin "$DS_TEST_SAFEBIN"
export DS_TEST_SAFEBIN
trap 'rm -rf -- "$DS_TEST_SAFEBIN"' EXIT
FILTER="${1:-}"
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
declare -a FAILED_NAMES=()

run_test() {
    local name="$1" fn="$2"
    if [[ -n "$FILTER" && "$name" != *"$FILTER"* ]]; then
        SKIP_COUNT=$((SKIP_COUNT + 1))
        return 0
    fi

    local box
    box="$(mktemp -d "$TEST_TMP_BASE/ds-test-XXXXXX")" || {
        printf 'FATAL: mktemp failed\n' >&2
        exit 1
    }

    local out rc _ds_rc=0
    out="$(
        (
            trap '_ds_rc=$?; cleanup_sandbox_processes; exit "$_ds_rc"' EXIT
            setup_sandbox "$box"
            cd -- "$box" || exit 1
            "$fn"
        ) 2>&1
    )"
    rc=$?
    rm -rf -- "$box" 2>/dev/null || true

    if (( rc == 0 )); then
        PASS_COUNT=$((PASS_COUNT + 1))
        printf '  [PASS] %s\n' "$name"
    else
        FAIL_COUNT=$((FAIL_COUNT + 1))
        FAILED_NAMES+=("$name")
        printf '  [FAIL] %s (rc=%s)\n' "$name" "$rc"
        if [[ -n "$out" ]]; then
            printf '%s\n' "$out" | sed 's/^/         | /' | tail -n 30
        fi
    fi
}

skip_test() {
    local name="$1" reason="$2"
    if [[ -n "$FILTER" && "$name" != *"$FILTER"* ]]; then
        SKIP_COUNT=$((SKIP_COUNT + 1))
        return 0
    fi
    SKIP_COUNT=$((SKIP_COUNT + 1))
    printf '  [SKIP] %s (%s)\n' "$name" "$reason"
}

wait_until() {
    # wait_until <timeout_seconds> <command...>
    local timeout="$1"
    shift
    local max_tenths t=0
    max_tenths="$(python3 -c 'import sys, math; print(max(1, math.ceil(float(sys.argv[1])*10)))' "$timeout")"
    while (( t < max_tenths )); do
        if "$@" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.05
        t=$((t + 1))
    done
    return 1
}

# ============================================================================
printf '\n== 1. CLI, help, version and argument handling ==\n'
# ============================================================================

t_help_and_version() {
    assert_success ds_run --help
    assert_contains "$SANDBOX/last.stdout" "Usage: screencli"
    assert_success ds_run -V
    assert_eq "screencli 2.1.0" "$LAST_STDOUT"
    assert_success ds_run version
    assert_eq "screencli 2.1.0" "$LAST_STDOUT"
    assert_success ds_run help
    assert_success ds_run help extra-ignored
}

t_unknown_command_and_bad_options() {
    assert_failure ds_run frobnicate
    assert_eq 2 "$LAST_RC"
    assert_failure ds_run --bogus
    assert_eq 2 "$LAST_RC"
    assert_failure ds_run
    assert_eq 2 "$LAST_RC"
    assert_failure ds_run toggle extra-arg
    assert_eq 2 "$LAST_RC"
    assert_failure ds_run install --unknown-flag
    assert_eq 2 "$LAST_RC"
    assert_failure ds_run uninstall --unknown-flag
    assert_eq 2 "$LAST_RC"
    assert_failure ds_run status --unknown-flag
    assert_eq 2 "$LAST_RC"
}

t_no_args_on_switch_commands_does_not_touch_monitors() {
    assert_failure ds_run toggle unexpected
    assert_failure ds_run tv unexpected
    assert_failure ds_run laptop unexpected
    assert_failure ds_run dual unexpected
    assert_eq 0 "$(change_eval_count)" "no monitor evals should run on arg errors"
}

run_test "help and version exit 0 with expected output" t_help_and_version
run_test "unknown commands and bad flags return exit code 2" t_unknown_command_and_bad_options
run_test "extra args to mode commands rejected before touching monitors" t_no_args_on_switch_commands_does_not_touch_monitors

# ============================================================================
printf '\n== 2. Configuration parsing, validation and injection resistance ==\n'
# ============================================================================

t_config_defaults() {
    assert_success ds_run status
    assert_no_path "$XDG_CONFIG_HOME/screencli/config"
    assert_contains "$SANDBOX/last.stdout" "HDMI-A-1"
}

t_config_no_command_substitution() {
    local cfg="$XDG_CONFIG_HOME/screencli/config"
    mkdir -p "$(dirname "$cfg")"
    {
        printf 'TV_OUTPUT="HDMI-A-2" # trailing comment\n'
        printf "LAPTOP_OUTPUT='eDP-1'\n"
        printf "TV_NAME='%s'\n" "\$(touch $SANDBOX/PWNED)"
        printf 'LAPTOP_SCALE=1.25\n'
        printf 'UNKNOWN_KEY="ignored with warning"\n'
    } > "$cfg"
    assert_failure ds_run toggle
    # Config itself is valid: toggle fails cleanly only because TV HDMI-A-2 is not connected.
    assert_contains "$SANDBOX/last.stderr" "HDMI-A-2"
    assert_contains "$SANDBOX/last.stderr" '$(touch'
    assert_no_path "$SANDBOX/PWNED"
    assert_eq 0 "$(change_eval_count)" "must never send monitor rules when TV absent"
}

t_config_rejects_shell_and_lua_injection() {
    local cfg="$XDG_CONFIG_HOME/screencli/config"
    mkdir -p "$(dirname "$cfg")"

    local bad_cases=(
        'TV_OUTPUT="HDMI-A-1\"; os.execute(\"touch /tmp/pwn\")"'
        'TV_OUTPUT="HDMI-A-1"; touch PWN'
        'LAPTOP_OUTPUT="eDP-1, preferred"'
        'LAPTOP_SCALE="1.5 }); os.execute(\"id\")"'
        'LAPTOP_SCALE="0"'
        'LAPTOP_SCALE="-1.5"'
        'LAPTOP_SCALE="99"'
        'POLL_INTERVAL="0"'
        'POLL_INTERVAL="abc"'
        'MISS_THRESHOLD="0"'
        'MISS_THRESHOLD="2.5"'
        'VERIFY_TIMEOUT="-2"'
        'NOTIFY="yes"'
        'NOCTALIA_INTEGRATION="maybe"'
        'NOCTALIA_POSITION="middle"'
        'NOCTALIA_WIDGET="bad name"'
        'TV_MODE="preferred\"; error()'
        'LAPTOP_POSITION="0x0; rm -rf /"'
        'TV_NAME=""'
        'TV_OUTPUT="eDP-1"'
    )
    local bc
    for bc in "${bad_cases[@]}"; do
        {
            printf 'TV_OUTPUT="HDMI-A-1"\nLAPTOP_OUTPUT="eDP-1"\nLAPTOP_SCALE=1.5\n'
            printf '%s\n' "$bc"
        } > "$cfg"
        assert_failure ds_run toggle
        assert_failure ds_run tv
        assert_failure ds_run laptop
        assert_failure ds_run dual
    done
    assert_eq 0 "$(change_eval_count)" "invalid configs must never apply any monitor rule"
    assert_no_path "$SANDBOX/PWN"
}

t_config_malformed_lines_rejected() {
    local cfg="$XDG_CONFIG_HOME/screencli/config"
    mkdir -p "$(dirname "$cfg")"
    printf 'THIS IS NOT KEY VALUE\n' > "$cfg"
    assert_failure ds_run toggle
    printf 'TV_OUTPUT="unterminated\n' > "$cfg"
    assert_failure ds_run toggle
    printf 'TV_OUTPUT=\n' > "$cfg"
    assert_failure ds_run toggle
}

t_config_env_and_cli_overrides() {
    assert_failure env DS_TV_OUTPUT="DP-9" DS_LAPTOP_SCALE="2" "$BUNDLE" toggle
    assert_contains "$SANDBOX/last.stderr" "DP-9"
    assert_no_path "$XDG_CONFIG_HOME/screencli/config"

    # --config global option selects alternate config file
    local alt="$SANDBOX/alt-config"
    printf 'TV_OUTPUT="DP-7"\nLAPTOP_OUTPUT="eDP-1"\nLAPTOP_SCALE=1.5\n' > "$alt"
    assert_failure ds_run --config "$alt" toggle
    assert_contains "$SANDBOX/last.stderr" "DP-7"

    # Install --tv-output / --laptop-scale writes custom config
    assert_success ds_run install --no-noctalia --no-start --tv-output DP-3 --laptop-output eDP-1 --laptop-scale 1.25
    assert_contains "$XDG_CONFIG_HOME/screencli/config" "TV_OUTPUT=DP-3"
    assert_contains "$XDG_CONFIG_HOME/screencli/config" "LAPTOP_SCALE=1.25"
}

t_config_comments_and_quoting_styles() {
    local cfg="$XDG_CONFIG_HOME/screencli/config"
    mkdir -p "$(dirname "$cfg")"
    cat > "$cfg" <<'EOF'
# comment line

TV_OUTPUT = "DP-1" # inline comment
LAPTOP_OUTPUT = 'eDP-1'
LAPTOP_SCALE = 1.6
TV_NAME = "My 'Quoted' TV"
EOF
    assert_failure ds_run toggle # DP-1 not connected
    assert_contains "$SANDBOX/last.stderr" "DP-1"
    assert_not_contains "$SANDBOX/last.stderr" "Invalid config"
}

run_test "status uses defaults without creating config file" t_config_defaults
run_test "config parser never executes command substitution or shell syntax" t_config_no_command_substitution
run_test "config rejects Lua/shell injection and invalid values with zero monitor calls" t_config_rejects_shell_and_lua_injection
run_test "malformed config lines and quotes are rejected safely" t_config_malformed_lines_rejected
run_test "env DS_* overrides, --config path and install CLI overrides work" t_config_env_and_cli_overrides
run_test "config supports whitespace, comments, single and double quotes" t_config_comments_and_quoting_styles

# ============================================================================
printf '\n== 3. Hyprland IPC resilience and monitor control backends ==\n'
# ============================================================================

t_his_socket_recovery_with_real_unix_socket() {
    # Create a real AF_UNIX socket inode at $XDG_RUNTIME_DIR/hypr/<HIS>/.socket.sock
    local real_his="live-instance-abc123"
    local sock_dir="$XDG_RUNTIME_DIR/hypr/$real_his"
    mkdir -p "$sock_dir"
    python3 - "$sock_dir/.socket.sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.bind(sys.argv[1])
s.close()
PY
    [[ -S "$sock_dir/.socket.sock" ]] || _fail "socket inode missing"
    # Mock requires HIS=live-instance-abc123, while environment has stale HIS
    printf '%s\n' "$real_his" > "$MOCK_STATE/required_his"
    export HYPRLAND_INSTANCE_SIGNATURE="stale-dead-instance"

    assert_success ds_run dual
    assert_active "eDP-1"
    assert_active "HDMI-A-1"
}

t_hyprland_unreachable_refuses_safely() {
    touch "$MOCK_STATE/hypr_down"
    assert_failure ds_run toggle
    assert_failure ds_run tv
    assert_failure ds_run laptop
    assert_failure ds_run dual
    assert_eq 0 "$(change_eval_count)" "no monitor changes allowed when IPC unreachable"
}

t_keyword_backend_fallback() {
    echo "keyword_only" > "$MOCK_STATE/eval_mode"
    set_lap_disabled 1
    assert_success ds_run dual
    assert_active "eDP-1"
    assert_contains "$MOCK_STATE/hyprctl_keyword.log" "monitor eDP-1,preferred,auto,1.5"

    # And toggle to TV-only uses keyword disable path too
    assert_success ds_run toggle
    assert_not_active "eDP-1"
    assert_contains "$MOCK_STATE/hyprctl_keyword.log" "monitor eDP-1,disable"
}

t_lua_returns_unknown_request_on_keyword_falls_back_to_keyword() {
    # Simulate a non-Lua hyprctl build where `eval` prints unknown request (rc 0) and `keyword` works
    echo "non_lua" > "$MOCK_STATE/eval_mode"
    set_lap_disabled 1
    assert_success ds_run dual
    assert_active "eDP-1"
    assert_contains "$MOCK_STATE/hyprctl_keyword.log" "monitor eDP-1,preferred,auto,1.5"
}

run_test "recovers from stale HYPRLAND_INSTANCE_SIGNATURE via runtime socket discovery" t_his_socket_recovery_with_real_unix_socket
run_test "unreachable Hyprland IPC never triggers display changes" t_hyprland_unreachable_refuses_safely
run_test "falls back to hyprctl keyword monitor when Lua hl.monitor is unavailable" t_keyword_backend_fallback
run_test "handles 'unknown request' output from hyprctl eval (rc 0) via keyword backend" t_lua_returns_unknown_request_on_keyword_falls_back_to_keyword

# ============================================================================
printf '\n== 4. Display mode switching safety and legacy behaviour ==\n'
# ============================================================================

t_toggle_matches_legacy_from_dual() {
    seed_legacy_setup
    # Run legacy script first to capture exact reference behaviour
    set_lap_disabled 0
    set_tv_disabled 0
    bash "$HOME/.local/bin/display-mode-toggle" >/dev/null
    assert_not_active "eDP-1"
    assert_active "HDMI-A-1"
    : > "$MOCK_STATE/hyprctl_eval.log"

    # Now run ours from dual -> TV-only and compare exact eval expressions
    set_lap_disabled 0
    assert_success ds_run toggle
    assert_not_active "eDP-1"
    assert_active "HDMI-A-1"
    assert_contains "$MOCK_STATE/hyprctl_eval.log" 'hl.monitor({ output = "eDP-1", disabled = true })'
    assert_contains "$MOCK_STATE/notifications.log" "Sony TV only."

    # Toggle back -> dual with exact legacy scale 1.5 rule
    assert_success ds_run toggle
    assert_active "eDP-1"
    assert_active "HDMI-A-1"
    assert_eq "1.5" "$(lap_scale)" "laptop scale restored to 1.5 on dual"
    assert_contains "$MOCK_STATE/hyprctl_eval.log" 'hl.monitor({ output = "eDP-1", disabled = false, mode = "preferred", position = "auto", scale = 1.5 })'
    assert_contains "$MOCK_STATE/notifications.log" "Both displays ON."
}

t_toggle_when_tv_absent_never_touches_laptop() {
    # Case A: starting from dual
    set_tv_connected 0
    assert_failure ds_run toggle
    assert_active "eDP-1"
    assert_eq 0 "$(change_eval_count)"
    assert_contains "$MOCK_STATE/notifications.log" "not connected or active"

    # Case B: starting from tv-only-like state (laptop manually disabled, TV unplugged)
    set_lap_disabled 1
    : > "$MOCK_STATE/hyprctl_eval.log"
    assert_failure ds_run toggle
    assert_not_active "eDP-1" "toggle must not invent state changes when TV absent"
    assert_eq 0 "$(change_eval_count)"
}

t_tv_never_disables_laptop_when_tv_absent_or_fails() {
    # TV physically unplugged
    set_tv_connected 0
    assert_failure ds_run tv
    assert_active "eDP-1"
    assert_eq 0 "$(change_eval_count)"

    # TV connected but disabled, and enabling TV fails to converge
    set_tv_connected 1
    set_tv_disabled 1
    set_fail_output "HDMI-A-1"
    assert_failure ds_run tv
    assert_active "eDP-1"
    assert_not_active "HDMI-A-1"
    # Laptop disable must never have been attempted
    assert_not_contains "$MOCK_STATE/hyprctl_eval.log" 'output = "eDP-1", disabled = true'
}

t_tv_post_verify_recovers_when_tv_unplugs_during_switch() {
    # Deterministic: mock unplugs HDMI at exact moment eDP-1 disable is applied
    touch "$MOCK_STATE/unplug_tv_on_laptop_off"
    VERIFY_TIMEOUT=0.5
    export VERIFY_TIMEOUT
    DS_VERIFY_TIMEOUT=0.5
    export DS_VERIFY_TIMEOUT

    assert_failure ds_run tv
    # Post-disable safety net MUST have re-enabled laptop immediately
    assert_active "eDP-1"
    assert_not_active "HDMI-A-1"
    assert_contains "$MOCK_STATE/hyprctl_eval.log" 'hl.monitor({ output = "eDP-1", disabled = true })'
    assert_contains "$MOCK_STATE/hyprctl_eval.log" 'hl.monitor({ output = "eDP-1", disabled = false, mode = "preferred", position = "auto", scale = 1.5 })'
}

t_tv_post_verify_recovers_when_tv_deactivates_async() {
    # TV starts active (passes pre-check), but becomes disabled (still connected) at the exact
    # moment laptop display turns off -> post-verify safety net must restore laptop.
    touch "$MOCK_STATE/disable_tv_on_laptop_off"
    assert_failure ds_run toggle
    assert_active "eDP-1"
    assert_not_active "HDMI-A-1"
    assert_present_all "HDMI-A-1"
    assert_contains "$MOCK_STATE/hyprctl_eval.log" 'output = "eDP-1", disabled = false'
}

t_tv_laptop_disable_failure_leaves_both_on() {
    set_fail_output "eDP-1"
    assert_failure ds_run tv
    assert_active "eDP-1"
    assert_active "HDMI-A-1"
}

t_tv_connected_but_disabled_gets_enabled_first() {
    # Improvement over legacy: HDMI cable plugged in but output disabled in compositor
    set_tv_disabled 1
    assert_success ds_run tv
    assert_active "HDMI-A-1"
    assert_not_active "eDP-1"
}

t_laptop_mode_enables_laptop_before_disabling_tv() {
    # Start from tv-only
    set_lap_disabled 1
    assert_success ds_run laptop
    assert_active "eDP-1"
    assert_not_active "HDMI-A-1"
    assert_present_all "HDMI-A-1"
    local lap_line tv_dis_line
    lap_line="$(eval_order_of 'output = "eDP-1", disabled = false')"
    tv_dis_line="$(eval_order_of 'output = "HDMI-A-1", disabled = true')"
    [[ "$lap_line" -gt 0 && "$tv_dis_line" -gt "$lap_line" ]] || _fail "laptop enable (line $lap_line) must precede TV disable (line $tv_dis_line)"
}

t_laptop_mode_when_tv_absent_or_laptop_fails() {
    set_tv_connected 0
    set_lap_disabled 1
    assert_success ds_run laptop
    assert_active "eDP-1"

    # If laptop cannot be enabled, never disable TV
    set_tv_connected 1
    set_lap_disabled 1
    set_tv_disabled 0
    set_fail_output "eDP-1"
    assert_failure ds_run laptop
    assert_active "HDMI-A-1"
}

t_dual_always_enables_laptop_even_without_tv() {
    set_tv_connected 0
    set_lap_disabled 1
    assert_failure ds_run dual # nonzero because TV absent, but laptop is ON
    assert_active "eDP-1"
    assert_eq "1.5" "$(lap_scale)"
}

t_laptop_only_and_manual_tv_disable_invariance() {
    # Use laptop mode while daemon would also be running? (daemon tested separately)
    # Check repeated idempotent switching keeps state consistent
    assert_success ds_run dual
    assert_success ds_run dual
    assert_active "eDP-1"
    assert_active "HDMI-A-1"
    assert_success ds_run laptop
    assert_success ds_run laptop
    assert_active "eDP-1"
    assert_not_active "HDMI-A-1"
    assert_success ds_run tv
    assert_success ds_run tv
    assert_active "HDMI-A-1"
    assert_not_active "eDP-1"
}

t_fuzz_sequences_never_black_screen_when_tv_absent() {
    local cmds=(toggle tv laptop dual)
    local i c tv_on lap_before
    for (( i = 0; i < 60; i++ )); do
        c="${cmds[$(( RANDOM % 4 ))]}"
        tv_on=$(( RANDOM % 2 ))
        lap_before=0
        _mon_py active eDP-1 && lap_before=1
        set_tv_connected "$tv_on"
        ds_run "$c" >/dev/null 2>&1 || true
        if (( tv_on == 0 )); then
            case "$c" in
                laptop|dual)
                    assert_active "eDP-1" "iteration $i ($c) with TV absent left laptop OFF!"
                    ;;
                tv|toggle)
                    # tv/toggle with TV absent must never turn OFF a laptop that was on
                    if (( lap_before == 1 )); then
                        assert_active "eDP-1" "iteration $i ($c) disabled laptop despite TV absent!"
                    fi
                    ;;
            esac
        else
            # With TV present and laptop connector connected, at least one display must be active
            if ! { _mon_py active eDP-1 || _mon_py active HDMI-A-1; }; then
                _fail "iteration $i ($c) left ZERO active displays"
            fi
        fi
    done
}

run_test "toggle reproduces legacy TV-only/dual expressions, notifications and scale 1.5" t_toggle_matches_legacy_from_dual
run_test "toggle with TV disconnected never touches laptop or monitor rules" t_toggle_when_tv_absent_never_touches_laptop
run_test "tv never disables laptop when TV absent or TV enable fails to converge" t_tv_never_disables_laptop_when_tv_absent_or_fails
run_test "tv restores laptop immediately when HDMI unplugged mid-switch" t_tv_post_verify_recovers_when_tv_unplugs_during_switch
run_test "toggle recovers laptop when TV becomes inactive asynchronously during switch" t_tv_post_verify_recovers_when_tv_deactivates_async
run_test "tv leaves both displays on if laptop disable fails" t_tv_laptop_disable_failure_leaves_both_on
run_test "tv enables connected-but-disabled TV before disabling laptop" t_tv_connected_but_disabled_gets_enabled_first
run_test "laptop mode confirms laptop on before disabling TV" t_laptop_mode_enables_laptop_before_disabling_tv
run_test "laptop mode handles TV absent and refuses TV-off if laptop cannot turn on" t_laptop_mode_when_tv_absent_or_laptop_fails
run_test "dual always enables laptop even when TV is unplugged" t_dual_always_enables_laptop_even_without_tv
run_test "repeated idempotent mode commands remain consistent" t_laptop_only_and_manual_tv_disable_invariance
run_test "fuzz 60 random commands/plug events never black out screen" t_fuzz_sequences_never_black_screen_when_tv_absent

# ============================================================================
printf '\n== 5. Fallback daemon behaviour (isolated real process + mock hyprctl) ==\n'
# ============================================================================

start_test_daemon() {
    # Starts `screencli daemon` in background inside sandbox; stores PID in $DAEMON_PID
    # Uses exec 9>/dev/null redirection hygiene so subshell pipes don't block runner
    "$BUNDLE" daemon >> "$MOCK_STATE/daemon.out" 2>&1 &
    DAEMON_PID=$!
    printf '%s\n' "$DAEMON_PID" >> "$SANDBOX/sandbox_pids"
}

stop_test_daemon() {
    if [[ -n "${DAEMON_PID:-}" ]]; then
        kill -TERM "$DAEMON_PID" 2>/dev/null || true
        wait "$DAEMON_PID" 2>/dev/null || true
        DAEMON_PID=""
    fi
}

t_daemon_debounce_and_latch() {
    fast_config 'POLL_INTERVAL=0.05' 'MISS_THRESHOLD=3'
    set_lap_disabled 1
    set_tv_connected 0

    # Script: 2 absent polls, then present for 2 polls (debounce reset), then absent x 12
    {
        printf 'absent\nabsent\npresent\npresent\n'
        for _ in $(seq 1 12); do printf 'absent\n'; done
    } > "$MOCK_STATE/poll_script"

    start_test_daemon
    # Wait until 4 polls consumed (2 absent then 2 present) — laptop must NOT have been restored
    wait_until 5 bash -c '[[ "$(cat "'"$MOCK_STATE"'/script_idx" 2>/dev/null || echo 0)" -ge 4 ]]' || _fail "daemon did not reach poll 4"
    # Give one extra iteration time to ensure no delayed restore from first 2 misses
    sleep 0.15
    assert_not_active "eDP-1" "debounce must not restore laptop on only 2 misses"

    # Now wait until >= 7 polls (4 present-reset polls + 3 misses >= threshold)
    wait_until 5 bash -c '[[ "$(cat "'"$MOCK_STATE"'/script_idx" 2>/dev/null || echo 0)" -ge 7 ]]' || _fail "daemon did not reach poll 7"
    wait_until 3 "$SANDBOX/mon-active" eDP-1 || _fail "daemon did not restore laptop after 3 confirmed misses"
    assert_active "eDP-1"

    # Latch: let remaining polls finish; count notifications for fallback must stay 1
    wait_until 5 bash -c '[[ "$(cat "'"$MOCK_STATE"'/script_idx" 2>/dev/null || echo 0)" -ge 16 ]]' || _fail "daemon did not reach poll 16"
    sleep 0.2
    local fb_notifs
    fb_notifs="$(grep -c 'Display fallback' "$MOCK_STATE/notifications.log" || true)"
    assert_eq 1 "$fb_notifs" "fallback must fire only ONCE per disconnection episode (latch)"

    stop_test_daemon
}

t_daemon_rearms_after_tv_returns() {
    fast_config 'POLL_INTERVAL=0.05' 'MISS_THRESHOLD=3'
    set_lap_disabled 1
    set_tv_connected 0

    {
        for _ in $(seq 1 6); do printf 'absent\n'; done
        printf 'present\npresent\n'
        for _ in $(seq 1 10); do printf 'absent\n'; done
    } > "$MOCK_STATE/poll_script"

    start_test_daemon
    # First episode restores laptop
    wait_until 5 bash -c '[[ "$(grep -c "Display fallback" "$0" 2>/dev/null || true)" == "1" ]]' "$MOCK_STATE/notifications.log" || _fail "first fallback did not happen"
    # Simulate user switching back to TV-only manually after TV reconnected:
    # after present polls reset latch, disable laptop again, then TV disconnects -> second restore
    wait_until 5 bash -c '[[ "$(cat "'"$MOCK_STATE"'/script_idx" 2>/dev/null || echo 0)" -ge 8 ]]' || _fail "daemon did not reach re-arm polls"
    set_lap_disabled 1

    wait_until 5 bash -c '[[ "$(grep -c "Display fallback" "$0" 2>/dev/null || true)" == "2" ]]' "$MOCK_STATE/notifications.log" || _fail "second fallback after re-arm did not happen"
    assert_active "eDP-1"
    stop_test_daemon
}

t_daemon_ignores_connected_but_disabled_tv() {
    fast_config 'POLL_INTERVAL=0.05' 'MISS_THRESHOLD=2'
    set_lap_disabled 1
    set_tv_disabled 1 # TV cable plugged in, output disabled in Hyprland -> absent from `hyprctl monitors`
    set_tv_connected 1

    start_test_daemon
    # Let daemon run for 25 polls — since it checks `monitors all -j`, it must see TV is physically connected
    sleep 1.2
    stop_test_daemon

    assert_not_active "eDP-1" "daemon must NOT turn laptop on just because TV output was manually disabled"
    assert_eq 0 "$(grep -c 'Display fallback' "$MOCK_STATE/notifications.log" || true)"
    local all_calls
    all_calls="$(grep -c 'monitors all -j' "$MOCK_STATE/hyprctl_calls.log" || true)"
    [[ "$all_calls" -ge 5 ]] || _fail "expected daemon to have polled monitors all repeatedly (got $all_calls)"
}

t_daemon_survives_ipc_failure_without_false_restore() {
    fast_config 'POLL_INTERVAL=0.05' 'MISS_THRESHOLD=2'
    set_lap_disabled 1
    set_tv_connected 0

    {
        printf 'hypr_fail\nhypr_fail\nhypr_fail\nhypr_fail\nhypr_fail\nhypr_fail\n'
        for _ in $(seq 1 5); do printf 'absent\n'; done
    } > "$MOCK_STATE/poll_script"

    start_test_daemon
    # Consume all 6 hypr_fail polls
    wait_until 5 bash -c '[[ "$(cat "'"$MOCK_STATE"'/script_idx" 2>/dev/null || echo 0)" -ge 6 ]]' || _fail "daemon did not attempt hypr_fail polls"
    assert_not_active "eDP-1" "IPC failures must NEVER be treated as TV disconnection"
    assert_eq 0 "$(grep -c 'Display fallback' "$MOCK_STATE/notifications.log" || true)"

    # Then real absent polls follow -> fallback triggers once
    wait_until 5 "$SANDBOX/mon-active" eDP-1 || _fail "daemon did not recover after IPC failures ended"
    stop_test_daemon
}

t_daemon_flock_single_instance_and_sigterm() {
    fast_config 'POLL_INTERVAL=0.05' 'MISS_THRESHOLD=3'
    start_test_daemon
    local first_pid="$DAEMON_PID"
    # Wait for lock file to exist and daemon to be running
    sleep 0.2

    # Second daemon must exit 0 quickly without disturbing first
    assert_success ds_run daemon
    assert_contains "$SANDBOX/last.stderr" "Another screencli daemon is already running"

    # First daemon still alive
    kill -0 "$first_pid" 2>/dev/null || _fail "first daemon died when second started"

    # TERM first daemon -> clean exit 0 and releases lock
    kill -TERM "$first_pid"
    local rc=0
    wait "$first_pid" || rc=$?
    assert_eq 0 "$rc" "daemon should exit 0 on SIGTERM"
    DAEMON_PID=""

    # Third daemon can now acquire lock
    start_test_daemon
    sleep 0.15
    kill -0 "$DAEMON_PID" 2>/dev/null || _fail "new daemon could not acquire lock after previous exited"
    stop_test_daemon
}

t_daemon_reloads_config_live() {
    fast_config 'POLL_INTERVAL=0.05' 'MISS_THRESHOLD=3'
    start_test_daemon
    sleep 0.2

    # Write invalid config first — daemon must keep last good config and stay alive
    printf 'LAPTOP_SCALE="not-a-number"\n' > "$XDG_CONFIG_HOME/screencli/config"
    sleep 0.25
    kill -0 "$DAEMON_PID" 2>/dev/null || _fail "daemon died on invalid config edit"

    # Write valid config changing TV_NAME -> daemon reloads and uses it on disconnect
    fast_config 'POLL_INTERVAL=0.05' 'MISS_THRESHOLD=1' 'TV_NAME="LivingRoomTV"'
    set_lap_disabled 1
    set_tv_connected 0
    wait_until 5 grep -Fq "LivingRoomTV disconnected. Laptop screen restored." "$MOCK_STATE/notifications.log" || _fail "daemon did not notify restore with reloaded TV_NAME and MISS_THRESHOLD=1 (daemon.out: $(cat "$MOCK_STATE/daemon.out"))"
    assert_active "eDP-1"
    stop_test_daemon
}

t_daemon_tv_auto_detection() {
    fast_config 'TV_OUTPUT=auto' 'POLL_INTERVAL=0.05' 'MISS_THRESHOLD=2'
    # Add a DP-1 external monitor and keep HDMI absent
    set_tv_connected 0
    add_monitor "DP-1" 1 0
    set_lap_disabled 1
    # With DP-1 present, auto mode considers external TV/monitor present -> no fallback
    start_test_daemon
    sleep 0.4
    assert_not_active "eDP-1"
    # Now remove DP-1 physical connection -> auto finds none -> restores laptop
    python3 - "$MOCK_STATE/hypr.json" <<'PY'
import json, sys
p = sys.argv[1]
st = json.load(open(p))
for m in st["monitors"]:
    if m["name"] == "DP-1":
        m["connected"] = False
json.dump(st, open(p, "w"))
PY
    wait_until 5 "$SANDBOX/mon-active" eDP-1 || _fail "auto TV mode did not restore laptop when all external outputs removed"
    stop_test_daemon
}

run_test "daemon debounces brief misses and latches restore once per episode" t_daemon_debounce_and_latch
run_test "daemon re-arms fallback after TV reconnects and disconnects again" t_daemon_rearms_after_tv_returns
run_test "daemon checks physical connection (monitors all) so manually disabled TV does not false-trigger" t_daemon_ignores_connected_but_disabled_tv
run_test "daemon never treats compositor IPC failure as TV disconnection and recovers after" t_daemon_survives_ipc_failure_without_false_restore
run_test "daemon flock prevents duplicates and SIGTERM exits cleanly releasing lock" t_daemon_flock_single_instance_and_sigterm
run_test "daemon reloads config live and survives invalid intermediate config" t_daemon_reloads_config_live
run_test "daemon TV_OUTPUT=auto tracks any non-internal external connector" t_daemon_tv_auto_detection

# ============================================================================
printf '\n== 6. Install, legacy migration, services, status, uninstall ==\n'
# ============================================================================

t_install_refuses_root() {
    assert_failure env MOCK_UID=0 "$BUNDLE" install
    assert_no_path "$HOME/.local/bin/screencli"
    assert_no_path "$XDG_CONFIG_HOME/systemd/user/screencli.service"
    assert_no_path "$XDG_CONFIG_HOME/screencli/config"

    assert_failure env MOCK_UID=0 bash "$ROOT/install.sh"
    assert_contains "$SANDBOX/last.stderr" "Do not run install.sh with sudo or as root"
}

t_install_fresh_and_artifacts() {
    assert_success ds_run install --no-noctalia
    assert_exec_exists "$HOME/.local/bin/screencli"
    assert_file_exists "$XDG_CONFIG_HOME/screencli/config"
    assert_file_exists "$XDG_CONFIG_HOME/systemd/user/screencli.service"
    assert_contains "$XDG_CONFIG_HOME/systemd/user/screencli.service" "ExecStart=\"$HOME/.local/bin/screencli\" daemon"
    assert_unit_enabled "screencli.service"
    assert_unit_active "screencli.service"
    assert_no_path "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service"
    assert_file_exists "$XDG_CONFIG_HOME/fish/completions/screencli.fish"
    assert_file_exists "$XDG_DATA_HOME/bash-completion/completions/screencli"

    # Bundled binary runs standalone with lib/ not needed
    assert_success "$HOME/.local/bin/screencli" --version
    assert_eq "screencli 2.1.0" "$LAST_STDOUT"
}

t_install_migrates_legacy_service() {
    seed_legacy_setup
    local orig_unit_sum orig_tog_sum orig_fb_sum
    orig_unit_sum="$(sha256sum "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service" | cut -d' ' -f1)"
    orig_tog_sum="$(sha256sum "$HOME/.local/bin/display-mode-toggle" | cut -d' ' -f1)"
    orig_fb_sum="$(sha256sum "$HOME/.local/bin/tv-display-fallback" | cut -d' ' -f1)"

    assert_success ds_run install --no-noctalia

    # Legacy service stopped, disabled, unit and .wants symlink removed
    assert_unit_inactive "tv-display-fallback.service"
    assert_unit_disabled "tv-display-fallback.service"
    assert_no_path "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service"
    assert_no_symlink "$XDG_CONFIG_HOME/systemd/user/default.target.wants/tv-display-fallback.service"

    # Legacy scripts left untouched on disk
    assert_eq "$orig_tog_sum" "$(sha256sum "$HOME/.local/bin/display-mode-toggle" | cut -d' ' -f1)" "legacy toggle script modified!"
    assert_eq "$orig_fb_sum" "$(sha256sum "$HOME/.local/bin/tv-display-fallback" | cut -d' ' -f1)" "legacy fallback script modified!"

    # Persistent restore backup of original unit matches byte-for-byte
    assert_file_exists "$XDG_STATE_HOME/screencli/restore/legacy/tv-display-fallback.service"
    assert_eq "$orig_unit_sum" "$(sha256sum "$XDG_STATE_HOME/screencli/restore/legacy/tv-display-fallback.service" | cut -d' ' -f1)"

    # Only our service active
    assert_unit_active "screencli.service"
    assert_unit_enabled "screencli.service"
}

t_install_kills_only_exact_stray_legacy_processes() {
    seed_legacy_setup
    # Spawn an actual running legacy fallback script manually (outside systemd)
    local stray_pid
    stray_pid="$(spawn_tracked_script "$HOME/.local/bin/tv-display-fallback")"

    # Decoy: shell whose -c string merely mentions the path (must NEVER be killed)
    bash -c "while true; do sleep 0.2; done # $HOME/.local/bin/tv-display-fallback" >/dev/null 2>&1 &
    local decoy_pid=$!
    printf '%s\n' "$decoy_pid" >> "$MOCK_STATE/known_pids"
    printf '%s\n' "$decoy_pid" >> "$SANDBOX/sandbox_pids"

    sleep 0.2
    kill -0 "$stray_pid" 2>/dev/null || _fail "stray test process failed to start"

    assert_success ds_run install --no-noctalia
    sleep 0.2
    if kill -0 "$stray_pid" 2>/dev/null; then
        # Check if zombie
        local st
        st="$(ps -o stat= -p "$stray_pid" 2>/dev/null || true)"
        [[ "$st" == Z* ]] || _fail "stray legacy process $stray_pid was not stopped"
    fi
    kill -0 "$decoy_pid" 2>/dev/null || _fail "decoy process mentioning script path in -c string was wrongly killed!"
}

t_reinstall_idempotent_preserves_user_changes() {
    seed_legacy_setup
    seed_noctalia_config
    assert_success ds_run install

    # User edits config and Noctalia widget label after install
    local cfg="$XDG_CONFIG_HOME/screencli/config"
    sed -i 's/LAPTOP_SCALE=.*/LAPTOP_SCALE=1.75/' "$cfg"
    cp "$XDG_CONFIG_HOME/noctalia/config.toml" "$SANDBOX/noc_after_first_install.toml"
    local orig_cfg_existed
    orig_cfg_existed="$(cat "$XDG_STATE_HOME/screencli/restore/config_existed")"
    assert_eq 0 "$orig_cfg_existed"

    assert_success ds_run install
    assert_success ds_run install --no-noctalia

    # User's edited config preserved (not overwritten on plain reinstall)
    assert_contains "$cfg" "LAPTOP_SCALE=1.75"
    # Restore snapshot marker NOT clobbered by reinstalls
    assert_eq 0 "$(cat "$XDG_STATE_HOME/screencli/restore/config_existed")"
    # User's customized Noctalia files NOT reverted to pre-first-install
    assert_contains "$XDG_CONFIG_HOME/noctalia/config.toml" 'left = "exec '"$HOME"'/.local/bin/screencli toggle"'
    # Only one fallback service active
    assert_unit_active "screencli.service"
    assert_unit_inactive "tv-display-fallback.service"
    # Only one .wants symlink for our service
    assert_eq 1 "$(find "$XDG_CONFIG_HOME/systemd/user/default.target.wants" -maxdepth 1 -name 'screencli.service' | wc -l)"
}

t_install_preserves_preexisting_user_config() {
    mkdir -p "$XDG_CONFIG_HOME/screencli"
    printf 'TV_OUTPUT="DP-2"\nLAPTOP_OUTPUT="eDP-1"\nLAPTOP_SCALE=1.5\nNOTIFY=false\n' > "$XDG_CONFIG_HOME/screencli/config"
    local orig_sum
    orig_sum="$(sha256sum "$XDG_CONFIG_HOME/screencli/config" | cut -d' ' -f1)"

    assert_success ds_run install --no-noctalia --no-start
    assert_eq "$orig_sum" "$(sha256sum "$XDG_CONFIG_HOME/screencli/config" | cut -d' ' -f1)" "pre-existing config should not be overwritten"
    assert_eq 1 "$(cat "$XDG_STATE_HOME/screencli/restore/config_existed")"

    # Uninstall restores pre-existing user config byte-identically (not deleted!)
    assert_success ds_run uninstall --no-restore-legacy
    assert_file_exists "$XDG_CONFIG_HOME/screencli/config"
    assert_eq "$orig_sum" "$(sha256sum "$XDG_CONFIG_HOME/screencli/config" | cut -d' ' -f1)" "pre-existing config must be restored on uninstall"
}

t_install_no_start_and_start_stop_commands() {
    assert_failure ds_run start # not installed
    assert_success ds_run install --no-noctalia --no-start
    assert_unit_enabled "screencli.service"
    assert_unit_inactive "screencli.service"

    assert_success ds_run start
    assert_unit_active "screencli.service"
    assert_success ds_run start # idempotent
    assert_contains "$SANDBOX/last.stdout" "already running"

    assert_success ds_run stop
    assert_unit_inactive "screencli.service"
    assert_unit_enabled "screencli.service" "stop must keep unit enabled for next login"
    assert_success ds_run stop # idempotent
    assert_contains "$SANDBOX/last.stdout" "not running"

    # start stops legacy service if active to prevent duplicate monitors
    assert_success systemctl --user enable --now tv-display-fallback.service
    assert_unit_active "tv-display-fallback.service"
    assert_success ds_run start
    assert_unit_active "screencli.service"
    assert_unit_inactive "tv-display-fallback.service"
}

t_status_human_and_json() {
    assert_success ds_run install --no-noctalia
    assert_success ds_run status
    assert_contains "$SANDBOX/last.stdout" "ScreenCLI 2.1.0"
    assert_contains "$SANDBOX/last.stdout" "screencli.service      : enabled=yes, active=yes"

    assert_success ds_run status --json
    python3 - "$SANDBOX/last.stdout" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["installed"] is True
assert d["config"]["valid"] is True
assert d["config"]["tv_output"] == "HDMI-A-1"
assert d["services"]["screencli"]["enabled"] is True
assert d["services"]["screencli"]["active"] is True
assert d["services"]["tv-display-fallback"]["active"] is False
assert d["hyprland"]["reachable"] is True
assert d["hyprland"]["tv_connected"] is True
assert d["hyprland"]["mode"] == "dual"
PY

    ds_run tv >/dev/null 2>&1
    assert_success ds_run status --json
    python3 - "$SANDBOX/last.stdout" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
assert d["hyprland"]["mode"] == "tv-only", d["hyprland"]
PY
}

t_test_subcommand_non_disruptive_by_default() {
    assert_success ds_run install --no-noctalia

    assert_success ds_run test
    assert_contains "$SANDBOX/last.stdout" "Built-in self-tests:"
    assert_contains "$SANDBOX/last.stdout" "0 failed"
    assert_contains "$SANDBOX/last.stdout" "Live diagnostics summary"

    # --live without --yes must refuse and change nothing
    assert_failure ds_run test --live
    assert_contains "$SANDBOX/last.stderr" "--yes"

    _mon_py active eDP-1 || _fail "test subcommand changed laptop state!"
    _mon_py active HDMI-A-1 || _fail "test subcommand changed TV state!"
}

t_uninstall_restores_legacy_service_and_removes_artifacts() {
    seed_legacy_setup
    local orig_unit_sum
    orig_unit_sum="$(sha256sum "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service" | cut -d' ' -f1)"

    assert_success ds_run install --no-noctalia
    assert_success "$HOME/.local/bin/screencli" uninstall

    assert_no_path "$XDG_CONFIG_HOME/systemd/user/screencli.service"
    assert_no_symlink "$XDG_CONFIG_HOME/systemd/user/default.target.wants/screencli.service"
    assert_no_path "$HOME/.local/bin/screencli"
    assert_no_path "$XDG_CONFIG_HOME/screencli/config"
    assert_no_path "$XDG_CONFIG_HOME/fish/completions/screencli.fish"
    assert_no_path "$XDG_DATA_HOME/bash-completion/completions/screencli"
    assert_unit_inactive "screencli.service"
    assert_unit_disabled "screencli.service"

    # Legacy restored byte-identically, enabled and active
    assert_file_exists "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service"
    assert_eq "$orig_unit_sum" "$(sha256sum "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service" | cut -d' ' -f1)"
    assert_symlink "$XDG_CONFIG_HOME/systemd/user/default.target.wants/tv-display-fallback.service"
    assert_unit_enabled "tv-display-fallback.service"
    assert_unit_active "tv-display-fallback.service"
    # Restore metadata cleaned up
    assert_no_path "$XDG_STATE_HOME/screencli/restore"
}

t_uninstall_flags_and_backups_retained() {
    # Case 1: --no-restore-legacy and --keep-config
    seed_legacy_setup
    assert_success ds_run install --no-noctalia
    assert_success ds_run uninstall --no-restore-legacy --keep-config
    assert_no_path "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service"
    assert_unit_inactive "tv-display-fallback.service"
    assert_file_exists "$XDG_CONFIG_HOME/screencli/config"
    [[ -d "$XDG_STATE_HOME/screencli/backups" ]] || _fail "backups dir missing after uninstall"

    # Case 2: fresh install then uninstall --purge keeps backups directory but removes logs/state
    assert_success ds_run install --no-noctalia
    assert_success ds_run uninstall --purge --no-restore-legacy
    [[ -d "$XDG_STATE_HOME/screencli/backups" ]] || _fail "backups dir missing"
    assert_no_path "$XDG_STATE_HOME/screencli/screencli.log"
    assert_no_path "$XDG_STATE_HOME/screencli/install.state"
    # Backups actually contain saved unit and config copies
    local found=0
    if compgen -G "$XDG_STATE_HOME/screencli/backups/*/uninstall/config" >/dev/null; then
        found=1
    fi
    assert_eq 1 "$found" "uninstall safety backup should contain config copy"
}

t_uninstall_refuses_to_delete_foreign_binary() {
    assert_success ds_run install --no-noctalia
    # Replace installed binary with a foreign user script (no DS_VERSION= marker)
    printf '#!/usr/bin/env bash\n# my custom personal script\necho hello\n' > "$HOME/.local/bin/screencli"
    assert_success ds_run uninstall --no-restore-legacy
    assert_file_exists "$HOME/.local/bin/screencli"
    assert_contains "$HOME/.local/bin/screencli" "my custom personal script"
    assert_contains "$SANDBOX/last.stderr" "does not look like a ScreenCLI binary"
}

t_uninstall_refuses_root() {
    assert_success ds_run install --no-noctalia
    assert_failure env MOCK_UID=0 "$BUNDLE" uninstall
    assert_file_exists "$HOME/.local/bin/screencli"
    assert_file_exists "$XDG_CONFIG_HOME/systemd/user/screencli.service"
}

t_completions_preserve_preexisting_user_files() {
    local fish_c="$XDG_CONFIG_HOME/fish/completions/screencli.fish"
    local bash_c="$XDG_DATA_HOME/bash-completion/completions/screencli"
    mkdir -p "$(dirname "$fish_c")" "$(dirname "$bash_c")"
    printf '# my custom fish completion\ncomplete -c screencli -a custom\n' > "$fish_c"
    printf '# my custom bash completion\n' > "$bash_c"

    assert_success ds_run install --no-noctalia
    assert_contains "$fish_c" "Fish completions for screencli"

    assert_success ds_run uninstall --no-restore-legacy
    assert_contains "$fish_c" "# my custom fish completion"
    assert_not_contains "$fish_c" "Fish completions for screencli"
    assert_contains "$bash_c" "# my custom bash completion"
}

t_src_entrypoint_builds_and_installs() {
    assert_success ds_src_run install --no-noctalia
    assert_exec_exists "$HOME/.local/bin/screencli"
    assert_success "$HOME/.local/bin/screencli" status --json
}

run_test "install and install.sh refuse root/sudo and create nothing" t_install_refuses_root
run_test "fresh install creates binary, config, unit, completions and starts service" t_install_fresh_and_artifacts
run_test "install migrates legacy service safely and leaves legacy scripts untouched" t_install_migrates_legacy_service
run_test "install kills exact stray legacy script processes but spares lookalike shells" t_install_kills_only_exact_stray_legacy_processes
run_test "repeated installs are idempotent and preserve post-install user changes" t_reinstall_idempotent_preserves_user_changes
run_test "pre-existing user config preserved on install and restored on uninstall" t_install_preserves_preexisting_user_config
run_test "start/stop commands work, stay enabled, and prevent duplicate legacy watcher" t_install_no_start_and_start_stop_commands
run_test "status human and --json output accurate across modes" t_status_human_and_json
t_test_live_yes_restores_exact_geometry() {
    fast_config 'VERIFY_TIMEOUT=1' 'NOTIFY=false'
    # Set non-default pre-test TV geometry (1360x768 @ 60.015 at x=1280, scale 1) as on real Sony TV setup
    python3 - "$MOCK_STATE/hypr.json" <<'PY'
import json, sys
p = sys.argv[1]
st = json.load(open(p))
for m in st["monitors"]:
    if m["name"] == "HDMI-A-1":
        m.update(width=1360, height=768, scale=1.0, x=1280, y=0, refreshRate=60.015)
    elif m["name"] == "eDP-1":
        m.update(width=1920, height=1080, scale=1.5, x=0, y=0, refreshRate=60.008)
json.dump(st, open(p, "w"), indent=2)
PY
    assert_success ds_run test --live --yes
    assert_contains "$SANDBOX/last.stdout" "Live switching tests complete (0 failure(s))"
    python3 - "$MOCK_STATE/hypr.json" <<'PY'
import json, sys
st = json.load(open(sys.argv[1]))
m = {x["name"]: x for x in st["monitors"]}
lap, tv = m["eDP-1"], m["HDMI-A-1"]
assert not lap["disabled"] and lap["width"] == 1920 and lap["height"] == 1080 and lap["scale"] == 1.5 and lap["x"] == 0, lap
assert not tv["disabled"] and tv["width"] == 1360 and tv["height"] == 768 and abs(tv["scale"] - 1.0) < 1e-6 and tv["x"] == 1280, tv
PY
}

run_test "test subcommand is non-disruptive by default and gates --live on --yes" t_test_subcommand_non_disruptive_by_default
run_test "test --live --yes switches modes and restores exact pre-test geometry" t_test_live_yes_restores_exact_geometry

t_auto_position_preserves_already_active_geometry() {
    fast_config 'VERIFY_TIMEOUT=1' 'NOTIFY=false'
    # Initial dual geometry as on real machine: eDP-1 1920x1080 scale 1.5 at 0x0 (logical width 1280),
    # HDMI-A-1 1360x768 scale 1 at x=1280 (logical right edge = 1280+1360 = 2640).
    python3 - "$MOCK_STATE/hypr.json" <<'MOCKGEO_PY'
import json, sys
p = sys.argv[1]
st = json.load(open(p))
for m in st["monitors"]:
    if m["name"] == "HDMI-A-1":
        m.update(width=1360, height=768, scale=1.0, x=1280, y=0, refreshRate=60.015, disabled=False)
    elif m["name"] == "eDP-1":
        m.update(width=1920, height=1080, scale=1.5, x=0, y=0, refreshRate=60.008, disabled=False)
json.dump(st, open(p, "w"), indent=2)
MOCKGEO_PY
    assert_success ds_run dual
    assert_success ds_run laptop
    assert_success ds_run dual
    assert_success ds_run dual
    python3 - "$MOCK_STATE/hypr.json" <<'MOCKGEO_PY'
import json, sys
m = {x["name"]: x for x in json.load(open(sys.argv[1]))["monitors"]}
assert m["eDP-1"]["x"] == 0 and m["eDP-1"]["y"] == 0 and m["eDP-1"]["scale"] == 1.5 and not m["eDP-1"]["disabled"], m["eDP-1"]
assert m["HDMI-A-1"]["x"] == 1280 and m["HDMI-A-1"]["y"] == 0 and not m["HDMI-A-1"]["disabled"], m["HDMI-A-1"]
MOCKGEO_PY
}
run_test "auto position never relocates already-active laptop or TV outputs" t_auto_position_preserves_already_active_geometry
run_test "uninstall restores legacy unit byte-identically and removes our artifacts" t_uninstall_restores_legacy_service_and_removes_artifacts
run_test "uninstall flags (--no-restore-legacy, --keep-config, --purge) and backup retention" t_uninstall_flags_and_backups_retained
run_test "uninstall never deletes a foreign binary at ~/.local/bin/screencli" t_uninstall_refuses_to_delete_foreign_binary
run_test "uninstall refuses root and leaves installation intact" t_uninstall_refuses_root
run_test "completions restore pre-existing non-managed files on uninstall" t_completions_preserve_preexisting_user_files
run_test "unbundled bin/screencli install builds and installs self-contained binary" t_src_entrypoint_builds_and_installs

# ============================================================================
printf '\n== 7. Noctalia custom button integration ==\n'
# ============================================================================

t_noc_existing_button_exact_restore() {
    seed_noctalia_config
    local cfg="$XDG_CONFIG_HOME/noctalia/config.toml"
    local set="$XDG_STATE_HOME/noctalia/settings.toml"
    local orig_cfg_sum orig_set_sum
    orig_cfg_sum="$(sha256sum "$cfg" | cut -d' ' -f1)"
    orig_set_sum="$(sha256sum "$set" | cut -d' ' -f1)"

    assert_success ds_run install
    # action points to absolute installed bundle path (no '~' tilde, no bash -lc needed)
    local left
    left="$(toml_val "$cfg" widget.display_mode.actions.left)"
    assert_eq "exec $HOME/.local/bin/screencli toggle" "$left"
    # settings.toml did NOT define any of our widget keys -> untouched
    assert_eq "$orig_set_sum" "$(sha256sum "$set" | cut -d' ' -f1)" "settings.toml must stay untouched when it has no widget overrides"
    # Other widget untouched
    assert_eq "exec sudo -n /usr/local/bin/kbd-backlight-toggle" "$(toml_val "$cfg" widget.keyboard_light.actions.left)"
    # No extra *.toml files in noctalia config dir (would be loaded by Noctalia!)
    local toml_count
    toml_count="$(find "$XDG_CONFIG_HOME/noctalia" -maxdepth 1 -name '*.toml' | wc -l)"
    assert_eq 1 "$toml_count" "no extra *.toml files may be created inside ~/.config/noctalia"
    # No leftover temp files
    assert_eq 0 "$(find "$XDG_CONFIG_HOME/noctalia" -name '.ds-noc-*' | wc -l)"
    # Reload message sent because DS_NOCTALIA_RUNNING_OVERRIDE=1
    assert_contains "$MOCK_STATE/noctalia_msg.log" "msg config-reload"

    assert_success ds_run uninstall --no-restore-legacy
    # config.toml restored byte-identically!
    assert_eq "$orig_cfg_sum" "$(sha256sum "$cfg" | cut -d' ' -f1)" "config.toml not byte-identical after uninstall"
    assert_eq "$orig_set_sum" "$(sha256sum "$set" | cut -d' ' -f1)" "settings.toml not byte-identical after uninstall"
    assert_no_path "$XDG_STATE_HOME/screencli/restore/noctalia/manifest.json"
}

t_noc_settings_toml_override_handled() {
    seed_noctalia_config
    local cfg="$XDG_CONFIG_HOME/noctalia/config.toml"
    local set="$XDG_STATE_HOME/noctalia/settings.toml"
    cat >> "$set" <<'EOF'

[widget.display_mode.actions]
left = "exec /usr/local/bin/old-override-toggle"
EOF
    local orig_cfg_sum orig_set_sum
    orig_cfg_sum="$(sha256sum "$cfg" | cut -d' ' -f1)"
    orig_set_sum="$(sha256sum "$set" | cut -d' ' -f1)"

    assert_success ds_run install
    # Merged effective action (settings.toml wins over config.toml) must be OUR action
    assert_success noctalia msg config-get widget.display_mode.actions.left
    assert_eq "exec $HOME/.local/bin/screencli toggle" "$LAST_STDOUT" "settings.toml override would shadow our button action!"

    assert_success ds_run uninstall --no-restore-legacy
    assert_eq "$orig_cfg_sum" "$(sha256sum "$cfg" | cut -d' ' -f1)"
    assert_eq "$orig_set_sum" "$(sha256sum "$set" | cut -d' ' -f1)"
}

t_noc_creates_widget_when_missing_and_cleans_up() {
    seed_noctalia_without_button
    local cfg="$XDG_CONFIG_HOME/noctalia/config.toml"
    assert_success ds_run install

    assert_eq "custom_button" "$(toml_val "$cfg" widget.display_mode.type)"
    assert_eq '["launcher","clock","display_mode"]' "$(toml_val "$cfg" bar.default.start)"

    assert_success ds_run uninstall --no-restore-legacy
    assert_eq '["launcher","clock"]' "$(toml_val "$cfg" bar.default.start)"
    assert_eq "<MISSING>" "$(toml_val "$cfg" widget.display_mode.type)"
    # No orphan empty [widget.display_mode] table left behind
    python3 - "$cfg" <<'PY'
import sys, tomllib
d = tomllib.load(open(sys.argv[1], 'rb'))
assert 'display_mode' not in d.get('widget', {}), d.get('widget', {})
PY
}

t_noc_preserves_post_install_user_edits() {
    seed_noctalia_without_button
    local cfg="$XDG_CONFIG_HOME/noctalia/config.toml"
    assert_success ds_run install

    # User customizes glyph of the newly-created widget after install
    python3 - "$cfg" <<'PYIN'
import sys, re, tomllib
p = sys.argv[1]
s = open(p).read()
m = re.search(r'(\[widget\.display_mode\]\n)(.*?)(?=\n\[|\Z)', s, re.S)
assert m, s
blk = m.group(2)
if 'glyph =' in blk:
    new_blk = re.sub(r'glyph\s*=.*', 'glyph = "television-custom"', blk)
else:
    new_blk = 'glyph = "television-custom"\n' + blk
s = s[:m.start(2)] + new_blk + s[m.end(2):]
open(p, "w").write(s)
assert tomllib.loads(s)['widget']['display_mode']['glyph'] == 'television-custom'
PYIN
    # Widget was created by us and then customized by user -> uninstall leaves widget AND bar entry intact
    assert_success ds_run uninstall --no-restore-legacy
    assert_eq "television-custom" "$(toml_val "$cfg" widget.display_mode.glyph)"
    assert_eq "custom_button" "$(toml_val "$cfg" widget.display_mode.type)"
    assert_eq '["launcher","clock","display_mode"]' "$(toml_val "$cfg" bar.default.start)"
}

t_noc_preserves_modified_action_on_existing_widget() {
    seed_noctalia_config
    local cfg="$XDG_CONFIG_HOME/noctalia/config.toml"
    assert_success ds_run install

    # User manually changes left action after our install
    python3 - "$cfg" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('left = "exec ' + __import__('os').environ['HOME'] + '/.local/bin/screencli toggle"',
              'left = "exec /custom/user/script.sh"')
open(p, "w").write(s)
PY
    assert_success ds_run uninstall --no-restore-legacy
    # User's post-install custom action must NOT be clobbered back to old action
    assert_eq "exec /custom/user/script.sh" "$(toml_val "$cfg" widget.display_mode.actions.left)"
}

t_noc_uninstall_removes_only_our_widget_from_modified_bar_array() {
    seed_noctalia_without_button
    local cfg="$XDG_CONFIG_HOME/noctalia/config.toml"
    assert_success ds_run install

    # User reorders/adds another widget while keeping display_mode untouched
    python3 - "$cfg" <<'PY'
import sys, re, tomllib
p = sys.argv[1]
s = open(p).read()
s2, n = re.subn(r'start\s*=\s*\[[^\]]*\]', 'start = [ "clock", "display_mode", "launcher", "other" ]', s, count=1)
assert n == 1, s
assert tomllib.loads(s2)['bar']['default']['start'] == ["clock", "display_mode", "launcher", "other"]
open(p, "w").write(s2)
PY
    # Note: user_modified_new_widget stays False (widget table untouched), bar array modified ->
    # our uninstall removes ONLY display_mode from cur_val and keeps user ordering/other widgets.
    assert_success ds_run uninstall --no-restore-legacy
    assert_eq '["clock","launcher","other"]' "$(toml_val "$cfg" bar.default.start)"
}

t_noc_validation_failure_rolls_back() {
    seed_noctalia_config
    local cfg="$XDG_CONFIG_HOME/noctalia/config.toml"
    local orig_cfg_sum
    orig_cfg_sum="$(sha256sum "$cfg" | cut -d' ' -f1)"

    # Mock validator fails when action contains screencli
    touch "$MOCK_STATE/noc_fail_on_action"

    # Explicit --noctalia makes failure fatal for install command; files must be rolled back byte-identically
    assert_failure ds_run install --noctalia
    assert_eq "$orig_cfg_sum" "$(sha256sum "$cfg" | cut -d' ' -f1)" "Noctalia config must be rolled back byte-identically on validation failure"
    assert_no_path "$XDG_STATE_HOME/screencli/restore/noctalia/manifest.json" # rolled back to pre-install (no manifest)
}

t_noc_flags_and_auto_skip() {
    # --no-noctalia leaves config byte-identical even when Noctalia present
    seed_noctalia_config
    local cfg="$XDG_CONFIG_HOME/noctalia/config.toml"
    local orig_sum
    orig_sum="$(sha256sum "$cfg" | cut -d' ' -f1)"
    assert_success ds_run install --no-noctalia
    assert_eq "$orig_sum" "$(sha256sum "$cfg" | cut -d' ' -f1)"

    # NOCTALIA_INTEGRATION=no via env also skips in default auto flow
    assert_success env DS_NOCTALIA_INTEGRATION=no "$BUNDLE" install
    assert_eq "$orig_sum" "$(sha256sum "$cfg" | cut -d' ' -f1)"

    # Uninstall when nothing managed leaves Noctalia config untouched
    assert_success ds_run uninstall --no-restore-legacy
    assert_eq "$orig_sum" "$(sha256sum "$cfg" | cut -d' ' -f1)"

    # auto mode with NO Noctalia binary and NO Noctalia config dir -> skips cleanly, exit 0
    rm -rf "$XDG_CONFIG_HOME/noctalia" "$XDG_STATE_HOME/noctalia"
    rm -f "$SANDBOX/mockbin/noctalia"
    assert_success ds_run install # default auto
    assert_no_path "$XDG_CONFIG_HOME/noctalia/config.toml"
}

run_test "Noctalia existing custom button action updated; uninstall restores byte-identical files" t_noc_existing_button_exact_restore
run_test "Noctalia settings.toml overrides are edited there and restored on uninstall" t_noc_settings_toml_override_handled
run_test "Noctalia missing widget is created and pruned cleanly on uninstall" t_noc_creates_widget_when_missing_and_cleans_up
run_test "Noctalia customized newly-created widget is left intact on uninstall" t_noc_preserves_post_install_user_edits
run_test "Noctalia preserves user-modified action on existing widget during uninstall" t_noc_preserves_modified_action_on_existing_widget
run_test "Noctalia uninstall removes only our widget from user-modified bar array" t_noc_uninstall_removes_only_our_widget_from_modified_bar_array
run_test "Noctalia validation failure rolls back config byte-identically" t_noc_validation_failure_rolls_back
run_test "Noctalia --no-noctalia and auto-skip modes never touch Noctalia files" t_noc_flags_and_auto_skip

# ============================================================================
printf '\n== 8. Static syntax, completions and build consistency ==\n'
# ============================================================================

t_static_bash_syntax_all_files() {
    local f
    for f in "$ROOT"/lib/*.sh "$ROOT/bin/screencli" "$ROOT/build.sh" "$ROOT/install.sh" \
             "$ROOT"/tests/*.sh "$ROOT"/tests/fixtures/* "$ROOT/dist/screencli"; do
        bash -n "$f" || _fail "bash -n failed on $f"
    done
    for f in "$ROOT"/tests/mocks/*; do
        [[ -f "$f" ]] || continue
        case "$(head -n 1 "$f")" in
            *python3*) python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read())' "$f" || _fail "python syntax check failed on $f" ;;
            *) bash -n "$f" || _fail "bash -n failed on $f" ;;
        esac
    done
}

t_fish_completion_syntax_and_bash_completion_logic() {
    local fish_bin=""
    for cand in /usr/bin/fish /usr/local/bin/fish; do
        if [[ -x "$cand" ]]; then fish_bin="$cand"; break; fi
    done
    if [[ -z "$fish_bin" ]]; then
        # PATH before sandbox would also work; check original PATH dirs
        fish_bin="$(ls /usr/bin/fish* 2>/dev/null | head -n 1 || true)"
    fi
    if [[ -n "$fish_bin" && -x "$fish_bin" ]]; then
        "$fish_bin" -n "$ROOT/completions/screencli.fish" || _fail "fish -n failed on completions"
    else
        printf '         (fish binary not found — skipping fish -n)\n'
    fi

    # Bash completion function test
    (
        source "$ROOT/completions/screencli.bash"
        COMP_WORDS=(screencli "")
        COMP_CWORD=1
        _screencli_completions
        [[ " ${COMPREPLY[*]} " == *" toggle "* && " ${COMPREPLY[*]} " == *" install "* ]] || exit 1

        COMP_WORDS=(screencli install --)
        COMP_CWORD=2
        _screencli_completions
        [[ " ${COMPREPLY[*]} " == *" --noctalia "* ]] || exit 1

        COMP_WORDS=(screencli status --j)
        COMP_CWORD=2
        _screencli_completions
        assert_eq "--json" "${COMPREPLY[*]}"
    ) || _fail "bash completion logic returned unexpected candidates"
}

t_repo_derived_files_in_sync() {
    # build.sh regenerated them at test start; verify they match embedded functions and defaults
    bash "$ROOT/build.sh" >/dev/null || _fail "build.sh failed"
    assert_contains "$ROOT/completions/screencli.fish" "# Fish completions for screencli"
    assert_contains "$ROOT/completions/screencli.bash" "# Bash completions for screencli"
    assert_contains "$ROOT/config/config.example" "TV_OUTPUT=HDMI-A-1"
    assert_contains "$ROOT/config/config.example" "LAPTOP_SCALE=1.5"

    # Verify installing via repo build embeds the current source version
    local v_out
    v_out="$("$ROOT/dist/screencli" --version)"
    assert_eq "screencli 2.1.0" "$v_out"
}

run_test "bash -n and py_compile pass on all project scripts, mocks and bundle" t_static_bash_syntax_all_files
run_test "Fish completion syntax and Bash completion candidates are valid" t_fish_completion_syntax_and_bash_completion_logic
run_test "build.sh regenerates derived completions and config example in sync" t_repo_derived_files_in_sync

# ============================================================================
printf '\n== 8b. Uninstall and rollback safety regressions ==\n'
# ============================================================================

t_uninstall_legacy_restore_start_failure_and_retry() {
    seed_legacy_setup
    local orig_unit_sum
    orig_unit_sum="$(sha256sum "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service" | cut -d' ' -f1)"
    assert_success ds_run install --no-noctalia

    # Force legacy service enable --now to fail to start
    printf 'tv-display-fallback.service\n' > "$MOCK_STATE/systemd/fail_start"

    assert_failure ds_run uninstall
    assert_not_contains "$SANDBOX/last.stdout" "legacy fallback loop active again"
    assert_not_contains "$SANDBOX/last.stdout" "ScreenCLI uninstalled."
    assert_contains "$SANDBOX/last.stdout" "uninstall incomplete"
    assert_file_exists "$XDG_STATE_HOME/screencli/restore/legacy/tv-display-fallback.service"
    assert_file_exists "$XDG_STATE_HOME/screencli/restore/legacy_migrated"

    # Correct the failure and retry -> succeeds and restores legacy service
    rm -f "$MOCK_STATE/systemd/fail_start"
    assert_success ds_run uninstall
    assert_unit_enabled "tv-display-fallback.service"
    assert_unit_active "tv-display-fallback.service"
    assert_eq "$orig_unit_sum" "$(sha256sum "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service" | cut -d' ' -f1)"
    assert_contains "$SANDBOX/last.stdout" "legacy fallback loop active again"
    assert_no_path "$XDG_STATE_HOME/screencli/restore"
}

t_uninstall_legacy_missing_backup_fails_and_preserves_metadata() {
    seed_legacy_setup
    assert_success ds_run install --no-noctalia
    rm -f "$XDG_STATE_HOME/screencli/restore/legacy/tv-display-fallback.service"

    assert_failure ds_run uninstall
    assert_contains "$SANDBOX/last.stderr" "backup not found"
    assert_not_contains "$SANDBOX/last.stdout" "legacy fallback loop active again"
    assert_file_exists "$XDG_STATE_HOME/screencli/restore/legacy_migrated"
}

t_uninstall_systemd_stop_disable_reload_failures() {
    # Subcase 1: stop failure
    assert_success ds_run install --no-noctalia
    printf 'screencli.service\n' > "$MOCK_STATE/systemd/fail_stop"
    assert_failure ds_run uninstall --no-restore-legacy
    assert_contains "$SANDBOX/last.stderr" "Failed to stop screencli.service"
    [[ -d "$XDG_STATE_HOME/screencli/restore" ]] || _fail "restore dir deleted after stop failure"
    rm -f "$MOCK_STATE/systemd/fail_stop"
    assert_success ds_run uninstall --no-restore-legacy
    assert_no_path "$XDG_STATE_HOME/screencli/restore"

    # Subcase 2: disable failure
    assert_success ds_run install --no-noctalia
    printf 'screencli.service\n' > "$MOCK_STATE/systemd/fail_disable"
    assert_failure ds_run uninstall --no-restore-legacy
    assert_contains "$SANDBOX/last.stderr" "Failed to disable screencli.service"
    [[ -d "$XDG_STATE_HOME/screencli/restore" ]] || _fail "restore dir deleted after disable failure"
    rm -f "$MOCK_STATE/systemd/fail_disable"
    assert_success ds_run uninstall --no-restore-legacy
    assert_no_path "$XDG_STATE_HOME/screencli/restore"

    # Subcase 3: daemon-reload failure
    assert_success ds_run install --no-noctalia
    touch "$MOCK_STATE/systemd/fail_daemon_reload"
    assert_failure ds_run uninstall --no-restore-legacy
    assert_contains "$SANDBOX/last.stderr" "daemon-reload"
    [[ -d "$XDG_STATE_HOME/screencli/restore" ]] || _fail "restore dir deleted after daemon-reload failure"
    rm -f "$MOCK_STATE/systemd/fail_daemon_reload"
    assert_success ds_run uninstall --no-restore-legacy
    assert_no_path "$XDG_STATE_HOME/screencli/restore"
}

t_uninstall_noctalia_failure_preserves_metadata_and_retries() {
    seed_noctalia_config
    local cfg="$XDG_CONFIG_HOME/noctalia/config.toml"
    local orig_cfg_sum
    orig_cfg_sum="$(sha256sum "$cfg" | cut -d' ' -f1)"

    assert_success ds_run install
    local manifest="$XDG_STATE_HOME/screencli/restore/noctalia/manifest.json"
    assert_file_exists "$manifest"

    # Save valid manifest, then corrupt it to trigger ds_noc_py failure
    cp -p "$manifest" "$SANDBOX/manifest.valid.json"
    local installed_cfg_sum
    installed_cfg_sum="$(sha256sum "$cfg" | cut -d' ' -f1)"
    printf '{not valid json\n' > "$manifest"

    assert_failure ds_run uninstall --no-restore-legacy
    assert_contains "$SANDBOX/last.stderr" "Failed to restore Noctalia button settings"
    assert_file_exists "$manifest"
    assert_eq "$installed_cfg_sum" "$(sha256sum "$cfg" | cut -d' ' -f1)" "Noctalia config must be preserved on uninstall failure"

    # Restore valid manifest and retry -> succeeds and restores byte-identically
    cp -p "$SANDBOX/manifest.valid.json" "$manifest"
    assert_success ds_run uninstall --no-restore-legacy
    assert_eq "$orig_cfg_sum" "$(sha256sum "$cfg" | cut -d' ' -f1)" "Noctalia config not restored byte-identically on retry"
    assert_no_path "$XDG_STATE_HOME/screencli/restore"
}

t_uninstall_noctalia_missing_python_preserves_manifest_and_retries() {
    seed_noctalia_config
    local cfg="$XDG_CONFIG_HOME/noctalia/config.toml"
    local orig_cfg_sum
    orig_cfg_sum="$(sha256sum "$cfg" | cut -d' ' -f1)"

    assert_success ds_run install
    local manifest="$XDG_STATE_HOME/screencli/restore/noctalia/manifest.json"
    assert_file_exists "$manifest"

    # Build a PATH without python3 (copy safebin symlinks except python3)
    local nopy="$SANDBOX/nopybin"
    mkdir -p "$nopy"
    local ent
    for ent in "$DS_TEST_SAFEBIN"/*; do
        [[ "$(basename "$ent")" == "python3" ]] && continue
        ln -sf "$(readlink -f "$ent")" "$nopy/$(basename "$ent")"
    done
    # Remove python3-based mocks from mockbin copy so systemctl is unavailable too or only copy non-python3 ones
    local nopy_mock="$SANDBOX/nopymock"
    mkdir -p "$nopy_mock"
    for ent in "$SANDBOX/mockbin"/*; do
        local bn
        bn="$(basename "$ent")"
        case "$bn" in
            systemctl|hyprctl|noctalia|kscreen-doctor|swaymsg|wlr-randr|xrandr|busctl|gdbus) continue ;;
            *) ln -sf "$ent" "$nopy_mock/$bn" ;;
        esac
    done

    assert_failure env PATH="$nopy_mock:$nopy" "$BUNDLE" uninstall --no-restore-legacy
    assert_contains "$SANDBOX/last.stderr" "python3 not found"
    assert_file_exists "$manifest"
    assert_file_exists "$XDG_STATE_HOME/screencli/install.state"

    # Retry with normal PATH (python3 available) -> succeeds and restores byte-identically
    assert_success ds_run uninstall --no-restore-legacy
    assert_eq "$orig_cfg_sum" "$(sha256sum "$cfg" | cut -d' ' -f1)"
    assert_no_path "$XDG_STATE_HOME/screencli/restore"
}

t_uninstall_completion_restore_failure_and_retry() {
    local fish_c="$XDG_CONFIG_HOME/fish/completions/screencli.fish"
    mkdir -p "$(dirname "$fish_c")"
    printf '# original user fish completion\ncomplete -c screencli -a mine\n' > "$fish_c"
    local orig_sum
    orig_sum="$(sha256sum "$fish_c" | cut -d' ' -f1)"

    assert_success ds_run install --no-noctalia
    local orig_list="$XDG_STATE_HOME/screencli/restore/completions_orig.list"
    assert_file_exists "$orig_list"
    local bak_path
    bak_path="$(cut -f2 "$orig_list" | head -n 1)"
    assert_file_exists "$bak_path"

    # Move backup aside to force restore failure
    mv "$bak_path" "$SANDBOX/fish_bak_saved"
    assert_failure ds_run uninstall --no-restore-legacy
    assert_contains "$SANDBOX/last.stderr" "Missing backup for pre-existing completion file"
    assert_file_exists "$orig_list"

    # Restore backup and retry -> succeeds and restores original file byte-identically
    mv "$SANDBOX/fish_bak_saved" "$bak_path"
    assert_success ds_run uninstall --no-restore-legacy
    assert_eq "$orig_sum" "$(sha256sum "$fish_c" | cut -d' ' -f1)"
    assert_no_path "$XDG_STATE_HOME/screencli/restore"
}

t_uninstall_autostart_restore_failure_and_retry() {
    local ap="$XDG_CONFIG_HOME/autostart/screencli.desktop"
    mkdir -p "$(dirname "$ap")"
    printf '[Desktop Entry]\nName=Custom User Autostart\nExec=/usr/bin/true\n' > "$ap"
    local orig_sum
    orig_sum="$(sha256sum "$ap" | cut -d' ' -f1)"

    # Install in non-systemd mode so autostart is used and backed up
    touch "$MOCK_STATE/systemd/unavailable"
    assert_success ds_run install --no-noctalia --no-start
    local orig_list="$XDG_STATE_HOME/screencli/restore/autostart_orig.list"
    assert_file_exists "$orig_list"
    local bak_path
    bak_path="$(cut -f2 "$orig_list" | head -n 1)"
    assert_file_exists "$bak_path"

    # Move backup aside to force restore failure
    mv "$bak_path" "$SANDBOX/autostart_bak_saved"
    assert_failure ds_run uninstall --no-restore-legacy
    assert_contains "$SANDBOX/last.stderr" "Missing backup for pre-existing autostart file"
    assert_file_exists "$orig_list"

    # Restore backup and retry -> succeeds and restores original file byte-identically
    mv "$SANDBOX/autostart_bak_saved" "$bak_path"
    assert_success ds_run uninstall --no-restore-legacy
    assert_eq "$orig_sum" "$(sha256sum "$ap" | cut -d' ' -f1)"
    assert_no_path "$XDG_STATE_HOME/screencli/restore"
}

t_uninstall_purge_preserves_metadata_on_failure_and_backups_always() {
    seed_legacy_setup
    assert_success ds_run install --no-noctalia
    local backup_dir="$XDG_STATE_HOME/screencli/backups"
    local pre_backup_file
    pre_backup_file="$(find "$backup_dir" -type f | head -n 1)"
    local pre_backup_sum
    pre_backup_sum="$(sha256sum "$pre_backup_file" | cut -d' ' -f1)"

    # Force legacy restore failure with --purge
    printf 'tv-display-fallback.service\n' > "$MOCK_STATE/systemd/fail_start"
    assert_failure ds_run uninstall --purge
    assert_contains "$SANDBOX/last.stderr" "Skipping --purge"
    [[ -d "$XDG_STATE_HOME/screencli/restore" ]] || _fail "restore metadata deleted on failed --purge uninstall"
    assert_file_exists "$XDG_STATE_HOME/screencli/install.state"
    assert_eq "$pre_backup_sum" "$(sha256sum "$pre_backup_file" | cut -d' ' -f1)"

    # Fix failure and retry with --purge -> backups STILL preserved!
    rm -f "$MOCK_STATE/systemd/fail_start"
    assert_success ds_run uninstall --purge
    assert_no_path "$XDG_STATE_HOME/screencli/restore"
    assert_no_path "$XDG_STATE_HOME/screencli/install.state"
    assert_no_path "$XDG_STATE_HOME/screencli/screencli.log"
    assert_file_exists "$pre_backup_file"
    assert_eq "$pre_backup_sum" "$(sha256sum "$pre_backup_file" | cut -d' ' -f1)"
}

t_uninstall_idempotent_repeated_and_clean_system() {
    # Uninstall on clean system (never installed) succeeds cleanly
    assert_success ds_run uninstall --no-restore-legacy

    # Install, uninstall, uninstall again -> all succeed cleanly
    assert_success ds_run install --no-noctalia
    assert_success ds_run uninstall --no-restore-legacy
    assert_success ds_run uninstall --no-restore-legacy
    assert_success ds_run uninstall --keep-config --no-restore-legacy
}

t_uninstall_essential_backup_failure_aborts_before_changes() {
    assert_success ds_run install --no-noctalia
    local cfg="$XDG_CONFIG_HOME/screencli/config"
    local orig_sum
    orig_sum="$(sha256sum "$cfg" | cut -d' ' -f1)"

    # Make essential config file unreadable so backup fails
    chmod 000 "$cfg"
    assert_failure ds_run uninstall --no-restore-legacy
    assert_contains "$SANDBOX/last.stderr" "aborting uninstall before making any changes"
    # Nothing must have been stopped or deleted
    assert_unit_active "screencli.service"
    assert_unit_enabled "screencli.service"
    assert_exec_exists "$HOME/.local/bin/screencli"
    assert_file_exists "$XDG_CONFIG_HOME/systemd/user/screencli.service"
    assert_file_exists "$cfg"
    [[ -d "$XDG_STATE_HOME/screencli/restore" ]] || _fail "restore dir should still exist after backup failure"

    # Restore readability and verify uninstall now succeeds and saves byte-identical backup
    chmod 0644 "$cfg"
    assert_success ds_run uninstall --no-restore-legacy
    local saved_cfg
    saved_cfg="$(find "$XDG_STATE_HOME/screencli/backups" -path '*/uninstall/config' -type f | sort | tail -n 1)"
    assert_file_exists "$saved_cfg"
    assert_eq "$orig_sum" "$(sha256sum "$saved_cfg" | cut -d' ' -f1)"
}

t_uninstall_optional_backup_missing_and_unreadable() {
    assert_success ds_run install --no-noctalia
    # Missing optional files must not block uninstall
    rm -f "$XDG_STATE_HOME/screencli/install.state" "$XDG_STATE_HOME/screencli/screencli.log"
    assert_success ds_run uninstall --no-restore-legacy
    assert_no_path "$XDG_STATE_HOME/screencli/restore"

    # Unreadable optional log file warns rather than aborting uninstall
    assert_success ds_run install --no-noctalia
    printf 'log line\n' > "$XDG_STATE_HOME/screencli/screencli.log"
    chmod 000 "$XDG_STATE_HOME/screencli/screencli.log"
    assert_success ds_run uninstall --no-restore-legacy
    assert_contains "$SANDBOX/last.stderr" "Could not back up optional log file"
    assert_no_path "$XDG_STATE_HOME/screencli/restore"
    chmod 0644 "$XDG_STATE_HOME/screencli/screencli.log" 2>/dev/null || true
}

run_test "uninstall fails truthfully on legacy service start failure and succeeds on retry" t_uninstall_legacy_restore_start_failure_and_retry
run_test "uninstall fails and preserves metadata when legacy unit backup is missing" t_uninstall_legacy_missing_backup_fails_and_preserves_metadata
run_test "uninstall catches systemd stop/disable/daemon-reload failures and retries cleanly" t_uninstall_systemd_stop_disable_reload_failures
run_test "uninstall preserves Noctalia manifest on failure and restores cleanly on retry" t_uninstall_noctalia_failure_preserves_metadata_and_retries
run_test "uninstall fails and preserves manifest when python3 is missing during Noctalia restore" t_uninstall_noctalia_missing_python_preserves_manifest_and_retries
run_test "uninstall catches completion restore failure, preserves metadata, and succeeds on retry" t_uninstall_completion_restore_failure_and_retry
run_test "uninstall catches autostart restore failure, preserves metadata, and succeeds on retry" t_uninstall_autostart_restore_failure_and_retry
run_test "uninstall --purge preserves restore metadata on failure and never deletes safety backups" t_uninstall_purge_preserves_metadata_on_failure_and_backups_always
run_test "uninstall is idempotent on clean systems and repeated runs" t_uninstall_idempotent_repeated_and_clean_system
run_test "uninstall aborts before any changes when essential backup fails" t_uninstall_essential_backup_failure_aborts_before_changes
run_test "uninstall tolerates missing or unreadable optional backup files with warning" t_uninstall_optional_backup_missing_and_unreadable

# ============================================================================
# shellcheck source=tests/v2-tests.sh
source "$ROOT/tests/v2-tests.sh"

# ============================================================================
# 10. ScreenCLI rename, compatibility alias, and safe migration regressions
# ============================================================================
printf '\n== 10. ScreenCLI rename, compatibility alias and safe migration ==\n'

t_screencli_identity_and_service() {
    assert_success ds_run --version
    assert_contains "$SANDBOX/last.stdout" "screencli 2.1.0"
    assert_success ds_run --help
    assert_contains "$SANDBOX/last.stdout" "ScreenCLI 2.1.0"
    assert_contains "$SANDBOX/last.stdout" "Usage: screencli"
    assert_contains "$SANDBOX/last.stdout" "display-switch"

    assert_success ds_run install --no-noctalia
    assert_exec_exists "$HOME/.local/bin/screencli"
    assert_symlink "$HOME/.local/bin/display-switch"
    assert_eq "screencli" "$(readlink "$HOME/.local/bin/display-switch")" "compat symlink target"
    assert_file_exists "$XDG_CONFIG_HOME/systemd/user/screencli.service"
    assert_contains "$XDG_CONFIG_HOME/systemd/user/screencli.service" "Description=ScreenCLI"
    assert_unit_enabled "screencli.service"
    assert_unit_active "screencli.service"

    assert_success ds_run status --json
    python3 - "$LAST_STDOUT" <<'PY' || _fail "status JSON missing screencli/display-switch service keys"
import json, sys
d = json.loads(sys.argv[1])
assert d["version"] == "2.1.0"
assert d["services"]["screencli"]["enabled"] is True
assert d["services"]["screencli"]["active"] is True
assert d["services"]["display-switch"]["enabled"] is True
assert d["services"]["display-switch"]["active"] is True
PY

    assert_file_exists "$XDG_CONFIG_HOME/fish/completions/screencli.fish"
    assert_contains "$XDG_CONFIG_HOME/fish/completions/screencli.fish" "screencli display-switch"
    assert_file_exists "$XDG_DATA_HOME/bash-completion/completions/screencli"
    assert_contains "$XDG_DATA_HOME/bash-completion/completions/screencli" "complete -F _screencli_completions screencli display-switch"
}

t_screencli_compat_alias_commands() {
    # Bundled compatibility symlink
    assert_symlink "$COMPAT_BUNDLE"
    assert_eq "screencli" "$(readlink "$COMPAT_BUNDLE")" "dist/display-switch symlink target"
    assert_success "$COMPAT_BUNDLE" --version
    assert_contains "$SANDBOX/last.stdout" "screencli 2.1.0"

    # Source compatibility wrapper
    assert_success bash "$COMPAT_SRC_CLI" --version
    assert_contains "$SANDBOX/last.stdout" "screencli 2.1.0"

    # Installed compatibility symlink runs full CLI commands
    assert_success ds_run install --no-noctalia
    assert_success "$HOME/.local/bin/display-switch" status --json
    assert_contains "$SANDBOX/last.stdout" '"version": "2.1.0"'
    assert_success "$HOME/.local/bin/display-switch" toggle
    assert_not_active eDP-1
    assert_active HDMI-A-1
    assert_success "$HOME/.local/bin/display-switch" dual
    assert_active eDP-1
    assert_active HDMI-A-1
}

t_screencli_safe_migration_preserves_old_files() {
    # Seed a pre-rename Display Switch installation (config, state, systemd unit)
    local old_cfg_dir="$XDG_CONFIG_HOME/display-switch"
    local old_state_dir="$XDG_STATE_HOME/display-switch"
    local old_unit="$XDG_CONFIG_HOME/systemd/user/display-switch.service"
    mkdir -p -- "$old_cfg_dir" "$old_state_dir" "$XDG_CONFIG_HOME/systemd/user"
    printf 'TV_OUTPUT="HDMI-A-1"\nLAPTOP_OUTPUT="eDP-1"\nLAPTOP_SCALE=1.25\nTV_NAME="Living Room TV"\n' > "$old_cfg_dir/config"
    printf 'old-log-entry\n' > "$old_state_dir/display-switch.log"
    cat > "$old_unit" <<EOF
[Unit]
Description=Display Switch - restore laptop display when TV disconnects
[Service]
Type=simple
ExecStart=$HOME/.local/bin/display-switch daemon
[Install]
WantedBy=default.target
EOF
    systemctl --user enable --now display-switch.service >/dev/null 2>&1
    local old_cfg_sum
    old_cfg_sum="$(sha256sum "$old_cfg_dir/config" | cut -d' ' -f1)"

    # Before install, screencli reads legacy config without modifying or deleting it
    assert_success ds_run status --json
    assert_contains "$SANDBOX/last.stdout" '"laptop_output": "eDP-1"'
    assert_eq "$old_cfg_sum" "$(sha256sum "$old_cfg_dir/config" | cut -d' ' -f1)"

    # Install migrates config (copy) and service (stop/disable/backup), leaving old files intact
    assert_success ds_run install --no-noctalia
    assert_file_exists "$XDG_CONFIG_HOME/screencli/config"
    assert_contains "$XDG_CONFIG_HOME/screencli/config" 'LAPTOP_SCALE=1.25'
    assert_contains "$XDG_CONFIG_HOME/screencli/config" 'TV_NAME="Living Room TV"'
    # Old config and state files MUST remain untouched
    assert_file_exists "$old_cfg_dir/config"
    assert_eq "$old_cfg_sum" "$(sha256sum "$old_cfg_dir/config" | cut -d' ' -f1)"
    assert_file_exists "$old_state_dir/display-switch.log"
    # Old service stopped/disabled, new screencli.service active/enabled
    assert_unit_inactive "display-switch.service"
    assert_unit_disabled "display-switch.service"
    assert_unit_active "screencli.service"
    assert_unit_enabled "screencli.service"
    assert_file_exists "$XDG_STATE_HOME/screencli/restore/prev/display-switch.service"
}

t_screencli_compat_alias_spares_foreign_binary() {
    mkdir -p -- "$HOME/.local/bin"
    printf '#!/usr/bin/env bash\necho foreign-tool\n' > "$HOME/.local/bin/display-switch"
    chmod 0755 "$HOME/.local/bin/display-switch"
    assert_success ds_run install --no-noctalia
    assert_no_symlink "$HOME/.local/bin/display-switch"
    assert_contains "$HOME/.local/bin/display-switch" "foreign-tool"
    assert_exec_exists "$HOME/.local/bin/screencli"
}

run_test "screencli identity, screencli.service and dual-command completions" t_screencli_identity_and_service
run_test "display-switch backward-compatibility alias works across bin, dist and install" t_screencli_compat_alias_commands
run_test "safe migration from display-switch preserves old config and state files" t_screencli_safe_migration_preserves_old_files
run_test "install never overwrites a foreign binary at ~/.local/bin/display-switch" t_screencli_compat_alias_spares_foreign_binary

printf '\n============================================================\n'
printf 'Test summary: %d passed, %d failed, %d skipped (filtered).\n' "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT"
if (( FAIL_COUNT > 0 )); then
    printf 'Failed tests:\n'
    for n in "${FAILED_NAMES[@]}"; do
        printf '  - %s\n' "$n"
    done
    printf '============================================================\n'
    exit 1
fi
printf '============================================================\n'
exit 0
