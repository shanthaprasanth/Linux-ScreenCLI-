# shellcheck shell=bash
# lib/core.sh — shared constants, paths, logging, notifications, config parsing, helpers.
# This file is sourced by bin/screencli or embedded by build.sh. Functions only at top level.

DS_VERSION="2.1.0"

# ---------------------------------------------------------------------------
# Paths (computed dynamically so tests / callers can override XDG_* per call)
# ---------------------------------------------------------------------------

ds_bin_dir() {
    printf '%s' "${SCREENCLI_BIN_DIR:-${DISPLAY_SWITCH_BIN_DIR:-${XDG_BIN_HOME:-$HOME/.local/bin}}}"
}

ds_bin_path() {
    printf '%s/screencli' "$(ds_bin_dir)"
}

ds_compat_bin_path() {
    printf '%s/display-switch' "$(ds_bin_dir)"
}

ds_config_dir() {
    printf '%s/screencli' "${XDG_CONFIG_HOME:-$HOME/.config}"
}

ds_legacy_config_dir() {
    printf '%s/display-switch' "${XDG_CONFIG_HOME:-$HOME/.config}"
}

ds_legacy_config_path() {
    printf '%s/config' "$(ds_legacy_config_dir)"
}

ds_config_path() {
    if [[ -n "${SCREENCLI_CONFIG:-}" ]]; then
        printf '%s' "$SCREENCLI_CONFIG"
    elif [[ -n "${DISPLAY_SWITCH_CONFIG:-}" ]]; then
        printf '%s' "$DISPLAY_SWITCH_CONFIG"
    else
        printf '%s/config' "$(ds_config_dir)"
    fi
}

ds_config_read_path() {
    # Prefer explicit env override, then ~/.config/screencli/config,
    # then fall back to reading legacy ~/.config/display-switch/config without modifying it.
    local primary
    primary="$(ds_config_path)"
    if [[ -n "${SCREENCLI_CONFIG:-}" || -n "${DISPLAY_SWITCH_CONFIG:-}" ]]; then
        printf '%s' "$primary"
        return 0
    fi
    if [[ -f "$primary" ]]; then
        printf '%s' "$primary"
        return 0
    fi
    local legacy
    legacy="$(ds_legacy_config_path)"
    if [[ -f "$legacy" ]]; then
        printf '%s' "$legacy"
        return 0
    fi
    printf '%s' "$primary"
}

ds_state_dir() {
    printf '%s/screencli' "${XDG_STATE_HOME:-$HOME/.local/state}"
}

ds_legacy_state_dir() {
    printf '%s/display-switch' "${XDG_STATE_HOME:-$HOME/.local/state}"
}

ds_backups_dir() {
    printf '%s/backups' "$(ds_state_dir)"
}

ds_log_file() {
    if [[ -n "${SCREENCLI_LOG_FILE:-}" ]]; then
        printf '%s' "$SCREENCLI_LOG_FILE"
    elif [[ -n "${DISPLAY_SWITCH_LOG_FILE:-}" ]]; then
        printf '%s' "$DISPLAY_SWITCH_LOG_FILE"
    else
        printf '%s/screencli.log' "$(ds_state_dir)"
    fi
}

ds_install_state_path() {
    printf '%s/install.state' "$(ds_state_dir)"
}

ds_systemd_user_dir() {
    printf '%s/systemd/user' "${XDG_CONFIG_HOME:-$HOME/.config}"
}

ds_service_name() {
    printf 'screencli.service'
}

ds_service_path() {
    printf '%s/%s' "$(ds_systemd_user_dir)" "$(ds_service_name)"
}

ds_prev_service_name() {
    printf 'display-switch.service'
}

ds_prev_service_path() {
    printf '%s/%s' "$(ds_systemd_user_dir)" "$(ds_prev_service_name)"
}

ds_legacy_service_name() {
    printf 'tv-display-fallback.service'
}

