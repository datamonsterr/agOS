# shellcheck shell=bash disable=SC2154
# Home profiles and Git settings in a real VM. dev/vm runs this.
system() { in_vm readlink /run/current-system; }

try=$state/try
apply_home() {
  local body=$1 extra=${2:-} service=${3:-}
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  printf '%s\n' "$body" >"$try/config/home_test.blood"
  if [[ -n $extra ]]; then
    printf '%s\n' "$extra" >"$try/config/profile_test.blood"
    sed -i 's/pub fn machines()/pub fn first_machine()/' "$try/config/machines.blood"
    cat >>"$try/config/machines.blood" <<'BLOOD'

pub fn machines() -> Vec<Machine> {
    let fleet = first_machine()
    let other = fleet[0].clone()
    other.name = "box2"
    other.home = shared_profile()
    fleet.push(move other)
    fleet
}
BLOOD
  fi
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  if [[ -n $service ]]; then
    printf '\npub fn reader() -> Service { %s }\n' "$service" >>"$try/config/home_test.blood"
    sed -i '0,/open_ports: .*/s//&, services: [reader()]/' "$try/config/machines.blood"
  fi
  apply "$try"
}

git_values_roundtrip() {
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    Home {
        git: Git {
            name: "AgOS Agent"
            email: "agent@example.com"
            signing: .Off
            ignore: ["*.log", ".env.local"]
            lfs: false
            settings: [
                GitSetting { key: "init.defaultBranch", value: "main" },
                GitSetting { key: "pull.rebase", value: "true" },
                GitSetting { key: "push.autoSetupRemote", value: "true" },
                GitSetting { key: "core.comment", value: "say \"hi\" \\ line1\n\tline2" },
                GitSetting { key: "alias.lg", value: "!git log --oneline -n 5 && echo \"done\"" },
                GitSetting { key: "credential.helper", value: "" },
                GitSetting { key: "credential.helper", value: "cache --timeout=300" },
                GitSetting { key: "url.git@github.com:.insteadOf", value: "https://github.com/" },
            ]
            folders: [
                GitFolder {
                    folder: "~/work"
                    name: "Work Agent"
                    email: "work@example.com"
                    settings: [
                        GitSetting { key: "core.autocrlf", value: "input" },
                        GitSetting { key: "pull.rebase", value: "false" },
                    ]
                },
                GitFolder { folder: "~/work[1]", name: "Literal", email: "", settings: [] },
                GitFolder { folder: "~/literal\\*?", name: "Escaped", email: "", settings: [] },
            ]
        }
        files: []
    }
}' || return
  in_vm 'python3 - <<"PY"
import subprocess, sys

def get(key, cwd=None):
    r = subprocess.run(["git", "config", "--get", "-z", key], cwd=cwd, capture_output=True, check=True)
    assert r.stdout.endswith(b"\0"), f"missing NUL for {key}"
    return r.stdout[:-1].decode("utf-8")

def get_all(key):
    r = subprocess.run(["git", "config", "--get-all", "-z", key], capture_output=True, check=True)
    parts = r.stdout.split(b"\0")
    assert parts[-1] == b""
    return [p.decode("utf-8") for p in parts[:-1]]

assert get("user.name") == "AgOS Agent"
assert get("user.email") == "agent@example.com"
assert get("init.defaultBranch") == "main"
assert get("pull.rebase") == "true"
assert get("push.autoSetupRemote") == "true"
assert get("core.comment") == "say \"hi\" \\ line1\n\tline2"
assert get("alias.lg") == "!git log --oneline -n 5 && echo \"done\""
assert get_all("credential.helper") == ["", "cache --timeout=300"]
assert get("url.git@github.com:.insteadOf") == "https://github.com/"
PY'
}

agent_global_config_wins() {
  in_vm '
    set -eu
    git config --global user.name "Agent Override"
    [[ $(git config --get user.name) == "Agent Override" ]]
    git config --global --unset user.name
    [[ $(git config --get user.name) == "AgOS Agent" ]]
  '
}

