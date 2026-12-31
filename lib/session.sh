# shellcheck shell=bash
# lib/session.sh — session type (Wayland/X11), desktop family and login-manager detection.
# Login-manager independent: never assumes GDM/SDDM/LightDM/greetd/LXDM/Ly, never touches DM files.

ds_session_type() {
    # Prints wayland | x11 | unknown.
    # Never treats Xwayland's DISPLAY alone as proof of an X11 session.
    local st="${XDG_SESSION_TYPE:-}"
    case "$st" in
        wayland) printf 'wayland'; return 0 ;;
        x11)
            # Trust explicit session-manager type unless a live Wayland compositor socket is set
            # together with a Wayland desktop name (paranoid guard for odd nested setups).
            if [[ -n "${WAYLAND_DISPLAY:-}" && "${XDG_CURRENT_DESKTOP:-}" == *Hyprland* && -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" ]]; then
                printf 'wayland'
            else
                printf 'x11'
            fi
            return 0
            ;;
        tty) printf 'unknown'; return 0 ;;
    esac
    if [[ -n "${HYPRLAND_INSTANCE_SIGNATURE:-}" || -n "${SWAYSOCK:-}" ]]; then
        printf 'wayland'; return 0
    fi
    if [[ -n "${WAYLAND_DISPLAY:-}" ]]; then
        printf 'wayland'; return 0
    fi
    if [[ -n "${DISPLAY:-}" ]]; then
        printf 'x11'; return 0
    fi
    if command -v loginctl >/dev/null 2>&1; then
        local info lt
        info="$(ds_loginctl_show_session 2>/dev/null || true)"
        lt="$(sed -n 's/^Type=//p' <<< "$info" | head -n 1)"
        case "$lt" in
            wayland|x11) printf '%s' "$lt"; return 0 ;;
        esac
    fi
    printf 'unknown'
    return 0
}

ds_loginctl_show_session() {
    command -v loginctl >/dev/null 2>&1 || return 1
    local sid="${XDG_SESSION_ID:-}"
    if [[ -z "$sid" ]]; then
        sid="$(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1; exit}' || true)"
    fi
    [[ -n "$sid" ]] || return 1
    loginctl show-session "$sid" -p Service -p Type -p Desktop -p Class 2>/dev/null
    return 0
}

ds_session_login_service() {
    # Raw logind Service= value (e.g. gdm, gdm-password, sddm, lightdm, greetd, lxdm, ly).
    local info svc
    info="$(ds_loginctl_show_session 2>/dev/null || true)"
    svc="$(sed -n 's/^Service=//p' <<< "$info" | head -n 1)"
    printf '%s' "$svc"
}

ds_login_manager_family() {
    # Normalizes logind Service= into a display-manager family (or "none"/"unknown").
    local svc="${1:-}"
    if [[ -z "$svc" ]]; then
        svc="$(ds_session_login_service)"
    fi
    local sl="${svc,,}"
    case "$sl" in
        gdm|gdm-password|gdm-launch-environment|gdm-autologin) printf 'gdm' ;;
        sddm|sddm-greeter|sddm-helper) printf 'sddm' ;;
        lightdm|lightdm-greeter) printf 'lightdm' ;;
        greetd) printf 'greetd' ;;
        lxdm) printf 'lxdm' ;;
        ly) printf 'ly' ;;
        ""|unknown|-) printf 'unknown' ;;
        *) printf '%s' "$sl" ;;
    esac
}

ds_session_desktop_family() {
    # Coarse desktop/compositor family from XDG_CURRENT_DESKTOP / XDG_SESSION_DESKTOP.
    local desk="${XDG_CURRENT_DESKTOP:-${XDG_SESSION_DESKTOP:-}}"
    local dl="${desk,,}"
    case "$dl" in
        *hyprland*) printf 'hyprland' ;;
        *sway*) printf 'sway' ;;
        *gnome*) printf 'gnome' ;;
        *kde*|*plasma*) printf 'kde' ;;
        *xfce*) printf 'xfce' ;;
        *cinnamon*) printf 'cinnamon' ;;
        *mate*) printf 'mate' ;;
        *lxqt*) printf 'lxqt' ;;
        *lxde*) printf 'lxde' ;;
        *niri*) printf 'niri' ;;
        *wayfire*|*labwc*|*river*|*dwl*|*cosmic*|*bspwm*|*i3*) printf '%s' "${dl%%:*}" ;;
        "") printf 'unknown' ;;
        *) printf '%s' "${dl%%:*}" ;;
    esac
}
