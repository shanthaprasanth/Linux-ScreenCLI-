# Existing Working Behaviour and How Display Switch Preserves It

This document records the exact setup that was working on the target machine **before** Display Switch was installed, its observed quirks, and how the new project preserves (and hardens) it.

Exact copies of the original scripts and unit are kept read-only as test fixtures in `tests/fixtures/` and used in migration/restore tests.

---

## 1. Original components on the machine

### 1.1 `~/.local/bin/display-mode-toggle`

```bash
#!/usr/bin/env bash
set -euo pipefail

monitors=$(hyprctl monitors -j)

if ! jq -e 'any(.[]; .name == "HDMI-A-1")' <<< "$monitors" >/dev/null; then
notify-send "Display Mode" "Sony TV is not connected or active."
exit 1
fi

if jq -e 'any(.[]; .name == "eDP-1")' <<< "$monitors" >/dev/null; then
hyprctl eval 'hl.monitor({ output = "eDP-1", disabled = true })'
notify-send "TV Mode" "Sony TV only."
else
hyprctl eval 'hl.monitor({ output = "eDP-1", disabled = false, mode = "preferred", position = "auto", scale = 1.5 })'
notify-send "Dual Mode" "Both displays ON."
fi
```

Observed contract of this script:
1. Read `hyprctl monitors -j` (active outputs).
2. Require `HDMI-A-1` in that list. If absent → notify `"Display Mode" / "Sony TV is not connected or active."` and exit `1` without changing any output.
3. If `eDP-1` (laptop screen) is currently active → disable `eDP-1` (`hl.monitor({ output = "eDP-1", disabled = true })`) and notify `"TV Mode" / "Sony TV only."` (**TV-only**).
4. Otherwise (laptop screen off, i.e. TV-only) → enable `eDP-1` with `mode = "preferred", position = "auto", scale = 1.5` and notify `"Dual Mode" / "Both displays ON."` (**dual-display**).

So the legacy toggle is specifically **TV-only ↔ Dual**, keyed on whether `eDP-1` is active — not a cycle through laptop-only mode. Display Switch `toggle` keeps exactly this state machine and these notification strings.

### 1.2 `~/.local/bin/tv-display-fallback`

```bash
#!/usr/bin/env bash
set -u

fallback_done=0
missing_count=0

while true; do
    if ! monitors="$(hyprctl monitors 2>/dev/null)"; then
        sleep 2
        continue
    fi

    if grep -q '^Monitor HDMI-A-1 ' <<< "$monitors"; then
        missing_count=0
        fallback_done=0
    else
        missing_count=$((missing_count + 1))
        if (( missing_count >= 3 && fallback_done == 0 )); then
            if hyprctl eval 'hl.monitor({ output = "eDP-1", disabled = false, mode = "preferred", position = "auto", scale = 1.5 })' >/dev/null 2>&1; then
                notify-send "Display fallback" "Sony TV disconnected. Laptop screen restored."
                fallback_done=1
            fi
        fi
    fi

    sleep 2
done
```

Observed contract:
* Every 2 seconds, inspect `hyprctl monitors` (text output of active monitors).
* If `Monitor HDMI-A-1 ` is present → reset `missing_count=0` and `fallback_done=0` (re-arm).
* If absent → increment `missing_count`. Once `missing_count >= 3` (≈ 6 seconds) and `fallback_done == 0`, run `hl.monitor({ output = "eDP-1", disabled = false, mode = "preferred", position = "auto", scale = 1.5 })`; if `hyprctl eval` exits `0`, send notification `"Display fallback" / "Sony TV disconnected. Laptop screen restored."` and set `fallback_done=1` so it fires **only once per disconnect episode**.

### 1.3 `~/.config/systemd/user/tv-display-fallback.service`

```ini
[Unit]
Description=Restore laptop display when Sony TV disconnects

[Service]
ExecStart=%h/.local/bin/tv-display-fallback
Restart=always
RestartSec=2

[Install]
WantedBy=default.target
```

