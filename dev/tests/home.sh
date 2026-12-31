# shellcheck shell=bash disable=SC2154
# Home profiles and Git settings in a real VM. dev/vm runs this.
system() { in_vm readlink /run/current-system; }

try=$state/try
apply_home() {
  local body=$1 extra=${2:-} service=${3:-} package=${4:-}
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
  if [[ -n $package ]]; then
    sed -i "s/\"uv\",/\"uv\", \"$package\",/" "$try/config/machines.blood"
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

settings_formats_roundtrip() {
  apply_home 'namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.settings = [
        Settings {
            path: ".config/agos-test/h6.json"
            format: .Json
            keep: false
            value: j("{\"z.1\":1.0,\"exp\":1e3,\"big\":12345678901234567890,\"a b\":\"q \\\" \\\\ \\nend\",\"uni\":\"café 雪\",\"empty_list\":[],\"empty_obj\":{},\"nested\":{\"flag\":true,\"none\":null,\"problems\":[1]}}")
        },
        Settings {
            path: ".config/agos-test/h6.yaml"
            format: .Yaml
            keep: false
            value: j("{\"z.1\":1.0,\"exp\":1e3,\"big\":12345678901234567890,\"a b\":\"q \\\" \\\\ \\nend\",\"uni\":\"café 雪\",\"empty_list\":[],\"empty_obj\":{},\"nested\":{\"flag\":true,\"none\":null}}")
        },
        Settings {
            path: ".config/agos-test/h6.toml"
            format: .Toml
            keep: false
            value: j("{\"nested\":{\"k\":\"v\"},\"after\":1.0,\"exp\":1e3,\"big\":12345678901234567890,\"a.b\":\"q \\\" \\\\ \\nend\",\"a b\":\"café 雪\",\"empty_list\":[],\"empty_tbl\":{},\"my.sec\":{\"sub key\":true}}")
        },
        Settings {
            path: ".config/agos-test/h6.ini"
            format: .Ini
            keep: false
            value: j("{\"sec\":{\"pct\":\"50%\",\"n\":1.0,\"exp\":1e3,\"big\":12345678901234567890,\"flag\":true,\"uni\":\"café 雪\"},\"empty\":{}}")
        },
        Settings {
            path: ".config/agos-test/h6.lines"
            format: .Lines { between: "=" }
            keep: false
            value: j("{\"font\":\"café 雪\",\"tag\":[\"a\",\"b\"],\"empty\":[],\"n\":1.0,\"exp\":1e3,\"big\":12345678901234567890,\"flag\":true}")
        },
    ]
    h
}' "" "" ruby || return
  in_vm 'python3 - <<"PY"
import configparser, json, pathlib, subprocess, tomllib

cfg = pathlib.Path.home() / ".config/agos-test"

# JSON via jq
jtxt = (cfg / "h6.json").read_text(encoding="utf-8")
for tok in ("1.0", "1e3", "12345678901234567890"):
    assert tok in jtxt, f"missing number token {tok} in JSON"
jkeys = json.loads(subprocess.check_output(["jq", "-c", "keys_unsorted", str(cfg / "h6.json")], text=True))
assert jkeys == ["z.1", "exp", "big", "a b", "uni", "empty_list", "empty_obj", "nested"], jkeys
jdata = json.loads(subprocess.check_output(["jq", ".", str(cfg / "h6.json")], text=True))
assert jdata["a b"] == "q \" \\ \nend" and jdata["uni"] == "café 雪"
assert jdata["empty_list"] == [] and jdata["empty_obj"] == {}
assert jdata["nested"] == {"flag": True, "none": None, "problems": [1]}

# YAML via a real YAML reader
ytxt = (cfg / "h6.yaml").read_text(encoding="utf-8")
raw = subprocess.check_output(
    ["ruby", "-ryaml", "-rjson", "-e", "print JSON.generate(YAML.safe_load(STDIN.read))"],
    input=ytxt, text=True,
)
ydata = json.loads(raw)
assert ydata["z.1"] == 1.0 and ydata["a b"] == "q \" \\ \nend" and ydata["uni"] == "café 雪"
assert ydata["empty_list"] == [] and ydata["empty_obj"] == {}
assert ydata["nested"] == {"flag": True, "none": None}
for tok in ("1.0", "1e3", "12345678901234567890"):
    assert tok in ytxt, f"missing number token {tok} in YAML"