ds_legacy_service_path() {
    printf '%s/%s' "$(ds_systemd_user_dir)" "$(ds_legacy_service_name)"
}

ds_legacy_toggle_path() {
    printf '%s/display-mode-toggle' "$(ds_bin_dir)"
}

ds_legacy_fallback_path() {
    printf '%s/tv-display-fallback' "$(ds_bin_dir)"
}

# ---------------------------------------------------------------------------
# Output, logging, notifications
# ---------------------------------------------------------------------------

ds_color_init() {
    if [[ -t 2 && -z "${NO_COLOR:-}" && "${TERM:-dumb}" != "dumb" ]]; then
        DS_C_RED=$'\033[31m'
        DS_C_YEL=$'\033[33m'
        DS_C_GRN=$'\033[32m'
        DS_C_RST=$'\033[0m'
    else
        DS_C_RED="" DS_C_YEL="" DS_C_GRN="" DS_C_RST=""
    fi
}

ds_log() {
    local level="$1"
    shift
    local logf dir sz
    logf="$(ds_log_file)"
    dir="$(dirname -- "$logf")"
    mkdir -p -- "$dir" 2>/dev/null || return 0
    if [[ -f "$logf" ]]; then
        sz="$(wc -c < "$logf" 2>/dev/null || printf '0')"
        sz="${sz//[^0-9]/}"
        if (( ${sz:-0} > 262144 )); then
            mv -f -- "$logf" "${logf}.1" 2>/dev/null || true
        fi
    fi
    printf '%s [%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$level" "$*" >> "$logf" 2>/dev/null || true
    return 0
}

ds_out() {
    printf '%s\n' "$*"
}

ds_info() {
    ds_color_init
    printf '%sinfo:%s %s\n' "${DS_C_GRN}" "${DS_C_RST}" "$*" >&2
    ds_log INFO "$*"
    return 0
}

ds_warn() {
    ds_color_init
    printf '%swarning:%s %s\n' "${DS_C_YEL}" "${DS_C_RST}" "$*" >&2
    ds_log WARN "$*"
    return 0
}

ds_error() {
    ds_color_init
    printf '%serror:%s %s\n' "${DS_C_RED}" "${DS_C_RST}" "$*" >&2
    ds_log ERROR "$*"
    return 0
}

ds_debug() {
    if [[ "${DS_DEBUG:-0}" == "1" ]]; then
        printf 'debug: %s\n' "$*" >&2
    fi
    ds_log DEBUG "$*"
    return 0
}

ds_log_throttled() {
    # ds_log_throttled <key> <seconds> <level> <message...>
    local key="$1" window="$2" level="$3"
    shift 3
    local base now last_file last=0
    base="${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}"
    if [[ ! -d "$base" || ! -w "$base" ]]; then
        base="$(ds_state_dir)"
    fi
    base="$base/screencli-throttle"
    mkdir -p -- "$base" 2>/dev/null || true
    chmod 700 "$base" 2>/dev/null || true
    now="$(date +%s)"
    last_file="$base/${key//[^A-Za-z0-9_.-]/_}"
    if [[ -f "$last_file" ]]; then
        last="$(cat "$last_file" 2>/dev/null || printf '0')"
        last="${last//[^0-9]/}"
    fi
    if (( now - ${last:-0} >= window )); then
        printf '%s\n' "$now" > "$last_file" 2>/dev/null || true
        case "$level" in
            ERROR) ds_error "$*" ;;
            WARN)  ds_warn "$*" ;;
            *)     ds_info "$*" ;;
        esac
    fi
    return 0
}