folder_override_applies() {
  in_vm '
    set -eu
    rm -rf ~/work/repo ~/other/repo
    mkdir -p ~/work/repo ~/other/repo
    git init -q ~/work/repo
    git init -q ~/other/repo
    [[ $(git -C ~/work/repo config --get user.email) == "work@example.com" ]]
    [[ $(git -C ~/work/repo config --get user.name) == "Work Agent" ]]
    [[ $(git -C ~/work/repo config --get core.autocrlf) == "input" ]]
    [[ $(git -C ~/work/repo config --get pull.rebase) == false ]]
    [[ $(git -C ~/other/repo config --get pull.rebase) == true ]]
    [[ $(git -C ~/other/repo config --get user.email) == "agent@example.com" ]]
    touch ~/other/repo/debug.log ~/other/repo/.env.local
    git -C ~/other/repo check-ignore -q debug.log
    git -C ~/other/repo check-ignore -q .env.local
  '
}

literal_folder() {
  in_vm '
    set -eu
    git init -q "$HOME/work[1]/repo"
    git init -q ~/work1/repo
    git init -q "$HOME/literal\\*?/repo"
    git init -q ~/literalxy/repo
    [[ $(git -C "$HOME/work[1]/repo" config --get user.name) == Literal ]]
    [[ $(git -C ~/work1/repo config --get user.name) == "AgOS Agent" ]]
    [[ $(git -C "$HOME/literal\\*?/repo" config --get user.name) == Escaped ]]
    [[ $(git -C ~/literalxy/repo config --get user.name) == "AgOS Agent" ]]
  '
}

ssh_commit_signing() {
  in_vm '
    set -eu
    rm -rf ~/.ssh/agos_test_signing ~/.ssh/agos_test_signing.pub ~/sign-repo
    mkdir -p ~/.ssh ~/sign-repo
    chmod 700 ~/.ssh
    ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/agos_test_signing
  ' || return
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    Home {
        git: Git {
            name: "Signer Agent"
            email: "signer@example.com"
            signing: .Ssh { key: "/home/agent/.ssh/agos_test_signing" }
            ignore: []
            lfs: false
            settings: []
            folders: []
        }
        files: []
    }
}' || return
  in_vm '
    set -eu
    git init -q ~/sign-repo
    printf "signer@example.com namespaces=\"git\" %s\n" "$(cat ~/.ssh/agos_test_signing.pub)" >~/sign-repo/allowed_signers
    git -C ~/sign-repo config gpg.ssh.allowedSignersFile "$HOME/sign-repo/allowed_signers"
    echo ok >~/sign-repo/file.txt
    git -C ~/sign-repo add file.txt
    git -C ~/sign-repo commit -q -m "signed"
    git -C ~/sign-repo verify-commit HEAD
  '
}

files_and_run_bit() {
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    Home {
        git: empty_home().git
        files: [
            HomeFile { path: ".config/agos-test/note.txt", text: "v1\n", run: false },
            HomeFile { path: ".local/bin/agos-test-run", text: "#!/bin/sh\necho ran-ok\n", run: true },
        ]
    }
}' || return
  in_vm '
    set -eu
    [[ -L ~/.config/agos-test/note.txt ]]
    [[ $(cat ~/.config/agos-test/note.txt) == "v1" ]]
    [[ ! -x ~/.config/agos-test/note.txt ]]
    [[ -L ~/.local/bin/agos-test-run ]]
    [[ -x ~/.local/bin/agos-test-run ]]
    [[ $(~/.local/bin/agos-test-run) == "ran-ok" ]]
  '
}

