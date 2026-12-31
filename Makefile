SHELL := /usr/bin/env bash

.PHONY: all build check test install uninstall clean

all: build

# Build self-contained dist/screencli (plus dist/display-switch compat alias) and regenerate completions + config example
build:
	./build.sh

# Syntax checks (bash -n, python AST, fish -n) and ShellCheck
check: build
	./scripts/lint.sh

# Run sandboxed test suite + built-in isolated self-tests (never switches real displays)
test: build
	bash tests/run-tests.sh
	./dist/screencli test --selftests-only

# Per-user install (refuses root/sudo). Optional: make install ARGS="--no-noctalia"
install: build
	./dist/screencli install $(ARGS)

# Per-user uninstall with pre-install state restoration (keeps backups). Optional: ARGS="--keep-config"
uninstall: build
	./dist/screencli uninstall $(ARGS)

# Remove only build output inside the repository. Never touches ~/.config, ~/.local or backups.
clean:
	rm -f dist/screencli dist/display-switch
	rm -rf tests/mocks/__pycache__
