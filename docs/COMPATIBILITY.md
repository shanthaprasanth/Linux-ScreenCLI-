# Compatibility Matrix (Honest Scope of Verification)

**Rule followed for this document:** each component is labeled with the strongest verification actually completed:

* **Tested on physical hardware** — executed on real hardware with live monitors/session.
* **Tested in VM** — executed inside a virtual machine with a live graphical session. *(None yet.)*
* **Automated mock tests passed** — verified by the isolated sandbox test suite (`tests/run-tests.sh` / `tests/v2-tests.sh`) using stateful mocks.
* **Untested** — not executed on real hardware, VM, or dedicated session mocks.

Display-manager support is **separate** from desktop-session / compositor backend support. ScreenCLI never modifies PAM, `/etc/greetd`, GDM, SDDM, LightDM, LXDM, or Ly configuration.

---

## 1. Verified physical hardware environment

| Component | Version / detail | Status |
| --- | --- | --- |
| OS | **CachyOS** (Arch Linux-based, rolling), kernel `7.4.0-6-cachyos` (`x86_64`) | **Tested on physical hardware** |
| Session / compositor | **Wayland** / **Hyprland 0.57.2** with Lua config (`hl.monitor(...)` via `hyprctl eval`) | **Tested on physical hardware** + Automated mock tests passed |
| Laptop panel | `eDP-1` — `1920x1080@60.008`, scale `1.5`, logical position `0x0` in dual mode | **Tested on physical hardware** |
| External display | Sony TV on `HDMI-A-1` — `1360x768@60.015`, scale `1`, position `1280x0` | **Tested on physical hardware** |
| Display / login manager | **greetd** (`Service=greetd`, Wayland session) | **Tested on physical hardware** (session host only) |
| Shell / bar | **Noctalia `v5.8.0`** (`widget.display_mode`) | **Tested on physical hardware** + Automated mock tests passed |
| Init / service manager | **systemd 263** user manager (`systemctl --user`) | **Tested on physical hardware** + Automated mock tests passed |
| Core tools | GNU Bash **5.3.20**, `jq` **1.8.2**, Python **3.14.10**, Fish **4.9.3** | **Tested on physical hardware** |

---

## 2. Display / login managers (session host only)

ScreenCLI runs entirely inside the logged-in user session after login. It queries `loginctl show-session -p Service` only for informational status reporting and never touches DM or PAM files.

| Display manager | Implementation | Status |
| --- | --- | --- |
| **greetd** | Recognized in `lib/session.sh` (`greetd`) | **Tested on physical hardware** (CachyOS + Hyprland) + Automated mock tests passed |
| **GDM** | Normalized in `lib/session.sh` (`gdm`, `gdm-password`, `gdm-launch-environment`, `gdm-autologin`) | Automated mock tests passed (detection only); **Untested** on physical hardware / VM |
| **SDDM** | Normalized in `lib/session.sh` (`sddm`, `sddm-greeter`, `sddm-helper`) | Automated mock tests passed (detection only); **Untested** on physical hardware / VM |
| **LightDM** | Normalized in `lib/session.sh` (`lightdm`, `lightdm-greeter`) | Automated mock tests passed (detection only); **Untested** on physical hardware / VM |
| **LXDM** | Normalized in `lib/session.sh` (`lxdm`) | Automated mock tests passed (detection only); **Untested** on physical hardware / VM |
| **Ly** | Normalized in `lib/session.sh` (`ly`) | Automated mock tests passed (detection only); **Untested** on physical hardware / VM |

---

## 3. Desktop environments and window managers (switching backends)

| Session / DE / WM | Backend (`DS_BACKEND`) | Required CLI | Status | Notes |
| --- | --- | --- | --- | --- |
| **Hyprland** (Lua config) | `hyprland` | `hyprctl` (`eval`) | **Tested on physical hardware** + Automated mock tests passed | Primary target; `hl.monitor(...)` with active-state verification |
| **Hyprland** (classic `.conf`) | `hyprland` | `hyprctl` (`keyword`) | Automated mock tests passed; **Untested** on physical hardware / VM | Automatic fallback when `eval` is unavailable |
| **GNOME** (Wayland) | `gnome` | `gdbus` or `busctl` (Mutter `org.gnome.Mutter.DisplayConfig`) | Automated mock tests passed; **Untested** on physical hardware / VM | Both `gdbus`-only and `busctl`-only paths mock-tested |
| **GNOME** (X11) | `gnome` (if Mutter D-Bus owned) else `x11` | `gdbus`/`busctl` or `xrandr` | Automated mock tests passed (fallback); **Untested** on physical hardware / VM | Falls back to XRandR when Mutter bus owner absent |
| **KDE Plasma** | `kde` | `kscreen-doctor` | Automated mock tests passed; **Untested** on physical hardware / VM | Batched `output.<name>.*` transactions |
| **XFCE** (X11) | `x11` | `xrandr` | Automated mock tests passed; **Untested** on physical hardware / VM | Tested via `XDG_CURRENT_DESKTOP=XFCE` + `DISPLAY=:0` mock |
| **Cinnamon** (X11) | `x11` (auto via session type) | `xrandr` | **Untested** (routed to `x11` backend; not specifically mock-tested) | Family recognized in `lib/session.sh` |
| **MATE** (X11) | `x11` (auto via session type) | `xrandr` | **Untested** (routed to `x11` backend; not specifically mock-tested) | Family recognized in `lib/session.sh` |
| **Sway** | `sway` | `swaymsg` | Automated mock tests passed; **Untested** on physical hardware / VM | Single batched `swaymsg -t command` |
| **Other wlroots compositors** (`labwc`, `wayfire`, `river`, `dwl`, etc.) | `wlr` | `wlr-randr` | Automated mock tests passed (simulated `labwc`); **Untested** on physical hardware / VM | Supports both `--json` and text fallback parsing |

---

## 4. Service managers and distributions

| Component | Status | Notes |
| --- | --- | --- |
| **systemd --user** | **Tested on physical hardware** + Automated mock tests passed | Default service unit `~/.config/systemd/user/screencli.service` |
| **Non-systemd** (XDG autostart + PID file + `flock`) | Automated mock tests passed; **Untested** on physical hardware / VM | Automatic fallback when `systemctl --user` is absent or unreachable |
| **CachyOS** (Arch family) | **Tested on physical hardware** + Automated mock tests passed | Primary dev machine |
| **Arch / Fedora / Debian / Ubuntu / openSUSE** (`deps` guidance) | Automated mock tests passed (distro detection & package hints); **Untested** on physical hardware / VM | `lib/distro.sh` parses `/etc/os-release` strictly without `source`/`eval` |
| **NixOS** | **Untested** | Not modeled in `lib/distro.sh` |

## 5. What still requires physical / VM testing

* Live physical HDMI unplug/re-plug timing (see [`TESTING.md` § M1–M9](TESTING.md)).
* Live VM or hardware verification of GNOME/Mutter, KDE/KScreen, X11/XRandR (XFCE, Cinnamon, MATE), Sway, and `wlr-randr` compositors.
* Live VM or hardware verification of GDM, SDDM, LightDM, LXDM, and Ly session hosts.
* Live non-systemd init (runit, OpenRC, elogind) session lifecycle.
