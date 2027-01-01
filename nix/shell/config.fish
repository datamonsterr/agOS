if test "$EUID" -ne 0; and test "$HOME" = /home/agent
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
