# shellcheck shell=bash
# lib/distro.sh — distro family detection (/etc/os-release, never sourced) and package guidance.
# Guidance only: never executes a package manager, never uses sudo/root itself.

ds_os_release_path() {
    printf '%s' "${DS_OS_RELEASE_FILE:-/etc/os-release}"
}

ds_os_release_get() {
    # Strict KEY=VALUE reader (no source/eval). Prints unquoted value for $1 or empty.
    local want="$1" f line k raw
    f="$(ds_os_release_path)"
    [[ -r "$f" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        line="$(ds_trim "$line")"
        [[ -z "$line" || "$line" == \#* ]] && continue
        [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)= ]] || continue
        k="${BASH_REMATCH[1]}"
        if [[ "$k" == "$want" ]]; then
            raw="${line#*=}"
            if ds_parse_config_value "$raw"; then
                printf '%s' "$DS_PARSED_VALUE"
            else
                printf '%s' "$raw"
            fi
            return 0
        fi
    done < "$f"
    return 1
}

ds_distro_id() {
    local id
    id="$(ds_os_release_get ID 2>/dev/null || true)"
    printf '%s' "${id:-unknown}"
}

ds_distro_pretty_name() {
    local p
    p="$(ds_os_release_get PRETTY_NAME 2>/dev/null || true)"
    if [[ -z "$p" ]]; then
        p="$(ds_distro_id)"
    fi
    printf '%s' "$p"
}

ds_distro_family() {
    # Prints arch | fedora | debian | suse | unknown
    local id like hay
    id="$(ds_os_release_get ID 2>/dev/null || true)"
    like="$(ds_os_release_get ID_LIKE 2>/dev/null || true)"
    hay=" ${id,,} ${like,,} "
    case "$hay" in
        *" arch "*|*" archlinux "*) printf 'arch'; return 0 ;;
        *" debian "*|*" ubuntu "*) printf 'debian'; return 0 ;;
        *" fedora "*|*" rhel "*|*" centos "*) printf 'fedora'; return 0 ;;
        *" suse "*|*" opensuse "*|*" sles "*) printf 'suse'; return 0 ;;
    esac
    case "${id,,}" in
        arch|cachyos|manjaro|endeavouros|artix|garuda) printf 'arch' ;;
        debian|ubuntu|linuxmint|pop|pop-os|raspbian|kali|elementary|zorin) printf 'debian' ;;
        fedora|rhel|centos|rocky|almalinux|nobara|ultramarine) printf 'fedora' ;;
        opensuse*|sles|sled|suse|tumbleweed|leap) printf 'suse' ;;
        *) printf 'unknown' ;;
    esac
}

ds_pkg_manager_for_family() {
    case "$1" in
        arch) printf 'pacman' ;;
        fedora) printf 'dnf' ;;
        debian) printf 'apt' ;;
        suse) printf 'zypper' ;;
        *) printf '' ;;
    esac
}

ds_pkg_for_tool() {
    # ds_pkg_for_tool <tool> <family> -> prints primary distro package name
    local tool="$1" fam="$2"
    case "$tool:$fam" in
        jq:*) printf 'jq' ;;
        python3:arch) printf 'python' ;;
        python3:*) printf 'python3' ;;
        flock:fedora) printf 'util-linux-core' ;;
        flock:*) printf 'util-linux' ;;
        notify-send:debian) printf 'libnotify-bin' ;;
        notify-send:*) printf 'libnotify' ;;
        hyprctl:*) printf 'hyprland' ;;
        swaymsg:*) printf 'sway' ;;
        wlr-randr:*) printf 'wlr-randr' ;;
        xrandr:arch) printf 'xorg-xrandr' ;;
        xrandr:debian) printf 'x11-xserver-utils' ;;
        xrandr:*) printf 'xrandr' ;;
        kscreen-doctor:arch) printf 'libkscreen' ;;
        kscreen-doctor:fedora) printf 'libkscreen' ;;
        kscreen-doctor:debian) printf 'libkf6screen-bin (or libkf5screen-bin on Debian 12/Ubuntu 24.04)' ;;
        kscreen-doctor:suse) printf 'kscreen (or libkf6screen8)' ;;
        gdbus:arch) printf 'glib2' ;;
        gdbus:debian) printf 'libglib2.0-bin' ;;
        gdbus:*) printf 'glib2' ;;
        busctl:*) printf 'systemd (or elogind/busctl provider on non-systemd)' ;;
        loginctl:*) printf 'systemd (or elogind on non-systemd distros)' ;;
        *) printf '%s' "$tool" ;;
    esac
}

ds_required_tools_for_backend() {
    local bk="$1"
    printf 'jq python3 flock'
    case "$bk" in
        hyprland) printf ' hyprctl' ;;
        gnome) printf ' gdbus' ;;
        kde) printf ' kscreen-doctor' ;;
        x11) printf ' xrandr' ;;
        sway) printf ' swaymsg' ;;
        wlr) printf ' wlr-randr' ;;
    esac
}