existing_file_blocks_apply() {
  local before
  before=$(system)
  in_vm '
    set -eu
    mkdir -p ~/.config/agos-test
    cd ~/.config/agos-test
    printf "hand-written\n" >mine.txt
    printf "keep\n" >parent
    ln -s /run/current-system/home/files/.config/agos-test/note.txt other
  ' || return
  ! apply_home 'namespace fleet

pub fn test_home() -> Home {
    Home {
        git: empty_home().git
        files: [
            HomeFile { path: ".config/agos-test/mine.txt", text: "from-config\n", run: false },
            HomeFile { path: ".config/agos-test/parent/child", text: "", run: false },
            HomeFile { path: ".config/agos-test/other", text: "", run: false },
        ]
    }
}' >"$state/err" 2>&1 || return
  cat "$state/err"
  grep -q '\.config/agos-test/mine\.txt' "$state/err" || return
  grep -q '\.config/agos-test/parent' "$state/err" || return
  grep -q '\.config/agos-test/other' "$state/err" || return
  grep -qi 'move' "$state/err" && grep -qi 'nothing changed' "$state/err" || return
  [[ $(system) == "$before" ]] || return
  in_vm '
    set -eu
    cd ~/.config/agos-test
    [[ -f mine.txt && ! -L mine.txt && $(cat mine.txt) == "hand-written" ]]
    [[ ! -L parent && $(cat parent) == keep ]]
    [[ $(readlink other) == /run/current-system/home/files/.config/agos-test/note.txt ]]
  '
}

changed_text_is_live() {
  local before
  before=$(in_vm 'stat -c "%i %z" ~/.config/agos-test/note.txt ~/.local/state/agos/home') || return
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    Home {
        git: empty_home().git
        files: [
            HomeFile { path: ".config/agos-test/note.txt", text: "v2\n", run: false },
            HomeFile { path: ".local/bin/agos-test-run", text: "#!/bin/sh\necho ran-ok\n", run: true },
        ]
    }
}' || return
  [[ $(in_vm 'stat -c "%i %z" ~/.config/agos-test/note.txt ~/.local/state/agos/home') == "$before" ]] || return
  in_vm '[[ $(cat ~/.config/agos-test/note.txt) == "v2" ]]'
}

same_home_repairs_links() {
  in_vm '
    set -eu
    before=$(readlink /run/current-system)
    test -L ~/.config/agos-test/note.txt
    unlink ~/.config/agos-test/note.txt
    agos apply agos/config
    [[ -L ~/.config/agos-test/note.txt && $(cat ~/.config/agos-test/note.txt) == v2 ]]
    [[ $(readlink /run/current-system) == "$before" ]]
  '
}

with_reader() { # PATH VALUE COMMAND
  apply_home "namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.files = [HomeFile { path: \"reader/$1\", text: \"$2\", run: false }]
    h
}" "" "Service { name: \"home-reader\", run: \"cat ~/reader/$1 >seen || touch missed; $3\" }"
}

reader_saw() {
  in_vm "cd /var/lib/home-reader && for _ in {1..50}; do
    if grep -qx '$1' seen; then test ! -e missed && systemctl is-active home-reader; exit; fi
    sleep 0.05
  done; exit 1"
}

failed_switch_restores_links() {
  local before
  with_reader note first 'exec sleep infinity' && reader_saw first || return
  before=$(system)
  with_reader other second 'exec sleep infinity' && reader_saw second || return
  in_vm 'agos undo && test ! -L reader/other' && reader_saw first && [[ $(system) == "$before" ]] || return
  # The failing service has already read the new file when the machine goes back.
  ! with_reader note/rc third 'cat seen; exit 1' >"$state/err" 2>&1 || return
  cat "$state/err"
  grep -q 'third' "$state/err" && grep -Fq "back on $before" "$state/err" || return
  [[ $(system) == "$before" ]] && reader_saw first && in_vm '
    [[ -L reader/note && $(cat reader/note) == first && ! -L reader/note/rc &&
       $(cat /run/agos-live) == "$(readlink /run/current-system)" ]]
  '
}

removed_file_is_gone() {
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    Home {
        git: empty_home().git
        files: [
            HomeFile { path: ".local/bin/agos-test-run", text: "#!/bin/sh\necho ran-ok\n", run: true },
        ]
    }
}' || return
  in_vm '[[ ! -e ~/.config/agos-test/note.txt && ! -L ~/.config/agos-test/note.txt && -L ~/.local/bin/agos-test-run ]]'
}

undo_restores_old_state() {
  in_vm 'agos undo && [[ -L ~/.config/agos-test/note.txt && $(cat ~/.config/agos-test/note.txt) == "v2" ]]'
}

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