At the time of inspection:
* `tv-display-fallback.service` was **active (running)** and **enabled**, running PID 11783 (`bash /home/shan/.local/bin/tv-display-fallback`).
* `display-switch.service` did not exist.
* Login manager: **greetd** (Wayland session). Desktop: **Hyprland 0.57.2** with Lua configuration.
* Monitor layout (original `dual` mode):
  * `eDP-1`: `1920x1080@60.008` (preferred), `scale = 1.5`, position `0x0`, active. Logical width = 1280.
  * `HDMI-A-1` (Sony TV, EDID mode `1360x768@60.015` active, `1920x1080@60.02` available): `1360x768@60.015`, `scale = 1`, position `1280x0`, active.
* Noctalia shell `v5.8.0` running, with custom widget `display_mode` on bar `default` start:
  * `type = "custom_button"`, `glyph = "device-tv"`, `label = "TV"`, `tooltip` set by user
  * `actions.left = "exec bash -lc '$HOME/.local/bin/display-mode-toggle'"`

---

## 2. Legacy quirks we discovered (and why hardening matters)

These are real behaviours of the legacy scripts on Hyprland 0.57, not hypothetical ones:

1. **`hyprctl eval` exit code / `"ok"` output is not proof the monitor rule was applied.**
   On Hyprland 0.57 with Lua config, `hyprctl eval 'hl.monitor(...)'` prints `ok` even when a rule is ignored. Conversely, `hyprctl keyword monitor ...` prints `unknown request` (with exit code `0`) in this session.
   * Consequence in legacy `tv-display-fallback`: `if hyprctl eval ... >/dev/null 2>&1` sees exit code `0` and sets `fallback_done=1` **without verifying that `eDP-1` actually became active**. If the laptop failed to turn on, fallback would latch and never retry until HDMI reconnected.
   * Fix in Display Switch: every mode switch and fallback polls `hyprctl monitors -j` until the target output reaches the expected active/disabled state (up to `VERIFY_TIMEOUT` seconds). Fallback only notifies success and latches after the laptop is confirmed active (and uses `ds_ensure_laptop_on` retry logic).

2. **`hyprctl monitors` lists active outputs, not physically connected outputs.**
   * In legacy `display-mode-toggle`, checking `HDMI-A-1` in `monitors -j` meant that if HDMI was connected but the TV output had been disabled (e.g. via `hyprctl` or a laptop-only command), `toggle` refused with "Sony TV is not connected or active."
   * In legacy `tv-display-fallback`, disabling `HDMI-A-1` in software while the cable remained plugged in would be interpreted as "TV disconnected" after ~6 s, forcing the laptop display back on and fighting the user's explicit mode choice.
   * Fix in Display Switch:
     * The **daemon** polls `hyprctl monitors all -j` (**physical connection**), so `display-switch laptop` (software-disables the TV output) is never fought by the daemon. Unplugging the HDMI cable removes `HDMI-A-1` from `monitors all -j`, which still triggers fallback. (Verified by dedicated tests and documented for manual unplug verification.)
     * **`toggle`/`tv`/`dual`** check physical connection via `monitors all -j` and explicitly re-enable a connected-but-disabled TV before deciding whether it's available. When the cable is genuinely unplugged, they still refuse and leave the laptop untouched.

3. **No convergence verification before disabling the laptop.**
   Legacy toggle disables `eDP-1` immediately after seeing `HDMI-A-1` in `monitors -j`. If HDMI drops between the check and the disable, or `hl.monitor` fails to apply, you can end up on TV-only intent with a dark laptop.
   * Fix: `tv`/`toggle` confirm TV active → disable laptop → re-check TV active → restore laptop immediately if TV disappeared or failed to stay active. Laptop is never left off if TV is absent.

4. **Concurrent legacy and new fallback daemons would duplicate restores.**
   Running both `tv-display-fallback.service` and `display-switch.service` would run two independent watchers.
   * Fix: install migrates (stops, disables, backs up and removes unit + `.wants` symlink) `tv-display-fallback.service` and terminates its stray processes; `start` also stops legacy service if found running; the daemon additionally holds an `flock` lock so a second `display-switch daemon` exits immediately.