ds_pkg_install_hint() {
    # Prints human-run install command for packages on given family (text only, never executed).
    local fam="$1"
    shift
    local pkgs=() p out=""
    for p in "$@"; do
        # Strip parenthesized alternatives for the primary command line
        p="${p%% (*}"
        pkgs+=("$p")
    done
    case "$fam" in
        arch) printf 'sudo pacman -S --needed'; for p in "${pkgs[@]}"; do printf ' %s' "$p"; done; printf '\n' ;;
        fedora) printf 'sudo dnf install'; for p in "${pkgs[@]}"; do printf ' %s' "$p"; done; printf '\n' ;;
        debian) printf 'sudo apt install'; for p in "${pkgs[@]}"; do printf ' %s' "$p"; done; printf '\n' ;;
        suse) printf 'sudo zypper install'; for p in "${pkgs[@]}"; do printf ' %s' "$p"; done; printf '\n' ;;
        *) printf '# Unknown distro family: install these packages with your package manager: %s\n' "${pkgs[*]}" ;;
    esac
}

ds_backend_cli_missing_for() {
    # Prints missing backend CLI commands for backend $1 (space separated).
    local bk="$1" miss=""
    case "$bk" in
        hyprland) command -v hyprctl >/dev/null 2>&1 || miss="hyprctl" ;;
        gnome)
            if ! command -v gdbus >/dev/null 2>&1 && ! command -v busctl >/dev/null 2>&1; then
                miss="gdbus"
            fi
            ;;
        kde) command -v kscreen-doctor >/dev/null 2>&1 || miss="kscreen-doctor" ;;
        x11) command -v xrandr >/dev/null 2>&1 || miss="xrandr" ;;
        sway) command -v swaymsg >/dev/null 2>&1 || miss="swaymsg" ;;
        wlr) command -v wlr-randr >/dev/null 2>&1 || miss="wlr-randr" ;;
    esac
    printf '%s' "$miss"
}

ds_print_dep_guidance() {
    # Prints human-run install command for packages on given family (text only, never executed).
    local fam pretty
    fam="$(ds_distro_family)"
    pretty="$(ds_distro_pretty_name)"
    local tools=("jq" "python3" "flock")
    local bk
    bk="$(ds_backend_name 2>/dev/null || printf 'auto')"
    case "$bk" in
        hyprland) tools+=("hyprctl") ;;
        gnome) tools+=("gdbus") ;;
        kde) tools+=("kscreen-doctor") ;;
        x11) tools+=("xrandr") ;;
        sway) tools+=("swaymsg") ;;
        wlr) tools+=("wlr-randr") ;;
    esac
    local pkgs=() pkgs_csv t pkg seen=" "
    for t in "${tools[@]}"; do
        [[ "$seen" == *" $t "* ]] && continue
        seen+="$t "
        pkg="$(ds_pkg_for_tool "$t" "$fam")"
        pkgs_csv+="${pkgs_csv:+, }$pkg"
        [[ "$pkg" == *"("* ]] && continue
        pkgs+=("$pkg")
    done
    ds_out "Distro guidance: $pretty (family: $fam, package manager: $(ds_pkg_manager_for_family "$fam"))"
    ds_out "Install required packages with your system package manager (run manually, outside screencli):"
    ds_pkg_install_hint "$fam" "${pkgs[@]}"
    ds_out "Notes:"
    ds_out "  - kscreen-doctor comes from libkscreen (Arch/Fedora), libkf6screen-bin or libkf5screen-bin (Debian/Ubuntu), kscreen/libkf6screen8 (openSUSE)."
    ds_out "  - For GNOME: gdbus (glib2 / libglib2.0-bin) or busctl (systemd). On non-systemd systems busctl/loginctl come from elogind or libelogind; gdbus works with any D-Bus session bus."
    ds_out "  - systemd is OPTIONAL: on non-systemd systems ScreenCLI uses XDG autostart (~/.config/autostart) + PID-file daemon management."
    ds_out "  - notify-send (libnotify / libnotify-bin) is optional for desktop notifications."
}

ds_cmd_deps() {
    local json=0
    while (( $# > 0 )); do
        case "$1" in
            --json) json=1; shift ;;
            -h|--help) ds_out "Usage: screencli deps [--json]"; return 0 ;;
            *) ds_error "Unknown option for deps: $1"; return 2 ;;
        esac
    done
    local fam pretty pm bk stype svc
    fam="$(ds_distro_family)"
    pretty="$(ds_distro_pretty_name)"
    pm="$(ds_pkg_manager_for_family "$fam")"
    ds_load_config >/dev/null 2>&1 || ds_config_defaults
    bk="$(ds_backend_name 2>/dev/null || printf 'unknown')"
    stype="$(ds_session_type)"
    svc="$(ds_login_manager_family)"
    if (( json == 1 )); then
        local pkgs_json
        local -a pkgs_lines=()
        local t
        for t in $(ds_required_tools_for_backend "$bk"); do
            pkgs_lines+=("$(ds_pkg_for_tool "$t" "$fam")")
        done
        pkgs_json="$(printf '%s\n' "${pkgs_lines[@]}" | jq -R . | jq -s .)"
        jq -n \
            --arg distro_id "$(ds_distro_id)" \
            --arg pretty "$pretty" \
            --arg family "$fam" \
            --arg pm "$pm" \
            --arg backend "$bk" \
            --arg session_type "$stype" \
            --arg login_manager "$svc" \
            --arg service_manager "$(ds_service_manager)" \
            --argjson packages "$pkgs_json" \
            '{distro_id:$distro_id, pretty_name:$pretty, family:$family, package_manager:$pm, backend:$backend, session_type:$session_type, login_manager:$login_manager, service_manager:$service_manager, packages:$packages}'
        return 0
    fi
    ds_print_dep_guidance
    return 0
}