shared_profile_override() {
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = shared_profile()
    h.git.email = "machine@example.com"
    h.files.push(HomeFile { path: ".config/agos-test/extra.txt", text: "machine-only\n", run: false })
    h
}' 'namespace fleet

pub fn shared_profile() -> Home {
    Home {
        git: Git {
            name: "Shared Agent"
            email: "shared@example.com"
            signing: .Off
            ignore: []
            lfs: false
            settings: [GitSetting { key: "init.defaultBranch", value: "main" }]
            folders: []
        }
        files: [HomeFile { path: ".config/agos-test/shared.txt", text: "from-profile\n", run: false }]
    }
}' || return
  in_vm 'agos evaluate agos/config' | jq -e '
    (map(select(.name == "box2")) | .[0].home | .git.email == "shared@example.com" and (.files | length) == 1) and
    (map(select(.name == "vm")) | .[0].home | .git.email == "machine@example.com" and (.files | length) == 2)
  ' || return
  in_vm '
    set -eu
    [[ $(git config --get user.name) == "Shared Agent" ]]
    [[ $(git config --get user.email) == "machine@example.com" ]]
    [[ $(git config --get init.defaultBranch) == "main" ]]
    [[ -L ~/.config/agos-test/shared.txt && $(cat ~/.config/agos-test/shared.txt) == "from-profile" ]]
    [[ -L ~/.config/agos-test/extra.txt && $(cat ~/.config/agos-test/extra.txt) == "machine-only" ]]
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

home_on_another_disk() {
  in_vm 'bash -se' <<'SH'
dir=$(mktemp -d)
export HOME=$dir/me
mkdir -p "$HOME/work" "$dir/from/home/files/work" "$dir/to" "$dir/mount"
touch "$dir/from/home/files/work/rc"
sudo mount --bind "$dir/mount" "$HOME/work"
trap 'sudo umount "$HOME/work"' EXIT
agos-home link "$dir/from"
test -L "$dir/mount/rc"
agos-home check "$dir/to"
agos-home link "$dir/to"
test ! -L "$dir/mount/rc"
SH
}

home_helpers() {
  in_vm "AGOS_TIME_PERCENT=${AGOS_TIME_PERCENT:-100} HOME_LINKS=\$(command -v agos-home) python3 - --time" <dev/tests/home.py
}

tests() {
  expect H1 "git config --get returns each value byte for byte" git_values_roundtrip
  expect H1 "git config --global of an agent still works and wins" agent_global_config_wins
  expect H1 "a repository below a git folder has the other e-mail and ignore applies" folder_override_applies
  expect H1 "a folder name is literal even when it contains a Git pattern" literal_folder
  expect H1 "a commit is signed with an SSH key and git verify-commit accepts it" ssh_commit_signing
  expect H2 "home files are there with their text and run bit" files_and_run_bit
  expect H2 "a file written before is not touched and apply is refused with its path" existing_file_blocks_apply
  expect H2 "a changed home file text is live" changed_text_is_live
  expect H2 "applying a live config repairs missing links" same_home_repairs_links
  expect H2 "a removed home file is gone" removed_file_is_gone
  expect H2 "agos undo brings back the old home state" undo_restores_old_state
  expect H2 "agos undo goes on when a path is in the way" undo_continues_when_blocked
  expect H2 "home links are right after a restart" links_survive_restart
  expect H2 "no home file, link or state file is owned by root" nothing_owned_by_root
  expect H3 "a shared profile function works with one machine overriding part of it" shared_profile_override
  expect H2 "only a folder that we made gives way to a file on undo and apply" directory_to_file
  expect H2 "a file comes back after a power cut that left a folder in its place" directory_cut
  expect H2 "a service reads its home file at start, on undo and after a failed switch" failed_switch_restores_links
  expect H2 "a successful apply reports a blocked removal and the next apply repairs it" apply_reports_missing_link
  expect H2 "a failed rollback names the missing link and the next apply repairs it" incomplete_rollback
  expect H2 "links inside a separate mount can be removed" home_on_another_disk
  expect H2 "home link changes can be retried and serialized" home_helpers
  timed "home profiles"
}
