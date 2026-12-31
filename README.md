# ScreenCLI

**A simple display management utility for Linux.**

ScreenCLI lets you use your laptop with an external monitor or TV while keeping the laptop running and its built-in display turned off. Connect an external monitor or TV and use it as your primary display without keeping the laptop panel active.

It helps reduce unnecessary use of older laptop panels during long external-display sessions, while making display switching simple and reliable.

## Features

- Switch between laptop, external display and dual-display modes.
- Turn off the laptop display while using an external monitor or TV.
- Automatic recovery when an external display disconnects.
- Background display monitoring.
- Display configuration preservation.
- Multiple Linux display backends.
- Display manager integration.

## Supported Backends

- Hyprland
- GNOME / Mutter
- KDE / KScreen
- X11 / XRandR
- Sway
- wlroots / wlr-randr

## Display Managers

- GDM
- LightDM
- SDDM
- greetd

*Support and testing may vary by environment.*

## Installation

```bash
git clone https://github.com/shanthaprasanth/Linux-ScreenCLI-.git
cd Linux-ScreenCLI-
sudo ./install.sh
```

## Usage

```bash
screencli status
screencli toggle
screencli laptop
screencli tv
screencli dual
```

## Testing

```bash
make check
make test
```

The full test suite may take around **10 minutes**, including multi-monitor fuzz testing and backend simulation.

## License

ScreenCLI is licensed under the [MIT License](LICENSE).