ds_notify() {
    # ds_notify <title> <body> — always returns 0 (notifications never break display logic)
    local title="$1" body="$2"
    if [[ "${NOTIFY:-true}" != "true" ]]; then
        return 0
    fi
    if ! command -v notify-send >/dev/null 2>&1; then
        ds_debug "notify-send not found; notification skipped: $title: $body"
        return 0
    fi
    local -a bus_env=()
    if [[ -z "${DBUS_SESSION_BUS_ADDRESS:-}" ]]; then
        local xrd="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
        if [[ -S "$xrd/bus" ]]; then
            bus_env=("DBUS_SESSION_BUS_ADDRESS=unix:path=$xrd/bus")
        fi
    fi
    if ! env ${bus_env[@]+"${bus_env[@]}"} notify-send --app-name="ScreenCLI" "$title" "$body" >/dev/null 2>&1; then
        ds_debug "notify-send failed for '$title'"
    fi
    return 0
}

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------

ds_trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"
    s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

ds_is_root() {
    [[ "$(id -u 2>/dev/null || printf '0')" == "0" ]]
}

ds_require_non_root() {
    local action="${1:-this command}"
    if ds_is_root; then
        ds_error "Do not run 'screencli $action' with sudo or as root."
        ds_error "ScreenCLI uses per-user Hyprland IPC and systemd user services."
        ds_error "Run it as your normal desktop user instead."
        return 1
    fi
    return 0
}

ds_shell_quote() {
    # POSIX sh-safe single-quote escaping
    local s="$1"
    s="${s//\'/\'\\\'\'}"
    printf "'%s'" "$s"
}

ds_toml_quote() {
    # Quote a simple printable string as a TOML basic string (escapes \ and ")
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '"%s"' "$s"
}

ds_atomic_write() {
    # ds_atomic_write <dest> <mode>  (reads content from stdin)
    local dest="$1" mode="$2" dir tmp
    dir="$(dirname -- "$dest")"
    if ! mkdir -p -- "$dir"; then
        ds_error "Cannot create directory: $dir"
        return 1
    fi
    tmp="$(mktemp "$dir/.ds-tmp.XXXXXX")" || {
        ds_error "Cannot create temporary file in $dir"
        return 1
    }
    if ! cat > "$tmp"; then
        rm -f -- "$tmp"
        ds_error "Failed writing temporary file for $dest"
        return 1
    fi
    chmod "$mode" "$tmp" 2>/dev/null || true
    if ! mv -f -- "$tmp" "$dest"; then
        rm -f -- "$tmp"
        ds_error "Failed to atomically replace $dest"
        return 1
    fi
    return 0
}

ds_new_backup_dir() {
    local base
    base="$(ds_backups_dir)"
    mkdir -p -- "$base" 2>/dev/null || return 1
    mktemp -d "$base/$(date '+%Y%m%d-%H%M%S').XXXXXX"
}

ds_copy_backup() {
    # ds_copy_backup <src> <dest> — preserves mode/timestamps; returns 0 if src missing (nothing to do)
    local src="$1" dest="$2"
    [[ -e "$src" || -L "$src" ]] || return 0
    mkdir -p -- "$(dirname -- "$dest")" || return 1
    if ! cp -p -- "$src" "$dest" 2>/dev/null; then
        cp -R --preserve=mode,timestamps -- "$src" "$dest" 2>/dev/null || cp -R -- "$src" "$dest" || return 1
    fi
    return 0
}

# ---------------------------------------------------------------------------
# TOML string-array helpers (widget lists in bar start/end)
# Uses simple items separated by newlines; bar widget names match [A-Za-z0-9_-]+.
# ---------------------------------------------------------------------------

ds_toml_array_items() {
    # Parse a TOML array literal like [ "a", 'b' ] into one item per line.
    # Handles single/double quotes, commas inside quotes, escaped quotes in double quotes.
    local s
    s="$(ds_trim "$1")"
    if [[ "$s" == '['* ]]; then s="${s#'['}"; fi
    if [[ "$s" == *']' ]]; then s="${s%']'}"; fi

    local i=0 n=${#s} ch cur="" in_q="" esc=0 item
    for (( i = 0; i < n; i++ )); do
        ch="${s:i:1}"
        if (( esc == 1 )); then
            cur+="$ch"
            esc=0
            continue
        fi
        if [[ -n "$in_q" ]]; then
            if [[ "$in_q" == '"' && "$ch" == '\' ]]; then
                esc=1
                continue
            elif [[ "$ch" == "$in_q" ]]; then
                in_q=""
                continue
            else
                cur+="$ch"
            fi
            continue
        fi
        case "$ch" in
            '"'|"'")
                in_q="$ch"
                ;;
            ',')
                item="$(ds_trim "$cur")"
                if [[ -n "$item" ]]; then
                    printf '%s\n' "$item"
                fi
                cur=""
                ;;
            *)
                cur+="$ch"
                ;;
        esac
    done
    item="$(ds_trim "$cur")"
    if [[ -n "$item" ]]; then
        printf '%s\n' "$item"
    fi
    return 0
}

