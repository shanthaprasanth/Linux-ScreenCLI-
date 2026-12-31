# shellcheck shell=bash
# tests/helpers.sh — isolated sandbox setup and assertions for ScreenCLI tests.
# Sourced by tests/run-tests.sh. Never touches real $HOME, real systemd, or real hyprctl.

ds_make_safebin() {
    # Build a minimal curated bin dir (no hyprctl/systemctl/noctalia/notify-send/pgrep/loginctl/id)
    # containing ONLY symlinks to the ~65 standard utilities scripts and tests actually invoke.
    # Tiny (~65 symlinks) and never exposes real compositor/init/desktop daemons.
    local dst="${1:-}"
    if [[ -z "$dst" || "$dst" == "/" || "$dst" == "." ]]; then
        printf 'FATAL: refusing to populate unsafe safebin dir: %q\n' "$dst" >&2
        return 1
    fi
    mkdir -p -- "$dst" || return 1
    local t src
    for t in python3 jq flock bash sh env sed grep awk cut tr sort head tail stat dirname basename \
             readlink mktemp chmod mkdir rmdir rm mv cp ln date sleep cat wc find xargs touch cmp diff \
             sha256sum cksum ps tee uname ls which realpath expr seq od printf getconf getent nproc \
             less more file systemd-escape setsid timeout bashbug; do
        [[ -e "$dst/$t" ]] && continue
        for src in "/usr/bin/$t" "/bin/$t"; do
            if [[ -x "$src" && ! -d "$src" ]]; then
                ln -sf "$src" "$dst/$t" 2>/dev/null || true
                break
            fi
        done
    done
    return 0
}

setup_sandbox() {
    local dir="$1"
    SANDBOX="$dir"
    export SANDBOX
    export HOME="$SANDBOX/home"
    export XDG_CONFIG_HOME="$HOME/.config"
    export XDG_DATA_HOME="$HOME/.local/share"
    export XDG_STATE_HOME="$HOME/.local/state"
    export XDG_RUNTIME_DIR="$SANDBOX/runtime"
    export MOCK_STATE="$SANDBOX/mock"

    mkdir -p -- "$HOME" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_RUNTIME_DIR" "$MOCK_STATE" "$SANDBOX/mockbin" "$MOCK_STATE/systemd"
    chmod 0700 "$XDG_RUNTIME_DIR"

    local m mp
    chmod +x "$ROOT/tests/mocks/"*
    for mp in "$ROOT/tests/mocks/"*; do
        [[ -f "$mp" ]] || continue
        case "$mp" in *.py) continue ;; esac
        m="$(basename "$mp")"
        ln -sf "$mp" "$SANDBOX/mockbin/$m"
    done
    # Isolated PATH: mockbin first, then a curated bin dir of system tools with ALL real
    # hyprctl/systemctl/noctalia/notify-send/pgrep/loginctl/id binaries excluded so removing a
    # mock can NEVER accidentally invoke a real host daemon or tool.
    if [[ -z "${DS_TEST_SAFEBIN:-}" || ! -d "${DS_TEST_SAFEBIN:-/nonexistent}" ]]; then
        DS_TEST_SAFEBIN="$SANDBOX/safebin"
        ds_make_safebin "$DS_TEST_SAFEBIN"
        export DS_TEST_SAFEBIN
    fi
    export PATH="$SANDBOX/mockbin:$DS_TEST_SAFEBIN"

    unset DISPLAY WAYLAND_DISPLAY XDG_CURRENT_DESKTOP XDG_SESSION_DESKTOP XDG_SESSION_TYPE \
        HYPRLAND_INSTANCE_SIGNATURE HYPRLAND_CMD SWAYSOCK KDE_FULL_SESSION DESKTOP_SESSION \
        DBUS_SESSION_BUS_ADDRESS SCREENCLI_CONFIG SCREENCLI_BIN_DIR SCREENCLI_LOG_FILE DISPLAY_SWITCH_CONFIG DISPLAY_SWITCH_BIN_DIR DISPLAY_SWITCH_LOG_FILE DS_DEBUG MOCK_UID \
        DS_TV_OUTPUT DS_LAPTOP_OUTPUT DS_TV_NAME DS_LAPTOP_SCALE DS_TV_SCALE DS_BACKEND \
        DS_POLL_INTERVAL DS_MISS_THRESHOLD DS_VERIFY_TIMEOUT DS_NOTIFY DS_OS_RELEASE_FILE \
        DS_NOCTALIA_INTEGRATION DS_NOCTALIA_WIDGET DS_NOCTALIA_BAR DS_NOCTALIA_POSITION \
        DS_MONITOR_BACKEND DS_NOCTALIA_RUNNING_OVERRIDE MOCK_SESSION_TYPE MOCK_SESSION_DESKTOP \
        MOCK_SESSION_CLASS || true

    export HYPRLAND_INSTANCE_SIGNATURE="sandbox-his"
    export XDG_CURRENT_DESKTOP="Hyprland"
    export XDG_SESSION_DESKTOP="Hyprland"
    export XDG_SESSION_TYPE="wayland"
    export XDG_SESSION_ID="1"
    export DS_NOCTALIA_RUNNING_OVERRIDE="1"
    export NO_COLOR="1"
    export MOCK_LOGIN_SERVICE="greetd"
    cat > "$SANDBOX/os-release" <<'EOF'