# TOML via tomllib
ttxt = (cfg / "h6.toml").read_text(encoding="utf-8")
tdata = tomllib.loads(ttxt)
assert tdata["after"] == 1.0 and tdata["exp"] == 1000.0 and tdata["big"] == 12345678901234567890
assert tdata["a.b"] == "q \" \\ \nend" and tdata["a b"] == "café 雪"
assert tdata["empty_list"] == [] and tdata["empty_tbl"] == {}
assert tdata["nested"] == {"k": "v"} and tdata["my.sec"] == {"sub key": True}
for tok in ("1.0", "1e3", "12345678901234567890"):
    assert tok in ttxt, f"missing number token {tok} in TOML"

# INI via RawConfigParser(strict=True)
itxt = (cfg / "h6.ini").read_text(encoding="utf-8")
ini = configparser.RawConfigParser(strict=True)
ini.optionxform = str
ini.read_string(itxt)
assert list(ini.sections()) == ["sec", "empty"]
assert ini.get("sec", "pct") == "50%"
assert ini.get("sec", "n") == "1.0"
assert ini.get("sec", "exp") == "1e3"
assert ini.get("sec", "big") == "12345678901234567890"
assert ini.get("sec", "flag") == "true"
assert ini.get("sec", "uni") == "café 雪"

# Lines
lines = (cfg / "h6.lines").read_text(encoding="utf-8").splitlines()
assert lines == [
    "font=café 雪",
    "tag=a",
    "tag=b",
    "n=1.0",
    "exp=1e3",
    "big=12345678901234567890",
    "flag=true",
], lines
PY'
}

settings_merge_keeps_other_keys() {
  in_vm '
    set -eu
    rm -rf ~/.config/agos-test/h7.json ~/.config/agos-test/h7-new.json
    mkdir -p ~/.config/agos-test
    printf "{\"other\": 1.0, \"big\": 12345678901234567890, \"exp\": 1e3, \"theme\": \"dark\", \"list\": [1, 2]}\n" >~/.config/agos-test/h7.json
    chmod 640 ~/.config/agos-test/h7.json
  ' || return
  apply_home 'namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.settings = [
        Settings { path: ".config/agos-test/h7.json", format: .Json, keep: true, value: j("{\"theme\":\"light\",\"list\":[3],\"added\":true}") },
        Settings { path: ".config/agos-test/h7-new.json", format: .Json, keep: true, value: j("{\"hello\":\"world\"}") },
    ]
    h
}' || return
  in_vm 'python3 - <<"PY"
import json, os, pathlib, stat

cfg = pathlib.Path.home() / ".config/agos-test"
p = cfg / "h7.json"
raw = p.read_text(encoding="utf-8")
for tok in ("1.0", "12345678901234567890", "1e3"):
    assert tok in raw, f"lost exact number {tok}: {raw}"
data = json.loads(raw)
assert data["theme"] == "light" and data["list"] == [3] and data["added"] is True
assert stat.S_IMODE(p.stat().st_mode) == 0o640

new_p = cfg / "h7-new.json"
assert json.loads(new_p.read_text(encoding="utf-8")) == {"hello": "world"}
assert stat.S_IMODE(new_p.stat().st_mode) == 0o600

state_dir = pathlib.Path.home() / ".local/state/agos"
for entry in state_dir.iterdir():
    if entry.is_file() and entry.name != "home":
        assert stat.S_IMODE(entry.stat().st_mode) == 0o600, f"{entry}: {oct(entry.stat().st_mode)}"

# Program edits another key between two switches.
data["other"] = 2
data["prog"] = "x"
data["theme"] = "mine"
p.write_text(json.dumps(data), encoding="utf-8")
PY' || return
  # The mounted system, its list of links and the config are all identical.
  in_vm 'agos apply agos/config && jq -e ".theme == \"light\" and .prog == \"x\"" .config/agos-test/h7.json' || return
  apply_home 'namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.files = [HomeFile { path: ".config/agos-test/h7-ping", text: "1\n", run: false }]
    h.settings = [
        Settings { path: ".config/agos-test/h7.json", format: .Json, keep: true, value: j("{\"theme\":\"light\",\"list\":[3],\"added\":true}") },
        Settings { path: ".config/agos-test/h7-new.json", format: .Json, keep: true, value: j("{\"hello\":\"world\"}") },
    ]
    h
}' || return
  in_vm 'python3 - <<"PY"
