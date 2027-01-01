if test "$EUID" -ne 0; and test "$HOME" = /home/agent
    function fish_command_not_found
        set -l line (/run/current-system/sw/bin/agos-search --file "bin/$argv[1]" 2>/dev/null)
        if test -n "$line[1]"
            printf '%s: command not found; add %s\n' "$argv[1]" "$line[1]" >&2
        else
            __fish_default_command_not_found_handler $argv
        end
    end
    if test -f /run/current-system/home/shell/env.fish
        source /run/current-system/home/shell/env.fish
    end
    if status is-interactive
        if test -d /run/current-system/home/shell/direnv
            /run/current-system/tools/bin/direnv hook fish | source
        end
        if test -f /run/current-system/home/shell/rc/fish
            source /run/current-system/home/shell/rc/fish
        end
    end
end