ID=cachyos
ID_LIKE=arch
PRETTY_NAME="CachyOS Linux (sandbox)"
EOF
    export DS_OS_RELEASE_FILE="$SANDBOX/os-release"
    export DS_NOCTALIA_RUNNING_OVERRIDE="1"

    # Sanity: never allow real systemctl/hyprctl/noctalia to be invoked in tests
    local _guard_cmd
    for _guard_cmd in systemctl hyprctl noctalia notify-send pgrep loginctl id xrandr swaymsg kscreen-doctor wlr-randr busctl gdbus sudo pkexec; do
        case "$(command -v "$_guard_cmd")" in
            "$SANDBOX/mockbin/"*) ;;
            *) echo "FATAL: $_guard_cmd does not resolve to mock ($SANDBOX/mockbin)" >&2; exit 99 ;;
        esac
    done
    case "$HOME" in
        /tmp/*|/var/tmp/*|"${TMPDIR:-/tmp}"/*) ;;
        *) echo "FATAL: sandbox HOME is outside temp dirs: $HOME" >&2; exit 99 ;;
    esac

    BUNDLE="$ROOT/dist/screencli"
    SRC_CLI="$ROOT/bin/screencli"
    COMPAT_BUNDLE="$ROOT/dist/display-switch"
    COMPAT_SRC_CLI="$ROOT/bin/display-switch"
    FIXTURES="$ROOT/tests/fixtures"
    export BUNDLE SRC_CLI COMPAT_BUNDLE COMPAT_SRC_CLI FIXTURES

    # Standalone executable for `wait_until ... mon-active eDP-1` (usable inside bash -c / fresh shells)
    cat > "$SANDBOX/mon-active" <<'EOF'
#!/usr/bin/env bash
python3 - "$MOCK_STATE/hypr.json" "$1" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    st = json.load(f)
for m in st["monitors"]:
    if m["name"] == sys.argv[2]:
        sys.exit(0 if (m.get("connected", True) and not m.get("disabled", False)) else 1)
sys.exit(1)
PY
EOF
    chmod +x "$SANDBOX/mon-active"

    # Initial monitor state: dual mode, eDP-1 enabled at scale 1.5, HDMI-A-1 active at scale 1
    cat > "$MOCK_STATE/hypr.json" <<'EOF'
{
  "monitors": [
    {"name": "eDP-1", "connected": true, "disabled": false, "width": 1920, "height": 1080, "scale": 1.5, "x": 0, "y": 0},
    {"name": "HDMI-A-1", "connected": true, "disabled": false, "width": 1920, "height": 1080, "scale": 1.0, "x": 1280, "y": 0}
  ],
  "fail_outputs": [],
  "pending": []
}
EOF
    : > "$MOCK_STATE/hyprctl_calls.log"
    : > "$MOCK_STATE/hyprctl_eval.log"
    : > "$MOCK_STATE/hyprctl_keyword.log"
    : > "$MOCK_STATE/notifications.log"
    : > "$MOCK_STATE/systemctl.log"
    : > "$MOCK_STATE/active" 2>/dev/null || true
    rm -f "$MOCK_STATE/active"
    : > "$MOCK_STATE/systemd/active"
    : > "$MOCK_STATE/systemd/enabled"
}

ds_run() {
    "$BUNDLE" "$@"
}

ds_src_run() {
    bash "$SRC_CLI" "$@"
}

# --- Monitor state helpers (direct mock state file inspection, independent of code under test) ---
_mon_py() {
    python3 - "$MOCK_STATE/hypr.json" "$@" <<'PY'
import json, sys
path = sys.argv[1]
mode = sys.argv[2]
with open(path) as f:
    st = json.load(f)

def find(name):
    for m in st["monitors"]:
        if m["name"] == name:
            return m
    return None

if mode == "active":
    m = find(sys.argv[3])
    sys.exit(0 if (m and m.get("connected", True) and not m.get("disabled", False)) else 1)
elif mode == "present":
    m = find(sys.argv[3])
    sys.exit(0 if (m and m.get("connected", True)) else 1)
elif mode == "set_lap_disabled":
    m = find("eDP-1")
    m["disabled"] = (sys.argv[3] == "1")
elif mode == "set_tv_disabled":
    m = find("HDMI-A-1")
    m["disabled"] = (sys.argv[3] == "1")
elif mode == "set_tv_connected":
    m = find("HDMI-A-1")
    m["connected"] = (sys.argv[3] == "1")
    if not m["connected"]:
        m["disabled"] = False
elif mode == "set_lap_connected":
    m = find("eDP-1")
    m["connected"] = (sys.argv[3] == "1")
elif mode == "add_monitor":
    name, conn, dis = sys.argv[3], sys.argv[4] == "1", sys.argv[5] == "1"
    if not find(name):
        st["monitors"].append({"name": name, "connected": conn, "disabled": dis, "width": 1920, "height": 1080, "scale": 1.0, "x": 0, "y": 0})
elif mode == "fail_output":
    if sys.argv[3] not in st.get("fail_outputs", []):
        st.setdefault("fail_outputs", []).append(sys.argv[3])
elif mode == "scale":
    m = find("eDP-1")
    print(m.get("scale"))
elif mode == "last_scale_of":
    pass

with open(path, "w") as f:
    json.dump(st, f, indent=2)
PY
}

set_lap_disabled() { _mon_py set_lap_disabled "$1"; }
set_tv_disabled() { _mon_py set_tv_disabled "$1"; }
set_tv_connected() { _mon_py set_tv_connected "$1"; }
set_lap_connected() { _mon_py set_lap_connected "$1"; }
add_monitor() { _mon_py add_monitor "$@"; }
set_fail_output() { _mon_py fail_output "$1"; }
lap_scale() { _mon_py scale; }

change_eval_count() {
    local c
    c="$(grep -c 'hl.monitor({' "$MOCK_STATE/hyprctl_eval.log" 2>/dev/null || true)"
    printf '%s' "${c:-0}"
}

eval_order_of() {
    # Prints 1-based occurrence order of first matching fixed pattern in hyprctl_eval.log, or 0 if absent
    local n
    n="$(grep -n -F -- "$1" "$MOCK_STATE/hyprctl_eval.log" 2>/dev/null | head -n 1 | cut -d: -f1 || true)"
    printf '%s' "${n:-0}"
}

notify_count() {
    wc -l < "$MOCK_STATE/notifications.log" | tr -d ' '
}

mock_unit_active() {
    local u="$1"
    grep -qx -- "$u" "$MOCK_STATE/systemd/active" 2>/dev/null
}

mock_unit_enabled() {
    local u="$1"
    grep -qx -- "$u" "$MOCK_STATE/systemd/enabled" 2>/dev/null
}

# --- Fixtures / seeds ---

seed_legacy_setup() {
    mkdir -p "$HOME/.local/bin" "$XDG_CONFIG_HOME/systemd/user"
    cp "$FIXTURES/display-mode-toggle" "$HOME/.local/bin/display-mode-toggle"
    cp "$FIXTURES/tv-display-fallback" "$HOME/.local/bin/tv-display-fallback"
    chmod 0755 "$HOME/.local/bin/display-mode-toggle" "$HOME/.local/bin/tv-display-fallback"
    cp "$FIXTURES/tv-display-fallback.service" "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service"
    chmod 0644 "$XDG_CONFIG_HOME/systemd/user/tv-display-fallback.service"
    systemctl --user enable --now tv-display-fallback.service >/dev/null 2>&1
}

seed_noctalia_config() {
    mkdir -p "$XDG_CONFIG_HOME/noctalia" "$XDG_STATE_HOME/noctalia"
    cat > "$XDG_CONFIG_HOME/noctalia/config.toml" <<'EOF'
[accessibility]
ui_scale = 1.00

[bar.default]
center = [ "workspaces", "active_window" ]
start = [ "launcher", "clock", "display_mode" ]
thickness = 35

[shell.launcher]
layout = "simple"
compact = true

[widget.keyboard_light]
type = "custom_button"
glyph = "keyboard"
label = ""

[widget.keyboard_light.actions]
left = "exec sudo -n /usr/local/bin/kbd-backlight-toggle"

[widget.display_mode]
type = "custom_button"
glyph = "device-tv"
label = "TV"
tooltip = "Toggle TV-only / dual-display mode"

[widget.display_mode.actions]
left = "exec bash -lc '$HOME/.local/bin/display-mode-toggle'"
EOF
    cat > "$XDG_STATE_HOME/noctalia/settings.toml" <<'EOF'
config_version = 20

[bar.default]
scale = 0.8500000052154064
thickness = 13

[theme]
mode = "dark"
EOF
    chmod 0600 "$XDG_STATE_HOME/noctalia/settings.toml"
}

seed_noctalia_without_button() {
    seed_noctalia_config
    python3 - "$XDG_CONFIG_HOME/noctalia/config.toml" <<'PY'
import sys
p = sys.argv[1]
s = open(p).read()
s = s.replace('start = [ "launcher", "clock", "display_mode" ]', 'start = [ "launcher", "clock" ]')
idx = s.index('[widget.display_mode]')
s = s[:idx].rstrip() + '\n'
open(p, 'w').write(s)
PY
}

# --- TOML value reader for assertions ---
toml_val() {
    python3 - "$1" "$2" <<'PY'
import json, sys, tomllib
with open(sys.argv[1], "rb") as f:
    d = tomllib.load(f)
cur = d
for part in sys.argv[2].split("."):
    if not isinstance(cur, dict) or part not in cur:
        print("<MISSING>")
        sys.exit(0)
    cur = cur[part]
if isinstance(cur, str):
    print(cur)
elif isinstance(cur, bool):
    print("true" if cur else "false")
elif isinstance(cur, (dict, list)):
    print(json.dumps(cur, separators=(",", ":"), sort_keys=True))
else:
    print(cur)
PY
}

spawn_tracked_script() {
    # Spawns a real background bash process with argv[1] = $1 (a path inside sandbox).
    # Records its PID in known_pids and sandbox_pids so mocks only see it and cleanup kills it.
    local script_path="$1"
    bash "$script_path" >/dev/null 2>&1 &
    local pid=$!
    printf '%s\n' "$pid" >> "$MOCK_STATE/known_pids"
    printf '%s\n' "$pid" >> "$SANDBOX/sandbox_pids"
    printf '%s' "$pid"
}

cleanup_sandbox_processes() {
    if [[ -n "${SANDBOX:-}" ]]; then
        SANDBOX="$SANDBOX" python3 - <<'PYCLEAN' 2>/dev/null || true
import os, signal, glob, time
sb = os.environ["SANDBOX"].encode()
me = os.getpid()
anc = set()
p = me
while p and p > 1 and p not in anc:
    anc.add(p)
    try:
        p = int(open(f"/proc/{p}/stat").read().split(")")[1].split()[1])
    except Exception:
        break
targets = set()
if os.path.exists(sb.decode() + "/sandbox_pids"):
    for line in open(sb.decode() + "/sandbox_pids"):
        line = line.strip()
        if line.isdigit():
            targets.add(int(line))
for pf in glob.glob(os.path.join(sb.decode(), "home", ".local", "state", "screencli", "*.pid")) + glob.glob(os.path.join(sb.decode(), "home", ".local", "state", "display-switch", "*.pid")):
    try:
        pid = int(open(pf).read().strip())
        targets.add(pid)
    except Exception:
        pass
for d in os.listdir("/proc"):
    if not d.isdigit():
        continue
    pid = int(d)
    if pid in anc or pid == 1:
        continue
    try:
        cmd = open(f"/proc/{pid}/cmdline", "rb").read()
    except Exception:
        continue
    if sb in cmd and (b"screencli" in cmd or b"display-switch" in cmd):
        targets.add(pid)
for sig in (signal.SIGTERM, signal.SIGKILL):
    for pid in sorted(targets):
        try:
            os.kill(pid, sig)
        except Exception:
            pass
    time.sleep(0.05)
PYCLEAN
    fi
    return 0
}

# --- Assertions ---

_fail() {
    printf 'ASSERTION FAILED: %s\n' "$*" >&2
    exit 1
}

assert_eq() {
    local exp="$1" act="$2" msg="${3:-}"
    [[ "$exp" == "$act" ]] || _fail "${msg:+$msg — }expected '$exp', got '$act'"
}

assert_ne() {
    local a="$1" b="$2" msg="${3:-}"
    [[ "$a" != "$b" ]] || _fail "${msg:+$msg — }expected values to differ, both '$a'"
}

assert_rc() {
    local exp="$1" act="$2" msg="${3:-}"
    [[ "$act" == "$exp" ]] || _fail "${msg:+$msg — }expected exit code $exp, got $act"
}

run_capture() {
    # Runs command, stores rc in $LAST_RC, stdout in $LAST_STDOUT, stderr in $LAST_STDERR
    "$@" > "$SANDBOX/last.stdout" 2> "$SANDBOX/last.stderr"
    LAST_RC=$?
    LAST_STDOUT="$(cat "$SANDBOX/last.stdout")"
    LAST_STDERR="$(cat "$SANDBOX/last.stderr")"
    return 0
}

assert_success() {
    run_capture "$@"
    if [[ $LAST_RC -ne 0 ]]; then
        printf 'Command failed (%s): %s\n--- stdout ---\n%s\n--- stderr ---\n%s\n' "$LAST_RC" "$*" "$LAST_STDOUT" "$LAST_STDERR" >&2
        exit 1
    fi
}

assert_failure() {
    run_capture "$@"
    if [[ $LAST_RC -eq 0 ]]; then
        printf 'Expected command to fail but it succeeded: %s\n--- stdout ---\n%s\n--- stderr ---\n%s\n' "$*" "$LAST_STDOUT" "$LAST_STDERR" >&2
        exit 1
    fi
}

assert_active() { _mon_py active "$1" || _fail "expected monitor $1 to be ACTIVE, but it is not"; }
assert_not_active() { if _mon_py active "$1"; then _fail "expected monitor $1 NOT to be active, but it is active"; fi; }
assert_present_all() { _mon_py present "$1" || _fail "expected monitor $1 to be present in monitors all (connected)"; }
assert_not_present_all() { if _mon_py present "$1"; then _fail "expected monitor $1 to be physically absent, but it is present"; fi; }

assert_file_exists() { [[ -f "$1" ]] || _fail "expected regular file to exist: $1"; }
assert_exec_exists() { [[ -x "$1" ]] || _fail "expected executable file: $1"; }
assert_no_path() { [[ ! -e "$1" && ! -L "$1" ]] || _fail "expected path NOT to exist: $1"; }
assert_symlink() { [[ -L "$1" ]] || _fail "expected symlink: $1"; }
assert_no_symlink() { [[ ! -L "$1" ]] || _fail "expected no symlink at: $1"; }

assert_contains() {
    grep -Fq -- "$2" "$1" 2>/dev/null || _fail "expected file $1 to contain '$2' (content: $(cat "$1" 2>/dev/null | head -c 1000))"
}

assert_not_contains() {
    if grep -Fq -- "$2" "$1" 2>/dev/null; then
        _fail "expected file $1 NOT to contain '$2'"
    fi
}

assert_unit_active() { mock_unit_active "$1" || _fail "expected systemd mock unit active: $1"; }
assert_unit_inactive() { if mock_unit_active "$1"; then _fail "expected systemd mock unit inactive: $1"; fi; }
assert_unit_enabled() { mock_unit_enabled "$1" || _fail "expected systemd mock unit enabled: $1"; }
assert_unit_disabled() { if mock_unit_enabled "$1"; then _fail "expected systemd mock unit disabled: $1"; fi; }

fast_config() {
    # Write fast timing config for daemon tests (override via extra KEY=VAL args)
    local cfg_dir="$XDG_CONFIG_HOME/screencli"
    mkdir -p "$cfg_dir"
    {
        printf 'TV_OUTPUT="HDMI-A-1"\nLAPTOP_OUTPUT="eDP-1"\nLAPTOP_SCALE=1.5\n'
        printf 'POLL_INTERVAL=0.05\nMISS_THRESHOLD=3\nVERIFY_TIMEOUT=0.5\nNOTIFY=true\n'
        local kv
        for kv in "$@"; do printf '%s\n' "$kv"; done
    } > "$cfg_dir/config"
}