5. **Stale `HYPRLAND_INSTANCE_SIGNATURE` in systemd user services after Hyprland restarts.**
   Hyprland 0.57 rejects an empty or stale `HYPRLAND_INSTANCE_SIGNATURE`.
   * Fix: `ds_hyprctl` first tries `hyprctl` normally, and on failure searches `$XDG_RUNTIME_DIR/hypr/*/.socket.sock` (sorted newest directory mtime first) and retries with the live instance signature. Exported for subsequent calls in the process.

---

## 3. Mapping: legacy → Display Switch

| Legacy element | Display Switch equivalent | Compatibility notes |
| --- | --- | --- |
| `~/.local/bin/display-mode-toggle` | `display-switch toggle` | Same TV-only ↔ Dual state machine on `eDP-1` active; same notification titles/bodies (`Display Mode` / `Sony TV is not connected or active.`, `TV Mode` / `Sony TV only.`, `Dual Mode` / `Both displays ON.`); same defaults (`HDMI-A-1`, `eDP-1`, scale `1.5`, `"Sony TV"`). Adds convergence polling, mid-switch restore, and works even when TV output was software-disabled but physically connected. |
| `~/.local/bin/tv-display-fallback` loop | `display-switch daemon` (via `display-switch.service`) | Same default timing (`POLL_INTERVAL=2`, `MISS_THRESHOLD=3`, ~6 s), same once-per-episode latch and re-arm on TV reconnect, same default `scale = 1.5` restore rule and `"Display fallback"` / `"Sony TV disconnected. Laptop screen restored."` notification. Hardened with physical-connection JSON checks, IPC-failure skip, verified laptop activation, `flock` singleton, live config reload, and stale-HIS recovery. |
| `~/.config/systemd/user/tv-display-fallback.service` | `~/.config/systemd/user/display-switch.service` | Same `[Service]` supervision (`Type=simple`, `Restart=always`, `RestartSec=2`, `WantedBy=default.target`), `ExecStart="<abs path>" daemon`. |
| Noctalia `widget.display_mode.actions.left` = `exec bash -lc '$HOME/.local/bin/display-mode-toggle'` | `actions.left = "exec /home/shan/.local/bin/display-switch toggle"` | Uses absolute path (no nested `bash -lc` needed). Preserves user's `glyph`, `label`, `tooltip`, and bar position. On uninstall, restored to exact original action string. |

---

## 4. What install/uninstall preserve on disk

* `~/.local/bin/display-mode-toggle` and `~/.local/bin/tv-display-fallback` are **never edited, moved, or deleted** by `install` or `uninstall`.
* On first `install`, before modifying anything, Display Switch saves:
  * A copy of the legacy unit file (and records whether it existed, whether it was active/enabled, and whether migration happened) in `~/.local/state/display-switch/restore/`.
  * A copy of any pre-existing user config `~/.config/display-switch/config`.
  * A copy of any non-managed completion files at target paths (restored on uninstall if the current files are still ours).
  * A pre-install Noctalia manifest with original vs applied values.
  * Plus a timestamped backup directory under `~/.local/state/display-switch/backups/<timestamp>.XXXXXX/` for every install and every uninstall run.
* `uninstall` (by default) stops/disables/removes `display-switch.service`, restores legacy `tv-display-fallback.service` (backed up, `daemon-reload`, `enable --now`) if it had been migrated by install and its unit file existed beforehand, restores your pre-install config (or removes the default config we created), reverts only our unchanged Noctalia edits (restoring the original `actions.left` string on this machine), and prints the retained backup paths. Use `--no-restore-legacy` to skip legacy service restoration.

See [`TESTING.md`](TESTING.md) and [`COMPATIBILITY.md`](COMPATIBILITY.md) for how migration and byte-identical restoration are verified in automated tests, on real hardware, and what remains untested.
