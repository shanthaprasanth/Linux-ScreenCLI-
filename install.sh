#!/usr/bin/env bash
# install.sh — convenience wrapper to build and install ScreenCLI for the current user.
# Never run this script with sudo or as root.

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"

if [[ "$(id -u)" == "0" ]]; then
    printf 'error: Do not run install.sh with sudo or as root. Run it as your normal desktop user.\n' >&2
    exit 1
fi

bash "$ROOT/build.sh" >&2
exec bash "$ROOT/dist/screencli" install "$@"
