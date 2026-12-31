# ScreenCLI

Safe multi-monitor display switching and automatic external-disconnect fallback for Linux.

ScreenCLI (`screencli`) was renamed from Display Switch (`display-switch`). The `display-switch` command remains available as a backward-compatibility alias during migration.

## Key features

- **Safe switching**: never disables the laptop display unless the target external display is connected and confirmed active; restores the laptop automatically on disconnect.
- **Multi-monitor commands**: `toggle`, `tv`, `laptop`, `dual`, `all`, `external`, `select`, `list`.
- **Backends**: Hyprland (primary, hardware-tested), GNOME (Mutter), KDE (KScreen), X11 (XRandR), Sway, and wlroots (`wlr-randr`).
- **Per-user service**: `screencli.service` (systemd user unit) with non-systemd XDG autostart + PID-file fallback.
- **Integrations**: Bash and Fish completions (covering both `screencli` and `display-switch`), optional Noctalia 5+ custom button.
- **Compatibility**: see [`docs/COMPATIBILITY.md`](docs/COMPATIBILITY.md) for what is hardware-tested vs. mock-tested.

## Install

Run as your normal desktop user (never with `sudo`):

```bash
./install.sh
```

Or build first and run the installer manually:

```bash
make build
./dist/screencli install
```

Options: `--noctalia`, `--no-noctalia`, `--no-start`, `--tv-output NAME`, `--laptop-output NAME`, `--laptop-scale SCALE`.

## Usage

```bash
screencli toggle          # Toggle between TV-only and dual display
screencli tv              # TV-only (confirms TV active before disabling laptop)
screencli laptop          # Laptop-only (confirms laptop active first)
screencli dual            # Enable both laptop and TV
screencli list [--json]   # List available monitors
screencli all             # Enable all connected displays
screencli external [NAME] # External-only mode
screencli select [ITEM..] # Switch to a chosen subset of monitors
screencli start|stop      # Start/stop the fallback monitor service
screencli status [--json] # Show install, session, service, and monitor status
screencli deps [--json]   # Show distro-specific dependency guidance
screencli test            # Run built-in self-tests and read-only diagnostics
```

Legacy `display-switch <command>` invocations continue to work via the compatibility alias.

## Paths & migration

| Item | ScreenCLI path | Legacy path (preserved) |
| --- | --- | --- |
| Binary | `~/.local/bin/screencli` | `~/.local/bin/display-switch` (symlink → `screencli`) |
| Config | `~/.config/screencli/config` | `~/.config/display-switch/config` |
| State / logs | `~/.local/state/screencli/screencli.log` | `~/.local/state/display-switch/` |
| Service | `~/.config/systemd/user/screencli.service` | `display-switch.service` / `tv-display-fallback.service` |
| Completions | `screencli.fish`, `screencli` (Bash) | (covers both `screencli` and `display-switch`) |

When `~/.config/screencli/config` does not yet exist, `screencli` reads `~/.config/display-switch/config` without modifying it. On `screencli install`, any existing config is copied safely and timestamped backups are written under `~/.local/state/screencli/backups/`. Old directories and files are never deleted automatically.

## Rollback / uninstall

```bash
screencli uninstall [--keep-config] [--no-restore-legacy] [--purge]
```

Uninstall stops and disables `screencli.service`, removes the managed binary, compatibility symlink, and completions, restores backed-up Noctalia settings and migrated legacy service units, and preserves backups.

## Development & testing

```bash
make check   # Build + bash -n, Python AST, fish -n, ShellCheck
make test    # Sandboxed test suite + isolated built-in self-tests
```

## License

MIT License — Copyright (c) 2027 Prasanth. See [`LICENSE`](LICENSE).
