# shellcheck shell=bash
# lib/completions.sh — embedded shell completion definitions (Fish and Bash).
# Embedded so the single-file bundled executable can install completions standalone.
# Registers completions for both `screencli` and the `display-switch` compatibility alias.

ds_fish_completions_text() {
    cat <<'FISH_EOF'
# Fish completions for screencli (and display-switch compatibility alias)
# Installed to ~/.config/fish/completions/screencli.fish

function __fish_screencli_using_command
    set -l cmd (commandline -opc)
    if test (count $cmd) -lt 2
        return 1
    end
    if contains -- $argv[1] $cmd[2..-1]
        return 0
    end
    return 1
end

function __fish_screencli_needs_subcommand
    set -l cmd (commandline -opc)
    if test (count $cmd) -ge 2
        for tok in $cmd[2..-1]
            switch $tok
                case install uninstall toggle tv laptop dual all external select list deps start stop status test help version daemon
                    return 1
            end
        end
    end
    return 0
end

for __screencli_cmd in screencli display-switch
    complete -c $__screencli_cmd -f

    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a install -d 'Install screencli, user service, and migrate legacy fallback'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a uninstall -d 'Uninstall screencli and restore previous setup'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a toggle -d 'Toggle between TV-only and dual display (legacy toggle)'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a tv -d 'Switch to TV-only mode (never disables laptop unless TV active)'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a laptop -d 'Switch to laptop-only display'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a dual -d 'Enable both laptop and TV displays'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a all -d 'Enable all connected displays'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a external -d 'Switch to external display(s) only'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a select -d 'Switch to a selected subset of displays'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a list -d 'List connected/available monitors'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a deps -d 'Show distro-specific package guidance'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a start -d 'Start the screencli user service'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a stop -d 'Stop the screencli user service'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a status -d 'Show install, service, session, and monitor status'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a test -d 'Run automated self-tests and diagnostics'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a help -d 'Show help'
    complete -c $__screencli_cmd -n '__fish_screencli_needs_subcommand' -a version -d 'Show version'

    complete -c $__screencli_cmd -s h -l help -d 'Show help'
    complete -c $__screencli_cmd -s V -l version -d 'Show version'
    complete -c $__screencli_cmd -l debug -d 'Enable debug stderr messages'
    complete -c $__screencli_cmd -l config -d 'Use an alternate KEY=VALUE configuration file' -r -F

    complete -c $__screencli_cmd -n '__fish_screencli_using_command install' -l noctalia -d 'Force-enable Noctalia button integration'
    complete -c $__screencli_cmd -n '__fish_screencli_using_command install' -l no-noctalia -d 'Skip Noctalia button integration'
    complete -c $__screencli_cmd -n '__fish_screencli_using_command install' -l no-start -d 'Install and enable service without starting it now'
    complete -c $__screencli_cmd -n '__fish_screencli_using_command install' -l tv-output -d 'Set TV output connector' -r
    complete -c $__screencli_cmd -n '__fish_screencli_using_command install' -l laptop-output -d 'Set laptop output connector' -r
    complete -c $__screencli_cmd -n '__fish_screencli_using_command install' -l laptop-scale -d 'Set laptop display scale' -r

    complete -c $__screencli_cmd -n '__fish_screencli_using_command uninstall' -l keep-config -d 'Keep ~/.config/screencli/config on uninstall'
    complete -c $__screencli_cmd -n '__fish_screencli_using_command uninstall' -l no-restore-legacy -d 'Do not restore migrated legacy tv-display-fallback.service'
    complete -c $__screencli_cmd -n '__fish_screencli_using_command uninstall' -l purge -d 'Also remove logs and state (keeps backups directory)'

    complete -c $__screencli_cmd -n '__fish_screencli_using_command status' -l json -d 'Output status as JSON'
    complete -c $__screencli_cmd -n '__fish_screencli_using_command list' -l json -d 'Output monitor list as JSON'
    complete -c $__screencli_cmd -n '__fish_screencli_using_command deps' -l json -d 'Output dependency info as JSON'

    complete -c $__screencli_cmd -n '__fish_screencli_using_command test' -l selftests-only -d 'Run only isolated built-in self-tests'
    complete -c $__screencli_cmd -n '__fish_screencli_using_command test' -l repo-suite -d 'Also run full repository sandbox test suite'
    complete -c $__screencli_cmd -n '__fish_screencli_using_command test' -l live -d 'Also run disruptive live switching tests (requires --yes)'
    complete -c $__screencli_cmd -n '__fish_screencli_using_command test' -l yes -d 'Confirm live switching tests'
end
set -e __screencli_cmd
FISH_EOF
}

ds_bash_completions_text() {
    cat <<'BASH_EOF'
# Bash completions for screencli (and display-switch compatibility alias)
# Installed to ~/.local/share/bash-completion/completions/screencli

_screencli_completions() {
    local cur prev subcmd
    COMPREPLY=()
    cur="${COMP_WORDS[COMP_CWORD]}"
    prev="${COMP_WORDS[COMP_CWORD-1]}"

    local subcommands="install uninstall toggle tv laptop dual all external select list deps start stop status test help version"
    local sub=""
    local i
    for (( i = 1; i < COMP_CWORD; i++ )); do
        case "${COMP_WORDS[i]}" in
            --config)
                (( i++ )) || true
                continue
                ;;
            install|uninstall|toggle|tv|laptop|dual|all|external|select|list|deps|start|stop|status|test|help|version)
                sub="${COMP_WORDS[i]}"
                break
                ;;
        esac
    done

    if [[ "$prev" == "--config" ]]; then
        COMPREPLY=( $(compgen -f -- "$cur") )
        return 0
    fi

    if [[ -z "$sub" ]]; then
        if [[ "$cur" == -* ]]; then
            COMPREPLY=( $(compgen -W "--help -h --version -V --debug --config" -- "$cur") )
        else
            COMPREPLY=( $(compgen -W "$subcommands" -- "$cur") )
        fi
        return 0
    fi

    case "$sub" in
        install)
            COMPREPLY=( $(compgen -W "--noctalia --no-noctalia --no-start --tv-output --laptop-output --laptop-scale --help" -- "$cur") )
            ;;
        uninstall)
            COMPREPLY=( $(compgen -W "--keep-config --no-restore-legacy --purge --help" -- "$cur") )
            ;;
        status|list|deps)
            COMPREPLY=( $(compgen -W "--json --help" -- "$cur") )
            ;;
        test)
            COMPREPLY=( $(compgen -W "--selftests-only --repo-suite --live --yes --help" -- "$cur") )
            ;;
        *)
            COMPREPLY=( $(compgen -W "--help" -- "$cur") )
            ;;
    esac
    return 0
}

complete -F _screencli_completions screencli display-switch
BASH_EOF
}