import json, pathlib
data = json.loads((pathlib.Path.home() / ".config/agos-test/h7.json").read_text(encoding="utf-8"))
assert data["other"] == 2 and data["prog"] == "x" and data["theme"] == "light" and data["added"] is True
PY'
}

settings_merge_undo_restores() {
  in_vm '
    set -eu
    rm -f ~/.config/agos-test/h7-undo.json
    printf "{\"theme\": \"dark\", \"keep\": 7}\n" >~/.config/agos-test/h7-undo.json
  ' || return
  apply_home 'namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.settings = [
        Settings { path: ".config/agos-test/h7-undo.json", format: .Json, keep: true, value: j("{\"theme\":\"light\",\"extra\":1}") },
    ]
    h
}' || return
  in_vm '
    set -eu
    agos undo
    python3 - <<"PY"
import json, pathlib
data = json.loads((pathlib.Path.home() / ".config/agos-test/h7-undo.json").read_text(encoding="utf-8"))
assert data == {"theme": "dark", "keep": 7}, data
PY' || return

  # If the program changed our key before removal, keep the program edit.
  apply_home 'namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.settings = [
        Settings { path: ".config/agos-test/h7-undo.json", format: .Json, keep: true, value: j("{\"theme\":\"light\",\"extra\":1}") },
    ]
    h
}' || return
  in_vm 'python3 - <<"PY"
import json, pathlib
p = pathlib.Path.home() / ".config/agos-test/h7-undo.json"
d = json.loads(p.read_text(encoding="utf-8"))
d["theme"] = "solarized"
p.write_text(json.dumps(d), encoding="utf-8")
PY' || return
  apply_home 'namespace fleet
pub fn test_home() -> Home { empty_home() }' || return
  in_vm 'python3 - <<"PY"
import json, pathlib
d = json.loads((pathlib.Path.home() / ".config/agos-test/h7-undo.json").read_text(encoding="utf-8"))
assert d == {"theme": "solarized", "keep": 7}, d
PY'
}

settings_merge_broken_file() {
  local before status=0
  before=$(system)
  in_vm '
    set -eu
    mkdir -p ~/.config/agos-test/h7-dir.json
    printf "{not json" >~/.config/agos-test/h7-broken-new.json
  ' || return
  apply_home 'namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.settings = [
        Settings { path: ".config/agos-test/h7-broken-new.json", format: .Json, keep: true, value: j("{\"a\":1}") },
        Settings { path: ".config/agos-test/h7-dir.json", format: .Json, keep: true, value: j("{\"a\":1}") },
    ]
    h
}' >"$state/err" 2>&1 || status=$?
  [[ $status == 3 ]] || { cat "$state/err"; return 1; }
  grep -q '\.config/agos-test/h7-broken-new\.json' "$state/err" || return
  grep -q '\.config/agos-test/h7-dir\.json' "$state/err" || return
  [[ $(system) == "$before" ]] || return

  # A file that was already in the profile before and then broke only warns and lets apply proceed.
  in_vm 'printf "{\"k\":1}\n" >~/.config/agos-test/h7-pre.json' || return
  apply_home 'namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.settings = [
        Settings { path: ".config/agos-test/h7-pre.json", format: .Json, keep: true, value: j("{\"ours\":1}") },
    ]
    h
}' || return
  in_vm 'printf "{broken" >~/.config/agos-test/h7-pre.json' || return
  apply_home 'namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.files = [HomeFile { path: ".config/agos-test/h7-after", text: "ok\n", run: false }]
    h.settings = [
        Settings { path: ".config/agos-test/h7-pre.json", format: .Json, keep: true, value: j("{\"ours\":1}") },
    ]
    h
}' >"$state/err" 2>&1 || return
  grep -q '\.config/agos-test/h7-pre\.json' "$state/err" || return
  in_vm '[[ -L ~/.config/agos-test/h7-after && $(cat ~/.config/agos-test/h7-pre.json) == "{broken" ]] &&
    agos apply agos/config | grep -F "this config is live already"'
}

