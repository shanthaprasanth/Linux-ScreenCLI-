# Testing Guide

This guide covers:
1. What is tested automatically (and how to run it).
2. What must be tested **physically** (HDMI unplug, TV handshake) — automated mocks cannot pull a real HDMI cable.
3. Exact requirements and procedures for testing on **other distros** and **other login/display managers** (GDM, SDDM, LightDM, greetd, TTY), with an explicit record of what is currently untested.

---

## 1. Automated tests (safe: never switch real displays unless explicitly requested)

Run all of these as your normal user (never `sudo`).

### 1.1 Syntax + ShellCheck (`make check`)

```bash
./build.sh
./scripts/lint.sh          # or: make check
```

Checks performed:
* `bash -n` on the bundle, `bin/display-switch`, `build.sh`, `install.sh`, `lib/*.sh`, `tests/*.sh`, `scripts/*.sh`, and Bash mocks.
* Python AST parse (no `__pycache__` written) on Python mocks.
* `fish --no-config -n completions/display-switch.fish` when `fish` is installed.
* `shellcheck -S warning` on the concatenated bundle (cross-module view so shared globals don't trigger false `SC2034`), `bin/display-switch`, `build.sh`, `install.sh`, `tests/run-tests.sh`, `tests/helpers.sh`, `scripts/lint.sh`, and Bash mocks.

ShellCheck lookup order: `$SHELLCHECK` env override → `shellcheck` in `PATH` → `uvx --from shellcheck-py shellcheck` (uses `uv`).

### 1.2 Full sandbox test suite (`make test`)

```bash
bash tests/run-tests.sh    # 86 tests across sections 1–9
bash tests/run-tests.sh "Noctalia"   # optional substring filter to run a subset
bash tests/run-tests.sh "v2 "        # run v2.0.0 multi-monitor/backend/non-systemd tests (section 9)
./dist/display-switch test --selftests-only   # 16 built-in isolated self-tests
```

Isolation design (important for safety):
* Each test runs in a subshell with its own `mktemp -d` sandbox as `HOME`, `XDG_CONFIG_HOME`, `XDG_STATE_HOME`, `XDG_DATA_HOME`, `XDG_RUNTIME_DIR`, and `MOCK_STATE`.
* `PATH` is set to `$SANDBOX/mockbin:$DS_TEST_SAFEBIN`, where `mockbin` contains mocks for `hyprctl`, `systemctl`, `noctalia`, `notify-send`, `id`, `systemd-analyze`, `loginctl`, and `pgrep`, and `safebin` contains **only ~65 symlinks to ordinary core utilities** (`bash`, `python3`, `jq`, `flock`, `sed`, `grep`, etc.).
* Real `hyprctl`, `systemctl`, `noctalia`, `notify-send`, `pgrep`, `loginctl`, `id` are **excluded** from `safebin` so removing a mock can never fall through to a real host daemon. `setup_sandbox` aborts with exit 99 if any of those resolves outside `mockbin`, or if `HOME` is outside `/tmp`/`$TMPDIR`.
* `pgrep` mock only sees PIDs listed in `$MOCK_STATE/known_pids` so tests can never kill real host processes.
* Cleanups trap EXIT, preserve failure status codes, kill spawned sandbox processes, and remove temporary dirs.

Coverage highlights (60 tests across 8 sections):
1. CLI help/version, unknown command/flag exit codes (`2`), rejecting extra arguments before touching monitors.
2. Config parser safety (`$(...)`, backticks, quotes, shell syntax never executed), Lua/shell injection strings in connector/mode/position/scale rejected with **zero** `hyprctl` calls, malformed lines, `DS_*` env overrides, `--config`/`DISPLAY_SWITCH_CONFIG`, install flag overrides, quoting/comment forms.
3. Stale `HYPRLAND_INSTANCE_SIGNATURE` recovery via real AF_UNIX socket inode discovery, unreachable Hyprland IPC causing **no** monitor calls, `lua` vs `keyword` backend fallback, `eval` returning `unknown request` with rc 0.
4. Legacy `toggle` TV-only↔Dual expressions and notification strings, TV-absent refusal, laptop-never-dark invariants, mid-switch TV unplug / TV disable recovery, `laptop` and `dual` ordering, `test --live --yes` exact geometry restore, plus a 60-iteration randomized mode fuzz loop asserting laptop-on whenever TV is off.
5. Daemon physical-connection tracking (`monitors all` so software-disabling TV does not trigger fallback), debounce + once-per-episode latch + re-arm on reconnect, compositor IPC failure ≠ TV absence, `flock` duplicate prevention + SIGTERM clean exit (code 0, lock released), live config reload surviving invalid intermediate config, `TV_OUTPUT=auto` matching external outputs.
6. Non-root enforcement on `install`/`uninstall` (mocked UID 0), idempotent install, legacy service migration (unit/symlink removal, `.wants` cleanup, `daemon-reload`, killing stray legacy processes via exact argv match without killing self/unrelated shells, preserving legacy scripts on disk), `start`/`stop`/`status`/`status --json`, byte-identical legacy unit and pre-install config restoration on uninstall, uninstall flags (`--no-restore-legacy`, `--keep-config`, `--purge` never deleting `backups/`), foreign binary at `~/.local/bin/display-switch` preserved, non-disruptive `test` default + `--live` requiring `--yes`.
7. Noctalia TOML editing (custom button, bar entry, preserve glyph/label/tooltip, preserve user `actions.left` on uninstall, no `.toml` backups in `~/.config/noctalia`, `settings.toml` override awareness, no-op formatting preservation when already matching, byte-identical rollback on `noctalia config validate` failure, `--no-noctalia` / `auto`-skip never touching files).
8. `bash -n`, Python syntax, Fish completion syntax (`fish -n` + completions emitting `toggle`/`tv`/`laptop`/`dual` candidates), Bash completion candidates, `build.sh` reproducibility of derived completions and `config/config.example`.

### 1.3 Built-in `display-switch test` modes

| Command | Side effects on real session |
| --- | --- |
| `display-switch test` | Runs 16 built-in isolated self-tests + **read-only** diagnostics (`systemctl is-active`, `hyprctl monitors`, Noctalia TOML read, dependency checks). Never switches displays. |
| `display-switch test --selftests-only` | Built-in self-tests only. |
| `display-switch test --repo-suite` | Also runs `tests/run-tests.sh` from the source checkout (guarded by `DS_IN_REPO_SUITE=1` against recursion). |
| `display-switch test --live --yes` | **Switches real displays** (`dual`, `tv`, `toggle`, `laptop` sequence). Captures pre-test active state and exact geometry (`mode`, `position`, `scale`) for both laptop and TV, and restores them on completion, failure, `SIGINT`, `SIGTERM`, or `EXIT`. Refuses to run unless both `--live` and `--yes` are passed. |

---

## 2. Manual physical tests (must be performed by a person at the machine)

Automated mocks cannot reproduce real HDMI hotplug detection, EDID re-read, link training, or compositor modeset behaviour on real hardware. Perform these steps on CachyOS/Hyprland (or any target machine under test) and record results honestly.

### Preparation

1. Connect the TV/monitor over HDMI (or USB-C/DP Alt Mode — note connector name may be `DP-1`, `HDMI-A-2`, etc.; check with `hyprctl monitors all -j | jq -r '.[].name'`).
2. Install Display Switch (`./install.sh`) and confirm:
   ```bash
   systemctl --user is-active display-switch.service     # expected: active
   systemctl --user is-enabled display-switch.service    # expected: enabled
   systemctl --user is-active tv-display-fallback.service # expected: inactive (or failed/not-found)
   pgrep -af 'tv-display-fallback' || echo "no legacy fallback process"
   display-switch status
   ```
3. Start a live log follower in a terminal on your laptop screen (so you can watch even while TV-only):
   ```bash
   journalctl --user -u display-switch.service -f
   ```
   Keep a second terminal (or TTY via `Ctrl+Alt+F2`) handy for emergency recovery (`display-switch laptop`). In Fish shell, run `fish -c 'journalctl --user -u display-switch.service -f'` if needed.

### Test M1 — Full unplug while in TV-only mode (core fallback requirement)

1. Run `display-switch tv`. Confirm laptop screen turns off and TV shows the desktop. Confirm `hyprctl monitors -j | jq -r '.[].name'` lists `HDMI-A-1` and not `eDP-1`.
2. **Physically unplug the HDMI cable** from the laptop/dock end.
3. Within ~`POLL_INTERVAL × MISS_THRESHOLD` seconds (default ~6 s, plus up to one poll cycle ≈ 6–8 s total):
   * Laptop screen **must turn back on**.
   * A notification `"Sony TV disconnected. Laptop screen restored."` (title `Display fallback`) should appear.
   * `hyprctl monitors -j | jq -r '.[].name'` lists `eDP-1` and not `HDMI-A-1`.
4. Without reconnecting HDMI, wait 15 more seconds. Verify fallback **does not keep re-firing** (laptop stays on once, no repeated notification spam; `journalctl` shows a single confirmed restore for that episode).
5. **Re-plug the HDMI cable.** Confirm TV is detected in `hyprctl monitors all -j`.

### Test M2 — Debounce on brief HDMI glitch / re-plug shorter than threshold

1. From TV-only mode (`display-switch tv` if TV was re-enabled, or run `display-switch dual` then `display-switch tv`), **unplug HDMI for about 2–3 seconds** (less than the ~4–6 s needed for 3 consecutive misses at default settings), then **plug it back in firmly**.
2. Expected: laptop screen does **not** turn on (or if it briefly started enabling, verify behaviour — the strict expectation with `MISS_THRESHOLD=3` and brief <2 s unplug is **no fallback trigger** and TV-only state preserved). Confirm via journal that no `Confirmed ... disconnection` line was logged.
3. Note: physical HDMI re-plug can sometimes cause an EDID/modeset hiccup > 4 s on some TVs. If the disconnect actually lasted ≥ 6 s of compositor-visible absence, fallback firing is *correct* behaviour — record the TV's actual disconnect duration from the journal timestamps.

### Test M3 — Unplug while in dual mode

1. Run `display-switch dual` and verify both screens are on.
2. Unplug HDMI cable.
3. Expected: TV disappears from active monitors; laptop stays on continuously without flickering/re-modesetting after fallback; after the debounce window, daemon confirms fallback once (`fallback_done` latch) without disrupting your session. Re-plug HDMI.

### Test M4 — Re-plug re-arms fallback for a second episode

1. After Test M1 (TV reconnected and visible in `hyprctl monitors all`), run `display-switch tv` again (TV-only).
2. Physically unplug HDMI a second time.
3. Expected: laptop is restored again ~6 s later (proves `fallback_done` re-armed on reconnect). Reconnect HDMI afterward.

### Test M5 — Software-disabled TV (`laptop` mode) must NOT trigger fallback

1. Run `display-switch laptop` while the HDMI cable stays **physically plugged in**.
2. Verify TV output is disabled (`eDP-1` active, `HDMI-A-1` not in `hyprctl monitors -j`, but still listed in `hyprctl monitors all -j`).
3. Wait **30 seconds** with `journalctl --user -u display-switch.service -f` visible.
4. Expected during the 30-second wait:
   * TV output (`HDMI-A-1`) **stays disabled** (daemon never turns the TV on behind your back, nor disables it again).
   * **No** fallback notification (`Sony TV disconnected. Laptop screen restored.`) appears and **no** `Confirmed ... disconnection` entry is logged in the journal, because physical HDMI is still connected.
5. With HDMI still plugged in and TV software-disabled, run `display-switch toggle` and verify it switches cleanly to TV-only (TV output re-enabled and active, `eDP-1` disabled). Then run `display-switch laptop` once more and confirm laptop-only holds.

### Test M6 — Toggle safety when TV is unplugged

1. Unplug HDMI cable. Confirm `hyprctl monitors all -j` does not list `HDMI-A-1`.
2. Run `display-switch toggle` and `display-switch tv`.
3. Expected: both exit with code `1`, print `"Sony TV is not connected..."` / error, send notification, and **never disable the laptop display**.
4. Run `display-switch dual`. Expected: exits `1` (TV absent) **with laptop confirmed on**. Reconnect HDMI.

### Test M7 — Daemon singleton and service lifecycle

1. Run `~/.local/bin/display-switch daemon` manually while the service is running; measure exit code (`echo $?`).
   * Expected: exits immediately with code `0` (lock already held), and `pgrep -af 'display-switch.*daemon'` still shows only **one** daemon process (from `systemctl --user`).
2. Run `display-switch stop` → service inactive (`systemctl --user is-active display-switch.service` prints `inactive`); run `display-switch start` → service active. Verify `pgrep -af 'tv-display-fallback'` shows **no** legacy process.
3. Run `display-switch test` → completes without changing which displays are on. Run `display-switch test --live` (without `--yes`) → refuses and changes nothing.

### Test M8 — Noctalia button on the real bar

1. After `./install.sh`, run `noctalia config validate` (expected: valid / exit 0) and check `~/.config/noctalia/config.toml` (and `~/.local/state/noctalia/settings.toml` if present).
2. Visually confirm the TV custom button is on the bar (in the configured `start`/`end` section), and **click it with the left mouse button**:
   * Click 1 (dual active): switches to TV-only (`eDP-1` off, `HDMI-A-1` on).
   * Click 2: switches back to dual (`eDP-1` on at scale 1.5, `HDMI-A-1` on).
3. Unplug HDMI and click the button: TV-only must not engage with laptop off.

### Test M9 — Uninstall and legacy restoration on real hardware

1. Before uninstalling, record baseline: `hyprctl monitors -j | jq -c '.[] | {name,width,height,x,y,scale}'` and save copies of `~/.config/noctalia/config.toml` and `~/.local/state/noctalia/settings.toml` to `/tmp` for comparison.
2. Run `~/.local/bin/display-switch uninstall`.
3. Verify:
   * `~/.local/bin/display-switch` removed; `~/.config/systemd/user/display-switch.service` removed; `systemctl --user is-active display-switch.service` → `inactive`/`failed`; `pgrep -af 'display-switch.*daemon'` → no daemon left.
   * Legacy `tv-display-fallback.service` restored (`systemctl --user is-active tv-display-fallback.service` → `active`, `is-enabled` → `enabled`) and legacy process running; `~/.local/bin/display-mode-toggle` and `~/.local/bin/tv-display-fallback` intact.
   * Original Noctalia `config.toml` matches the pre-install file (`cmp` / `sha256sum` identical when Noctalia itself didn't concurrently rewrite unrelated keys).
   * Backup directories still exist under `~/.local/state/display-switch/backups/`.
4. Re-run `./install.sh` to return to the managed setup, and finish in your preferred mode (`display-switch dual` restores original dual layout — check `x,y` positions; note `position = "auto"` places outputs automatically, so if you had an explicit custom position like `1280x0`, set `TV_POSITION`/`LAPTOP_POSITION` accordingly or apply your layout once after switching).

### Physical test record template

| Test | Date / Machine | Result (PASS/FAIL/SKIP) | Notes (timings, TV model, cable/port, journal lines) |
| --- | --- | --- | --- |
| M1 full unplug in TV-only | | | |
| M2 brief glitch debounce | | | |
| M3 unplug in dual | | | |
| M4 reconnect re-arm | | | |
| M5 `laptop` software-disable not fought | | | |
| M6 toggle/tv/dual with TV absent | | | |
| M7 singleton + start/stop + `test` safety | | | |
| M8 Noctalia bar button clicks | | | |
| M9 uninstall restores legacy + Noctalia | | | |

---

## 3. Testing on other Linux distributions

Display Switch has **only been run on real hardware on CachyOS** (Arch-based). Nothing below has been executed on Fedora, Debian/Ubuntu, openSUSE, or NixOS — treat the following as requirements and a test plan to execute, not a compatibility claim.

### 3.1 Required packages

| Capability | Binary / lib | CachyOS / Arch package | Fedora package | Debian / Ubuntu package | openSUSE package |
| --- | --- | --- | --- | --- | --- |
| Compositor + IPC | `hyprctl` (Hyprland ≥ 0.4x; tested on 0.57.2) | `hyprland` | `hyprland` (COPR / Fedora repos depending on release) | `hyprland` (newer Debian/Ubuntu releases; may be absent in stable) | `hyprland` (OFT/obs repo depending on release) |
| JSON parsing | `jq` | `jq` | `jq` | `jq` | `jq` |
| Shell | `bash` ≥ 4.4 | `bash` | `bash` | `bash` | `bash` |
| Service manager | `systemctl` user manager (`systemd --user`) | `systemd` | `systemd` | `systemd` | `systemd` |
| Single-instance lock | `flock` | `util-linux` | `util-linux-core` / `util-linux` | `util-linux` | `util-linux` |
| File ops / checksums | `mktemp`, `cksum`, `stat`, `readlink`, `install` | `coreutils` | `coreutils` | `coreutils` | `coreutils` |
| Noctalia TOML edit (optional) | `python3` ≥ 3.11 (`tomllib`) | `python` (3.14 here) | `python3` (≥3.12 on F40+) | `python3` (≥3.11 on Ubuntu 24.04+/Debian 12+ — Debian 12 has 3.11, Ubuntu 22.04 has **3.10** which **lacks `tomllib`**) | `python3` ≥ 3.11 (check version) |
| Desktop notifications (optional) | `notify-send` | `libnotify` | `libnotify` | `libnotify-bin` | `libnotify-tools` |
| Fish shell integration (optional) | `fish` | `fish` | `fish` | `fish` | `fish` |
| Lint / tests (dev) | `shellcheck` (or `uv`), `fish`, `make` | `shellcheck` `fish` `make` (or `uv`) | `ShellCheck` `fish` `make` (or `uv`) | `shellcheck` `fish` `make` (or `uv`) | `ShellCheck` `fish` `make` (or `uv`) |

### 3.2 Distribution-specific things to verify

1. **Ubuntu 22.04 / Debian 11 (Python < 3.11):**
   * Core switching (`toggle`/`tv`/`laptop`/`dual`/`status`/`daemon`) works without Python.
   * Noctalia integration **requires Python ≥ 3.11** (`tomllib`). With `NOCTALIA_INTEGRATION=auto` and missing Python, `install` warns and skips Noctalia cleanly; with `--noctalia` it errors clearly rather than corrupting TOML. Test both paths.
2. **systemd user environment `PATH` and `XDG_RUNTIME_DIR`:**
   * Our unit runs `ExecStart="<abs path>/display-switch" daemon` without hardcoding `Environment=PATH=...`. Verify the daemon can find `hyprctl`, `jq`, and `flock` in the systemd user manager environment:
     ```bash
     systemctl --user show-environment | grep -E '^(PATH|XDG_RUNTIME_DIR|HYPRLAND_INSTANCE_SIGNATURE|WAYLAND_DISPLAY)='
     ```
   * If a distro's user manager `PATH` omits `~/.local/bin` or a custom `hyprctl` location, `ExecStart` still finds our binary via absolute path, but the daemon inside needs `hyprctl`/`jq`/`flock` in its `PATH`. You can run `systemctl --user import-environment PATH` after login or add a user drop-in `~/.config/systemd/user/display-switch.service.d/override.conf` with `[Service]\nEnvironment=PATH=...` (remove that drop-in manually if uninstalling, since uninstall only manages `display-switch.service` itself).
   * `ds_hyprctl` falls back to `/run/user/$(id -u)` if `XDG_RUNTIME_DIR` is unset and discovers `$XDG_RUNTIME_DIR/hypr/*/.socket.sock` automatically, so `HYPRLAND_INSTANCE_SIGNATURE` staleness across compositor restarts is handled.
3. **Fedora (SELinux + Noctalia path):**
   * Untested. Standard per-user executables in `~/.local/bin` under `user_home_t`/`bin_t` typically run fine from systemd user services without root, but SELinux denials are a known variable on Fedora. Test `journalctl --user -u display-switch.service` and `ausearch -m avc -ts recent` (read-only diagnostic) if the daemon fails to exec. Never disable SELinux as part of this project.
   * `NOCTALIA_WIDGET` / Noctalia v5 config layout is upstream-version dependent, not distro-dependent — verify `noctalia --version` is v5+ and `noctalia config validate` exists.
4. **NixOS (untested, higher friction expected):**
   * `~/.local/bin` may not be in the session `PATH` by default — call the absolute binary path `~/.local/bin/display-switch` or add it to user profile paths.
   * `hyprctl` location and Hyprland config style (Home Manager `wayland.windowManager.hyprland.settings` generates a classic `.conf` file → `keyword` backend path; native Lua config → `lua` backend) must be checked. Test both `DS_MONITOR_BACKEND=lua` and `DS_MONITOR_BACKEND=keyword`.
   * Python 3.11+ is usually present if `python3` is installed via Nix (`tomllib` included for `python311`+).
5. **Immutable/Atomic distros (Bazzite, Silverblue, openSUSE Aeon/Kalpa):**
   * All Display Switch writes are in `$HOME` (`~/.local/bin`, `~/.config`, `~/.local/state`, `~/.local/share`) — no `/usr` modifications and no root needed. Install works identically to `~/.local` scripts, subject to `~/.local/bin` being in the user's session `PATH` (interactive shells usually add it; use absolute paths in Hyprland keybindings).
6. **Hyprland configuration style (`.conf` vs `.lua`):**
   * Classic `hyprland.conf` setups: `hyprctl keyword monitor` is the native command and `hyprctl eval` may fail/return unknown. Verify `display-switch test` diagnostics and live `dual`/`tv`/`laptop` on classic config. If backend auto-detection misfires, force `DS_MONITOR_BACKEND=keyword display-switch tv` to isolate.

### 3.3 Checklist for a new distro run

- [ ] Install required packages via distro package manager (using admin rights only for OS packages — never run `install.sh` or `display-switch` with `sudo`).
- [ ] `./scripts/lint.sh` passes.
- [ ] `bash tests/run-tests.sh` passes 60/60.
- [ ] `./install.sh` succeeds; `systemctl --user is-active display-switch.service` is `active`.
- [ ] `display-switch status` and `display-switch test` pass with 0 failures (warnings documented).
- [ ] `display-switch dual`, `tv`, `laptop`, `toggle` all switch correctly and keep laptop on whenever TV absent.
- [ ] Manual HDMI unplug tests **M1–M6** pass (record TV model/connector).
- [ ] `display-switch uninstall` cleanly restores previous state.

---

## 4. Testing on display / login managers (greetd, GDM, SDDM, LightDM)

### Current test status

| Display / login manager | Installed on test machine? | Tested with Display Switch? |
| --- | --- | --- |
| **greetd** | Yes (in use on this CachyOS machine) | **Yes** — session ran Hyprland Wayland from greetd. (Note: login was not cycled repeatedly during tests; daemon `ExecStart` and session independence were verified inside the live greetd-launched session.) |
| **GDM** (GNOME Display Manager) | **No — not installed** | **UNTESTED — no claim made** |
| **SDDM** (Simple Desktop Display Manager) | **No — not installed** | **UNTESTED — no claim made** |
| **LightDM** | **No — not installed** | **UNTESTED — no claim made** |
| Direct TTY start (`Hyprland` from shell without a DM) | Not part of normal login here | **UNTESTED** (expected to work because systemd `--user` + Hyprland socket are session-bound, not DM-bound) |

### Why a display manager *should* be irrelevant architecturally (and what still needs testing)

Display Switch never integrates with a login manager:
* No PAM stack edits, no `/etc/greetd`, `/etc/gdm`, `/etc/sddm.conf`, `/etc/lightdm` edits, no X11 `.xinitrc`/`.xsession` hooks, no root helpers.
* Everything runs **after** Hyprland is already running as your user, communicating with Hyprland's IPC socket and your per-user `systemd --user` manager.

Things that *can* differ by login manager and must be checked on real hardware there:

1. **User systemd manager lifetime / lingering:** systemd user services with `WantedBy=default.target` start when your user manager starts at login and stop at last logout by default. On DM-switch testing with multiple sessions, verify `systemctl --user status display-switch.service` belongs to your active graphical session's user manager.
2. **`HYPRLAND_INSTANCE_SIGNATURE` propagation to user manager:** Some DM/session setups import `HYPRLAND_INSTANCE_SIGNATURE` into systemd user env, others don't. Our `ds_hyprctl` recovers by scanning `$XDG_RUNTIME_DIR/hypr/*/.socket.sock`, which only requires `XDG_RUNTIME_DIR` (or fallback `/run/user/<uid>`) and `/run/user/<uid>` permissions (`0700`, owned by you).
3. **X11 vs Wayland sessions:** Display Switch is **Hyprland-only** (Hyprland is Wayland). GDM/SDDM/LightDM sessions running GNOME on Xorg or KDE Plasma will fail `ds_modes_precheck` cleanly ("Hyprland session is not reachable via hyprctl") and **must not** change monitors.
4. **Fast user switching / two Hyprland instances:** If two users (or two sessions) run Hyprland simultaneously under `/run/user/<uid>/hypr/`, the newest directory mtime is picked when recovering a stale signature. Test that switching VTs does not make the daemon target the wrong session. (Normally `HYPRLAND_INSTANCE_SIGNATURE` in your session env takes priority.)

### Procedure to test GDM / SDDM / LightDM safely (on a machine that already uses one)

> **Do not install a new display manager on your main machine just to test this if it risks changing your working greetd setup** (on CachyOS/Arch, installing `gdm` or `sddm` packages and enabling them changes `/etc/systemd/system/display-manager.service`). Only test on a spare machine, VM, or an existing GDM/SDDM/LightDM installation. Even there, Display Switch itself never touches DM config — only normal OS package/service operations do.

1. Record baseline (as user): login manager package/version (`pacman -Q gdm sddm lightdm` or `dpkg -l`), session type (`loginctl show-session "$XDG_SESSION_ID" -p Service -p Type -p Desktop`), Hyprland version (`hyprctl version`), `systemctl --user show-environment`.
2. Install Display Switch **as normal user** inside a Hyprland session started by that DM: `./install.sh` (add `--no-noctalia` if Noctalia isn't installed).
3. Run `display-switch status`, `display-switch test`, `bash tests/run-tests.sh`.
4. Run real mode tests: `display-switch tv` (confirm TV-only + laptop off), `display-switch toggle` (back to dual), `display-switch laptop` (laptop only, wait 30 s to confirm TV isn't re-enabled), `display-switch dual`.
5. Perform physical HDMI unplug tests **M1, M3, M4, M6**.
6. Log out of Hyprland back to the DM greeter, log back into Hyprland, and verify `display-switch.service` restarted cleanly for the new session and follows the new `HYPRLAND_INSTANCE_SIGNATURE` (`systemctl --user status display-switch.service`, `journalctl --user -u display-switch.service -b`).
7. Reboot once to confirm `display-switch.service` starts via `default.target` and works before/after manual `hyprctl` mode changes, with no duplicate fallback processes.
8. Run `display-switch uninstall` and confirm clean removal.
9. Record exact pass/fail results — only then should `docs/COMPATIBILITY.md` be updated to mark that DM as tested.
