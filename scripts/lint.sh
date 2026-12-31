#!/usr/bin/env bash
# scripts/lint.sh — syntax checks and ShellCheck for ScreenCLI sources and tests.
# Never requires root. Uses system 'shellcheck' when available, otherwise 'uvx --from shellcheck-py shellcheck'.

set -euo pipefail

ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null 2>&1 && pwd)"
cd -- "$ROOT"

if [[ ! -f dist/screencli ]]; then
    bash "$ROOT/build.sh"
fi

BASH_FILES=(
    dist/screencli
    bin/screencli
    bin/display-switch
    build.sh
    install.sh
    lib/*.sh
    tests/*.sh
    scripts/*.sh
    tests/mocks/id
    tests/mocks/loginctl
    tests/mocks/notify-send
    tests/mocks/systemd-analyze
    tests/mocks/sudo
    tests/mocks/pkexec
)

printf '== bash -n syntax checks ==\n'
for f in "${BASH_FILES[@]}"; do
    bash -n "$f"
done
printf 'OK (%d bash files)\n' "${#BASH_FILES[@]}"

printf '\n== Python AST syntax checks (no __pycache__ written) ==\n'
for f in tests/mocks/*; do
    [[ -f "$f" ]] || continue
    first_line="$(head -n 1 -- "$f" || true)"
    if [[ "$first_line" == *python3* ]]; then
        python3 -c 'import ast, sys; ast.parse(open(sys.argv[1], encoding="utf-8").read(), filename=sys.argv[1])' "$f"
    fi
done
printf 'OK\n'

if command -v fish >/dev/null 2>&1; then
    printf '\n== fish syntax check on completions ==\n'
    fish --no-config -n completions/screencli.fish
    printf 'OK\n'
fi

# Lint dist/screencli (concatenated cross-module view) plus entry points and test scripts.
# lib/*.sh are intentionally not linted standalone because cross-module globals (DS_VERSION,
# TV_OUTPUT, etc.) would trigger false-positive SC2034 warnings.
SC_FILES=(
    dist/screencli
    bin/screencli
    bin/display-switch
    build.sh
    install.sh
    tests/run-tests.sh
    tests/helpers.sh
    tests/v2-tests.sh
    scripts/lint.sh
    tests/mocks/id
    tests/mocks/loginctl
    tests/mocks/notify-send
    tests/mocks/systemd-analyze
    tests/mocks/sudo
    tests/mocks/pkexec
)

printf '\n== ShellCheck (-S warning) ==\n'
if [[ -n "${SHELLCHECK:-}" ]]; then
    # shellcheck disable=SC2086
    $SHELLCHECK -S warning "${SC_FILES[@]}"
elif command -v shellcheck >/dev/null 2>&1; then
    shellcheck -S warning "${SC_FILES[@]}"
elif command -v uvx >/dev/null 2>&1; then
    uvx --from shellcheck-py shellcheck -S warning "${SC_FILES[@]}"
else
    printf 'error: ShellCheck not found. Install shellcheck or uv (for uvx --from shellcheck-py).\n' >&2
    exit 1
fi
printf 'OK\n'