settings_merge_cut_repair() {
  local before
  in_vm 'printf "{\"theme\":\"dark\"}\n" >~/.config/agos-test/h7-cut.json' || return
  apply_home 'namespace fleet

priv fn j(text: str) -> std.json.Value { std.json.Value.parse(text) ?? .Null }

pub fn test_home() -> Home {
    let h = empty_home()
    h.settings = [
        Settings { path: ".config/agos-test/h7-cut.json", format: .Json, keep: true, value: j("{\"theme\":\"light\"}") },
    ]
    h
}' || return
  before=$(system)
  in_vm '
    set -eu
    later=$(mktemp -d)
    mkdir -p "$later/home/merge/.config/agos-test"
    ln -s /run/current-system/agos "$later/agos"
    printf "{\"theme\":\"blue\"}" >"$later/home/merge/.config/agos-test/h7-cut.json"
    agos-home link "$later"
  ' || return
  halt
  up "$(<"$state/vm")" && [[ $(system) == "$before" ]] &&
    in_vm 'python3 - <<"PY"
import json, pathlib
d = json.loads((pathlib.Path.home() / ".config/agos-test/h7-cut.json").read_text(encoding="utf-8"))
assert d == {"theme": "light"}, d
PY'
}

folder_contents_roundtrip() {
  rm -rf "$try"
  mkdir -p "$try"
  cp -r workspace.blood config schema compose "$try"
  local asset=$try/config/asset
  mkdir -p "$asset/empty"
  { printf '\x00\xffX'; printf '%200000s' '' | tr ' ' e; printf 'Y\n'; } >"$asset/raw.bin"
  printf '#!/bin/sh\necho folder-ok\n' >"$asset/run.sh"
  chmod 755 "$asset/run.sh"
  echo hello >"$asset/plain.txt"
  chmod 644 "$asset/plain.txt"
  ln -s plain.txt "$asset/link"
  cat >"$try/config/home_test.blood" <<'BLOOD'
namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.folders = [
        Folder { path: ".config/agos-test/asset", from: "asset" },
        Folder { path: ".config/agos-test/raw", from: "asset/raw.bin" },
    ]
    h
}
BLOOD
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  apply "$try" || return
  in_vm 'sudo agos apply agos/config' >/dev/null || return
  in_vm 'python3 - <<"PY"
import os, pathlib, subprocess
p = pathlib.Path.home() / ".config/agos-test/asset"
assert p.is_symlink(), "folder must be one symlink"
assert (p / "raw.bin").read_bytes() == b"\x00\xffX" + b"e" * 200000 + b"Y\n"
assert p.with_name("raw").is_symlink()
assert p.with_name("raw").read_bytes() == (p / "raw.bin").read_bytes()
assert os.access(p / "run.sh", os.X_OK)
assert subprocess.check_output([str(p / "run.sh")], text=True).strip() == "folder-ok"
assert not os.access(p / "plain.txt", os.X_OK)
assert (p / "empty").is_dir() and list((p / "empty").iterdir()) == []
assert (p / "link").is_symlink() and os.readlink(p / "link") == "plain.txt"
assert (p / "link").read_text(encoding="utf-8") == "hello\n"
PY' || return
  in_vm '
    set -eu
    store=$(realpath ~/.config/agos-test/asset)
    raw=$(realpath ~/.config/agos-test/raw)
    refs=$(nix-store --query --references "$(readlink /run/current-system)")
    grep -Fx "$store" <<<"$refs"
    grep -Fx "$raw" <<<"$refs"
    echo edited >agos/config/asset/plain.txt
    agos apply agos/config
    test "$(cat ~/.config/agos-test/asset/plain.txt)" = edited
    edited=$(realpath /run/current-system)
    unused=$(realpath ~/.config/agos-test/asset)
    test "$unused" != "$store"
    generation=$(readlink /nix/var/nix/profiles/system)
    generation=${generation#system-}
    mv agos/config/asset agos/saved-asset
    sudo agos apply /run/current-system/agos/config
    test "$(cat ~/.config/agos-test/asset/plain.txt)" = edited
    agos undo
    test "$(realpath ~/.config/agos-test/asset)" = "$store"
    test "$(cat ~/.config/agos-test/asset/plain.txt)" = hello
    # Collect these snapshots only. The VM also sees every unrelated path in the host store.
    sudo nix-env -p /nix/var/nix/profiles/system --delete-generations "${generation%-link}"
    for path in "$store" "$raw"; do
      if msg=$(nix-store --delete "$path" 2>&1); then echo "cleanup deleted $path"; exit 1; fi
      echo "$msg"
      grep -q "still alive" <<<"$msg"
    done
    nix-store --delete "$edited" "$unused"
    test ! -e "$unused"
    test -d "$store"
    test -f "$store/raw.bin"
    test -f "$raw"
  '
}