ds_toml_array_format() {
    # Format newline-separated items as a TOML array literal
    local -a arr=()
    local line out="" first=1
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="$(ds_trim "$line")"
        [[ -n "$line" ]] || continue
        arr+=("$line")
    done
    if (( ${#arr[@]} == 0 )); then
        printf '[]'
        return 0
    fi
    for line in "${arr[@]}"; do
        if (( first == 1 )); then
            first=0
        else
            out+=", "
        fi
        out+="$(ds_toml_quote "$line")"
    done
    printf '[ %s ]' "$out"
    return 0
}

ds_toml_array_add_item() {
    # ds_toml_array_add_item <array_toml> <item> — appends item if not already present
    local toml="$1" wanted="$2"
    local -a cur=()
    local line found=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "$line" ]] || continue
        cur+=("$line")
        if [[ "$line" == "$wanted" ]]; then
            found=1
        fi
    done < <(ds_toml_array_items "$toml")
    if (( found == 0 )); then
        cur+=("$wanted")
    fi
    local joined="" sep=""
    for line in ${cur[@]+"${cur[@]}"}; do
        joined+="$sep$line"
        sep=$'\n'
    done
    ds_toml_array_format <<< "$joined"
    return 0
}

ds_toml_array_remove_item() {
    # ds_toml_array_remove_item <array_toml> <item> — removes all occurrences of item
    local toml="$1" unwanted="$2"
    local line joined="" sep=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ -n "$line" ]] || continue
        if [[ "$line" != "$unwanted" ]]; then
            joined+="$sep$line"
            sep=$'\n'
        fi
    done < <(ds_toml_array_items "$toml")
    ds_toml_array_format <<< "$joined"
    return 0
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

ds_config_defaults() {
    # shellcheck disable=SC2034
    DS_BACKEND="auto"
    TV_OUTPUT="HDMI-A-1"
    TV_NAME="Sony TV"
    TV_SCALE="auto"
    TV_MODE="preferred"
    TV_POSITION="auto"
    LAPTOP_OUTPUT="eDP-1"
    LAPTOP_MODE="preferred"
    LAPTOP_POSITION="auto"
    LAPTOP_SCALE="1.5"
    POLL_INTERVAL="2"
    MISS_THRESHOLD="3"
    VERIFY_TIMEOUT="4"
    NOTIFY="true"
    NOCTALIA_INTEGRATION="auto"
    NOCTALIA_WIDGET="display_mode"
    NOCTALIA_BAR="default"
    NOCTALIA_POSITION="start"
}

ds_config_keys() {
    printf '%s\n' DS_BACKEND TV_OUTPUT TV_NAME TV_SCALE TV_MODE TV_POSITION \
        LAPTOP_OUTPUT LAPTOP_MODE LAPTOP_POSITION LAPTOP_SCALE \
        POLL_INTERVAL MISS_THRESHOLD VERIFY_TIMEOUT NOTIFY \
        NOCTALIA_INTEGRATION NOCTALIA_WIDGET NOCTALIA_BAR NOCTALIA_POSITION
}

