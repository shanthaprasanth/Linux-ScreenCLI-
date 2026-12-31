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
