# shellcheck shell=bash disable=SC2154
# Links of a home profile after a path in the way, a power cut and a failed rollback. dev/vm runs this.
# shellcheck source=dev/tests/home.bash
. dev/tests/home.bash

undo_continues_when_blocked() {
  in_vm 'mkdir -p ~/.config/agos-test/undo-dir' || return
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    Home {
        git: empty_home().git
        files: [
            HomeFile { path: ".config/agos-test/both.txt", text: "ours\n", run: false },
            HomeFile { path: ".config/agos-test/clean.txt", text: "back\n", run: false },
            HomeFile { path: ".config/agos-test/undo-dir/blocked", text: "", run: false },
        ]
    }
}' || return
  apply_home 'namespace fleet

pub fn test_home() -> Home { empty_home() }' || return
  in_vm '
    set -eu
    mkdir -p ~/.config/agos-test
    printf "blocking\n" >~/.config/agos-test/both.txt
    chmod 500 ~/.config/agos-test/undo-dir
    agos undo 2>home-errors
    chmod 700 ~/.config/agos-test/undo-dir
    cat home-errors
    grep -q "both.txt" home-errors
    grep -q "undo-dir/blocked" home-errors
    [[ -f ~/.config/agos-test/both.txt && ! -L ~/.config/agos-test/both.txt && $(cat ~/.config/agos-test/both.txt) == "blocking" ]]
    [[ -L ~/.config/agos-test/clean.txt && $(cat ~/.config/agos-test/clean.txt) == "back" ]]
  '
}

links_survive_restart() {
  local before boot
  before=$(system)
  boot=$(in_vm cat /proc/sys/kernel/random/boot_id)
  # A power cut can lose the link even when the new system is already on disk.
  in_vm 'cd ~/.config/agos-test && test -L clean.txt && unlink clean.txt && sync .' || return
  halt
  up "$(<"$state/vm")" && [[ $(system) == "$before" ]] &&
    [[ $(in_vm cat /proc/sys/kernel/random/boot_id) != "$boot" ]] &&
    in_vm '[[ -L ~/.config/agos-test/clean.txt && $(readlink ~/.config/agos-test/clean.txt) == /run/current-system/home/files/.config/agos-test/clean.txt && $(cat ~/.config/agos-test/clean.txt) == "back" ]]' &&
    home_before_network
}

home_before_network() {
  in_vm 'systemctl show -p Before agos-home' | tee /dev/stderr | grep -w 'network\.target'
}

nothing_owned_by_root() {
  in_vm '
    set -eu
    sudo agos-home link /run/current-system
    status=0
    sudo -u nobody agos-home check /run/current-system 2>denied || status=$?
    [[ $status == 2 ]] && grep -Fq "run as agent" denied || exit 1
    bad=$(find ~/.config/agos-test ~/.local/state/agos/home -user root)
    [[ -z $bad ]]
    if [[ -e ~/.config/git/config ]]; then
      [[ $(stat -c %U ~/.config/git/config) == agent ]]
    fi
    [[ $(stat -c %U ~/.config/agos-test) == agent ]]
    [[ $(stat -c %U ~/.local/state/agos) == agent ]]
  '
}

layout() {
  apply_home "namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.files = [HomeFile { path: \".config/agos-test/tool$1\", text: \"value$1\", run: false }]
    h
}"
}

directory_to_file() {
  local before
  layout "" && layout /nested/rc || return
  before=$(system)
  in_vm 'echo mine >~/.config/agos-test/tool/mine' || return
  ! layout "" && [[ $(system) == "$before" ]] || return
  in_vm '
    set -eu
    cd ~/.config/agos-test
    [[ $(cat tool/mine) == mine && $(cat tool/nested/rc) == value/nested/rc ]]
    mv tool/mine saved
    agos undo
    [[ -L tool && $(cat tool) == value ]]
  ' || return
  layout /nested/rc && layout "" && in_vm '[[ -L ~/.config/agos-test/tool && $(cat ~/.config/agos-test/tool) == value ]]'
}

directory_cut() {
  local before
  layout -cut || return
  before=$(system)
  # Cut the power after changing the home and before making the new system the default.
  in_vm '
    set -eu
    later=$(mktemp -d)
    mkdir -p "$later/home/files/.config/agos-test/tool-cut/nested"
    touch "$later/home/files/.config/agos-test/tool-cut/nested/rc"
    agos-home link "$later"
    test -L ~/.config/agos-test/tool-cut/nested/rc
    sync -f ~
  ' || return
  halt
  up "$(<"$state/vm")" && [[ $(system) == "$before" ]] &&
    in_vm '[[ -L ~/.config/agos-test/tool-cut && $(cat ~/.config/agos-test/tool-cut) == value-cut ]]'
}

apply_reports_missing_link() {
  layout /rc && in_vm 'cd ~/.config/agos-test && mv tool away && ln -s away tool' || return
  # The old link may still be there, but only behind somebody else's symlink.
  apply_home 'namespace fleet
pub fn test_home() -> Home { empty_home() }' >"$state/err" 2>&1 || { cat "$state/err"; return 1; }
  cat "$state/err"
  in_vm '
    set -eu
    cd ~/.config/agos-test
    test -L away/rc && test -L tool
    unlink tool
    mv away tool
    [[ $(wc -l </run/agos-live) -gt 1 ]]
    agos apply ~/agos/config
    [[ ! -L tool/rc && $(cat /run/agos-live) == "$(readlink /run/current-system)" ]]
  ' && grep -Fq 'tool/rc' "$state/err" && grep -Fq 'agos apply again' "$state/err"
}

incomplete_rollback() {
  # A service locks the folder after the switch. The old file cannot be put back until we unlock it.
  local before
  in_vm 'mkdir -p restore' && apply_home 'namespace fleet
pub fn test_home() -> Home {
    let h = empty_home()
    h.files = [HomeFile { path: "restore/old", text: "old", run: false }]
    h
}' || return
  before=$(system)
  ! apply_home 'namespace fleet
pub fn test_home() -> Home { empty_home() }' "" \
    'Service { name: "lock-home", run: "chmod 500 ~/restore; exit 1" }' >"$state/err" 2>&1 || return
  cat "$state/err"
  in_vm '
    set -eu
    chmod 700 restore
    [[ ! -L restore/old && $(wc -l </run/agos-live) -gt 1 ]]
    agos apply /run/current-system/agos/config
    [[ -L restore/old && $(cat restore/old) == old && $(cat /run/agos-live) == "$(readlink /run/current-system)" ]]
  ' && [[ $(system) == "$before" ]] && grep -Fq 'restore/old' "$state/err" &&
    grep -Fq 'rollback was incomplete' "$state/err" && ! grep -Fq 'back on' "$state/err"
}

tests() {
  expect H2 "agos undo goes on when a path is in the way" undo_continues_when_blocked
  expect H2 "home links are right after a restart" links_survive_restart
  expect H2 "no home file, link or state file is owned by root" nothing_owned_by_root
  expect H2 "only a folder that we made gives way to a file on undo and apply" directory_to_file
  expect H2 "a file comes back after a power cut that left a folder in its place" directory_cut
  expect H2 "a successful apply reports a blocked removal and the next apply repairs it" apply_reports_missing_link
  expect H2 "a failed rollback names the missing link and the next apply repairs it" incomplete_rollback
  timed "recover"
}