folder_refusals() {
  local before
  before=$(system)
  ! apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.folders = [Folder { path: ".config/agos-test/missing", from: "does-not-exist" }]
    h
}' >"$state/err" 2>&1 || return
  grep -q 'does-not-exist' "$state/err" || return
  [[ $(system) == "$before" ]] || return

  ! apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.folders = [Folder { path: ".config/agos-test/out", from: "../outside" }]
    h
}' >"$state/err" 2>&1 || return
  grep -q '\.\./outside' "$state/err" || return
  [[ $(system) == "$before" ]] || return

  rm -rf "$try"
  mkdir -p "$try"
  cp -r workspace.blood config schema compose "$try"
  mkdir -p "$try/config/esc"
  ln -s /etc/passwd "$try/config/esc/out"
  ln -s ../machines.blood "$try/config/esc/out-relative"
  ln -s nowhere "$try/config/dangling"
  ln -s cycle "$try/config/cycle"
  printf 'PRIVATE KEY-----' >"$try/config/private"
  cat >"$try/config/home_test.blood" <<'BLOOD'
namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.folders = [
        Folder { path: ".config/agos-test/esc", from: "esc" },
        Folder { path: ".config/agos-test/dangling", from: "dangling" },
        Folder { path: ".config/agos-test/cycle", from: "cycle" },
        Folder { path: ".config/agos-test/private", from: "private" },
        Folder { path: ".config/agos-test/pasted", from: "sample-PRIVATE KEY-----" },
    ]
    h
}
BLOOD
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  ! apply "$try" >"$state/err" 2>&1 || return
  local name
  for name in esc dangling cycle private; do
    grep -Fq "folder from \"$name\"" "$state/err" || { cat "$state/err"; return 1; }
  done
  grep -Fq "private key or token" "$state/err" || return
  grep -Fq ".config/agos-test/pasted" "$state/err" || return
  if grep -Fq "sample-PRIVATE KEY-----" "$state/err"; then echo "the diagnostic printed the secret"; return 1; fi
  [[ $(system) == "$before" ]]
}

shared_large_profile_fits() {
  rm -rf "$try"
  mkdir -p "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/big_test.blood" <<BLOOD
namespace fleet

pub fn shared_big() -> Home {
    let h = empty_home()
    h.files = [HomeFile { path: ".config/agos-test/big", text: "$(printf '%40000s' '' | tr ' ' a)", run: false }]
    h
}
BLOOD
  sed -i 's/pub fn machines()/pub fn first_machine()/' "$try/config/machines.blood"
  cat >>"$try/config/machines.blood" <<'BLOOD'

pub fn machines() -> Vec<Machine> {
    let fleet = first_machine()
    fleet[0].home = shared_big()
    for i in 1..4 {
        let other = fleet[0].clone()
        other.name = "box$i"
        other.home = shared_big()
        fleet.push(move other)
    }
    fleet
}
BLOOD
  apply "$try" || return
  in_vm 'agos evaluate agos/config' | jq -e 'length == 4'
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
  expect - "settings in JSON, YAML, TOML, INI and lines round-trip through real parsers (H6)" settings_formats_roundtrip
  expect H7 "merged JSON settings keep other keys, rights, exact numbers, and program edits" settings_merge_keeps_other_keys
  expect H7 "removing a merged key or undoing restores the old value and keeps program edits" settings_merge_undo_restores
  expect H7 "a broken file added by this change is refused, and one already in the profile is named" settings_merge_broken_file
  expect H7 "a power cut during a merged settings update is repaired by the next start" settings_merge_cut_repair
  expect H15 "a folder preserves arbitrary bytes, run bits, empty folders, and internal links after GC" folder_contents_roundtrip
  expect H15 "a missing folder, a path outside the config, and a link leading out are refused" folder_refusals
  expect H15 "four machines sharing a 40 kB profile evaluate and apply" shared_large_profile_fits
  timed "home profiles"
}