ds_config_assign() {
    local key="$1" val="$2"
    case "$key" in
        DS_BACKEND|TV_OUTPUT|TV_NAME|TV_SCALE|TV_MODE|TV_POSITION|LAPTOP_OUTPUT|LAPTOP_MODE|LAPTOP_POSITION|LAPTOP_SCALE|POLL_INTERVAL|MISS_THRESHOLD|VERIFY_TIMEOUT|NOTIFY|NOCTALIA_INTEGRATION|NOCTALIA_WIDGET|NOCTALIA_BAR|NOCTALIA_POSITION)
            printf -v "$key" '%s' "$val"
            ;;
        *)
            return 1
            ;;
    esac
}

ds_parse_config_value() {
    # Sets DS_PARSED_VALUE on success; returns 1 on malformed quoting.
    local raw
    raw="$(ds_trim "$1")"
    DS_PARSED_VALUE=""
    if [[ -z "$raw" ]]; then
        return 1
    fi
    if [[ "$raw" == \"* ]]; then
        if [[ "$raw" =~ ^\"([^\"]*)\"[[:space:]]*(#.*)?$ ]]; then
            DS_PARSED_VALUE="${BASH_REMATCH[1]}"
            return 0
        fi
        return 1
    elif [[ "$raw" == \'* ]]; then
        if [[ "$raw" =~ ^\'([^\']*)\'[[:space:]]*(#.*)?$ ]]; then
            DS_PARSED_VALUE="${BASH_REMATCH[1]}"
            return 0
        fi
        return 1
    else
        local unq="${raw%%#*}"
        unq="$(ds_trim "$unq")"
        [[ -n "$unq" ]] || return 1
        DS_PARSED_VALUE="$unq"
        return 0
    fi
}

ds_parse_config_file() {
    local cfg="$1"
    local line key val lineno=0 known
    while IFS= read -r line || [[ -n "$line" ]]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"
        line="$(ds_trim "$line")"
        [[ -z "$line" || "$line" == \#* ]] && continue
        if [[ ! "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.+)$ ]]; then
            ds_error "Invalid config syntax in $cfg at line $lineno (expected KEY=VALUE)."
            return 1
        fi
        key="${BASH_REMATCH[1]}"
        if ! ds_parse_config_value "${BASH_REMATCH[2]}"; then
            ds_error "Invalid value for '$key' in $cfg at line $lineno (unquoted empty or unterminated quote)."
            return 1
        fi
        val="$DS_PARSED_VALUE"
        known=0
        if grep -qx -- "$key" <<< "$(ds_config_keys)"; then
            known=1
        fi
        if (( known == 1 )); then
            ds_config_assign "$key" "$val"
        else
            ds_warn "Ignoring unknown config key '$key' in $cfg (line $lineno)."
        fi
    done < "$cfg"
    return 0
}

ds_is_posnum() {
    # positive decimal number (digits with optional fractional part), strictly > 0
    local v="$1"
    [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || return 1
    [[ -n "${v//[^1-9]/}" ]]
}

ds_is_valid_scale() {
    local sv="$1"
    [[ "$sv" == "auto" ]] && return 0
    ds_is_posnum "$sv" || return 1
    # integer part must be <= 8
    local ip="${sv%%.*}"
    (( 10#$ip >= 1 && 10#$ip <= 8 ))
}

ds_validate_config() {
    local k
    case "${DS_BACKEND:-auto}" in
        auto|hyprland|gnome|mutter|kde|kscreen|x11|xrandr|sway|wlr|wlr-randr|wlroots) ;;
        *) ds_error "Invalid DS_BACKEND '$DS_BACKEND' (use auto, hyprland, gnome, kde, x11, sway or wlr)."; return 1 ;;
    esac
    if [[ "$TV_OUTPUT" != "auto" && ! "$TV_OUTPUT" =~ ^[A-Za-z0-9._-]+$ ]]; then
        ds_error "Invalid TV_OUTPUT '$TV_OUTPUT' (use output name like HDMI-A-1, or 'auto')."
        return 1
    fi
    if [[ ! "$LAPTOP_OUTPUT" =~ ^[A-Za-z0-9._-]+$ ]]; then
        ds_error "Invalid LAPTOP_OUTPUT '$LAPTOP_OUTPUT' (use connector name like eDP-1)."
        return 1
    fi
    if [[ "$TV_OUTPUT" == "$LAPTOP_OUTPUT" ]]; then
        ds_error "TV_OUTPUT and LAPTOP_OUTPUT must be different (both are '$TV_OUTPUT')."
        return 1
    fi
    if [[ -z "$TV_NAME" || ${#TV_NAME} -gt 80 || "$TV_NAME" == -* || "$TV_NAME" == *$'\n'* || "$TV_NAME" == *$'\r'* ]]; then
        ds_error "Invalid TV_NAME (must be 1-80 printable characters, not starting with '-')."
        return 1
    fi
    for k in TV_SCALE LAPTOP_SCALE; do
        local sv="${!k}"
        if ! ds_is_valid_scale "$sv"; then
            ds_error "Invalid $k '$sv' (use 'auto' or a positive scale up to 8, e.g. 1.5)."
            return 1
        fi
    done
    for k in TV_MODE LAPTOP_MODE; do
        local mv="${!k}"
        if [[ ! "$mv" =~ ^[A-Za-z0-9@._-]+$ ]]; then
            ds_error "Invalid $k '$mv' (use 'preferred' or a mode like 1920x1080@60)."
            return 1
        fi
    done
    for k in TV_POSITION LAPTOP_POSITION; do
        local pv="${!k}"
        if [[ ! "$pv" =~ ^[A-Za-z0-9x,_+-]+$ ]]; then
            ds_error "Invalid $k '$pv' (use 'auto' or position like 0x0)."
            return 1
        fi
    done
    if ! ds_is_posnum "$POLL_INTERVAL"; then
        ds_error "Invalid POLL_INTERVAL '$POLL_INTERVAL' (must be a positive number of seconds, e.g. 2)."
        return 1
    fi
    if [[ ! "$MISS_THRESHOLD" =~ ^[0-9]+$ ]] || (( 10#$MISS_THRESHOLD < 1 )); then
        ds_error "Invalid MISS_THRESHOLD '$MISS_THRESHOLD' (must be an integer >= 1)."
        return 1
    fi
    if ! ds_is_posnum "$VERIFY_TIMEOUT"; then
        ds_error "Invalid VERIFY_TIMEOUT '$VERIFY_TIMEOUT' (must be a positive number of seconds, e.g. 4)."
        return 1
    fi
    case "$NOTIFY" in
        true|false) ;;
        *) ds_error "Invalid NOTIFY '$NOTIFY' (use true or false)."; return 1 ;;
    esac
    case "$NOCTALIA_INTEGRATION" in
        auto|yes|no) ;;
        *) ds_error "Invalid NOCTALIA_INTEGRATION '$NOCTALIA_INTEGRATION' (use auto, yes or no)."; return 1 ;;
    esac
    if [[ ! "$NOCTALIA_WIDGET" =~ ^[A-Za-z0-9_-]+$ ]]; then
        ds_error "Invalid NOCTALIA_WIDGET '$NOCTALIA_WIDGET' (letters, digits, '_' and '-' only)."
        return 1
    fi
    if [[ ! "$NOCTALIA_BAR" =~ ^[A-Za-z0-9_-]+$ ]]; then
        ds_error "Invalid NOCTALIA_BAR '$NOCTALIA_BAR' (letters, digits, '_' and '-' only)."
        return 1
    fi
    case "$NOCTALIA_POSITION" in
        start|end) ;;
        *) ds_error "Invalid NOCTALIA_POSITION '$NOCTALIA_POSITION' (use start or end)."; return 1 ;;
    esac
    return 0
}

ds_load_config() {
    local _ds_env_backend="${DS_BACKEND:-}"
    ds_config_defaults
    local cfg
    cfg="$(ds_config_read_path)"
    if [[ -f "$cfg" ]]; then
        if ! ds_parse_config_file "$cfg"; then
            return 1
        fi
    fi
    # Environment overrides (DS_* prefix) — applied after file, before validation
    local pair envk key
    for pair in \
        DS_TV_OUTPUT:TV_OUTPUT \
        DS_LAPTOP_OUTPUT:LAPTOP_OUTPUT \
        DS_TV_NAME:TV_NAME \
        DS_LAPTOP_SCALE:LAPTOP_SCALE \
        DS_TV_SCALE:TV_SCALE \
        DS_POLL_INTERVAL:POLL_INTERVAL \
        DS_MISS_THRESHOLD:MISS_THRESHOLD \
        DS_VERIFY_TIMEOUT:VERIFY_TIMEOUT \
        DS_NOTIFY:NOTIFY \
        DS_NOCTALIA_INTEGRATION:NOCTALIA_INTEGRATION \
        DS_NOCTALIA_WIDGET:NOCTALIA_WIDGET \
        DS_NOCTALIA_BAR:NOCTALIA_BAR \
        DS_NOCTALIA_POSITION:NOCTALIA_POSITION; do
        envk="${pair%%:*}"
        key="${pair#*:}"
        if [[ -n "${!envk:-}" ]]; then
            ds_config_assign "$key" "${!envk}"
        fi
    done
    if [[ -n "$_ds_env_backend" ]]; then
        DS_BACKEND="$_ds_env_backend"
    fi
    ds_validate_config
}

ds_config_render() {
    # Render canonical config file content from current variable values
    cat <<EOF
# ScreenCLI configuration
# Format: KEY=VALUE (plain, "double" or 'single' quotes; no shell expansion).
# Edit with your preferred editor, then run: screencli status

# Display control backend: auto (detect session/compositor), hyprland, gnome, kde,
# x11 (XRandR), sway, or wlr (wlr-randr). Environment override: DS_BACKEND.
DS_BACKEND=$DS_BACKEND

# Monitor connector names (list with: screencli list)
# TV_OUTPUT may also be "auto" to use the first connected non-laptop output.
# LAPTOP_OUTPUT may be "auto" (or a missing name) to fall back to the detected internal panel.
TV_OUTPUT=$TV_OUTPUT
LAPTOP_OUTPUT=$LAPTOP_OUTPUT

# Display name used in notifications (brand/name shown to user).
TV_NAME=$(ds_toml_quote "$TV_NAME")

# Mode, position and scale used when enabling each output.
TV_MODE=$TV_MODE
TV_POSITION=$TV_POSITION
TV_SCALE=$TV_SCALE
LAPTOP_MODE=$LAPTOP_MODE
LAPTOP_POSITION=$LAPTOP_POSITION
LAPTOP_SCALE=$LAPTOP_SCALE

# Automatic fallback monitor timing:
# poll every POLL_INTERVAL seconds; after MISS_THRESHOLD consecutive polls with
# the TV physically absent (~ POLL_INTERVAL * MISS_THRESHOLD seconds), restore
# the laptop display once per disconnection.
POLL_INTERVAL=$POLL_INTERVAL
MISS_THRESHOLD=$MISS_THRESHOLD
VERIFY_TIMEOUT=$VERIFY_TIMEOUT

# Desktop notifications (true/false). Failure to send a notification never
# interrupts display switching or fallback.
NOTIFY=$NOTIFY

# Optional Noctalia 5+ custom button integration:
# NOCTALIA_INTEGRATION: auto (enable if Noctalia CLI or ~/.config/noctalia exists),
#                       yes (force enable), no (never touch Noctalia).
NOCTALIA_INTEGRATION=$NOCTALIA_INTEGRATION
NOCTALIA_WIDGET=$NOCTALIA_WIDGET
NOCTALIA_BAR=$NOCTALIA_BAR
NOCTALIA_POSITION=$NOCTALIA_POSITION
EOF
}

ds_save_config() {
    ds_config_render | ds_atomic_write "$(ds_config_path)" 0644
}
