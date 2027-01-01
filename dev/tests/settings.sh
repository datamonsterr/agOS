# shellcheck shell=bash disable=SC2154
# Settings and folders in a real VM. dev/vm runs this.
# shellcheck source=dev/tests/home.bash
. dev/tests/home.bash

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

settings_example() {
  local example
  example=$(sed -n '/^### Settings$/,/^```$/p' docs/src/content/docs/reference/config-schema.md |
    sed '1,/^```blood$/d; $d') || return
  in_vm 'mkdir -p ~/.config/editor && echo "{\"font\":{\"size\":14}}" >~/.config/editor/preferences.json' || return
  apply_home "$example
pub fn test_home() -> Home { editor_home() }" || return
  in_vm 'jq -e ". == {\"theme\":\"dark\",\"font\":{\"family\":\"Monospace\",\"size\":14}}" ~/.config/editor/preferences.json'
}

settings_npm() {
  in_vm '
    set -eu
    mkdir -p ~/.config/agos-test/npm
    cd ~/.config/agos-test/npm
    echo "{}" >package.json
    npm pkg set config.theme=dark
  ' || return
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.settings = [
        Settings {
            path: ".config/agos-test/npm/package.json"
            format: .Json
            keep: true
            value: std.json.Value.parse("{\"config\":{\"theme\":\"light\"}}") ?? .Null
        },
    ]
    h
}' || return
  in_vm '
    set -euo pipefail
    cd ~/.config/agos-test/npm
    npm pkg get config | jq -e ".theme == \"light\""
    npm pkg set config.size=large
    agos undo
    npm pkg get config | jq -e ". == {\"theme\":\"dark\",\"size\":\"large\"}"
  '
}

settings_merge_on_boot() {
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

settings_folder_undo() {
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  # The old snapshot already has a subfolder where the new profile will write.
  mkdir -p "$try/config/tool/sub"
  echo original >"$try/config/tool/sub/prefs"
  cat >"$try/config/home_test.blood" <<'BLOOD'
namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.folders = [Folder { path: "tool", from: "tool" }]
    h
}
BLOOD
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  apply "$try" || return
  in_vm '[[ -L tool && $(cat tool/sub/prefs) == original ]]' || return
  apply_home 'namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.settings = [
        Settings { path: "tool/sub/prefs", format: .Json, keep: true, value: std.json.Value.parse("{\"theme\":1}") ?? .Null },
    ]
    h
}' || return
  in_vm '
    set -eu
    [[ ! -L tool ]]
    jq -e ".theme == 1" tool/sub/prefs
    agos undo
    [[ -L tool && $(cat tool/sub/prefs) == original ]]
    agos-home check /run/current-system
    agos apply /run/current-system/agos/config
  '
}

folder_contents_roundtrip() {
  rm -rf "$try"
  mkdir -p "$try"
  cp -r workspace.blood config schema compose "$try"
  local asset=$try/config/asset
  mkdir -p "$asset/empty" "$try/config/Night Owl"
  echo dark >"$try/config/Night Owl/Café.txt"
  # Programs that read PEM files have the marker in their binary.
  { printf '\x00\xffX'; printf '%200000s' '' | tr ' ' e; printf 'Y PRIVATE KEY-----\n'; } >"$asset/raw.bin"
  printf '\0-----BEGIN %s-----\n%064d\n' 'PRIVATE KEY' 1 >"$asset/partial.bin"
  printf '\0sk-%020d\n' 1 >"$asset/token.bin"
  printf '#!/bin/sh\necho folder-ok\n' >"$asset/run.sh"
  chmod 755 "$asset/run.sh"
  echo hello >"$asset/plain.txt"
  printf 'task-%020d Cafésk-%020d\n' 1 2 >"$asset/words.txt"
  chmod 644 "$asset/plain.txt"
  ln -s plain.txt "$asset/link"
  cat >"$try/config/home_test.blood" <<'BLOOD'
namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.folders = [
        Folder { path: ".config/agos-test/asset", from: "asset" },
        Folder { path: ".config/agos-test/raw", from: "asset/raw.bin" },
        Folder { path: ".config/agos-test/theme", from: "Night Owl" },
        Folder { path: ".config/agos-test/colour", from: "Night Owl/Café.txt" },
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
assert (p / "raw.bin").read_bytes() == b"\x00\xffX" + b"e" * 200000 + b"Y PRIVATE KEY-----\n"
assert (p / "partial.bin").read_bytes() == b"\x00-----BEGIN " + b"PRIVATE KEY-----\n" + b"%064d\n" % 1
assert (p / "token.bin").read_bytes() == b"\x00sk-%020d\n" % 1
assert p.with_name("raw").is_symlink()
assert p.with_name("raw").read_bytes() == (p / "raw.bin").read_bytes()
assert (p.with_name("theme") / "Café.txt").read_text() == "dark\n"
assert p.with_name("colour").read_text() == "dark\n"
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

large_text() {
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  head -c 96M /dev/zero | tr '\0' x >"$try/config/dictionary"
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  cat >"$try/config/home_test.blood" <<'BLOOD'
namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.folders = [Folder { path: ".config/agos-test/words", from: "dictionary" }]
    h
}
BLOOD
  apply "$try" || return
  in_vm '
    set -eu
    cmp agos/config/dictionary ~/.config/agos-test/words
    start=${EPOCHREALTIME/./}
    agos apply agos/config
    ms=$(((${EPOCHREALTIME/./} - start) / 1000))
    echo "--    agos apply with 96 MiB of text: $ms ms"
    ((ms <= 20 * '"${AGOS_TIME_PERCENT:-100}"'))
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
  printf '%9000sPRIVATE KEY-----' '' >"$try/config/private"
  printf '\0-----BEGIN %s-----\r\n%064d\r\n%064d\r\n' 'OPENSSH PRIVATE KEY' 1 2 >"$try/config/binary-key"
  printf 'task-list%9000s»ghp_%020d' '' 1 >"$try/config/token"
  cat >"$try/config/home_test.blood" <<'BLOOD'
namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.folders = [
        Folder { path: ".config/agos-test/esc", from: "esc" },
        Folder { path: ".config/agos-test/dangling", from: "dangling" },
        Folder { path: ".config/agos-test/cycle", from: "cycle" },
        Folder { path: ".config/agos-test/private", from: "private" },
        Folder { path: ".config/agos-test/binary-key", from: "binary-key" },
        Folder { path: ".config/agos-test/token", from: "token" },
        Folder { path: ".config/agos-test/pasted", from: "sample-PRIVATE KEY-----" },
    ]
    h
}
BLOOD
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  ! apply "$try" >"$state/err" 2>&1 || return
  local name
  for name in esc dangling cycle private binary-key token; do
    grep -Fq "folder from \"$name\"" "$state/err" || { cat "$state/err"; return 1; }
  done
  grep -Fq "binary-key: remove the private key or token" "$state/err" || return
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
  expect - "settings in JSON, YAML, TOML, INI and lines round-trip through real parsers (H6)" settings_formats_roundtrip
  expect H7 "merged JSON settings keep other keys, rights, exact numbers, and program edits" settings_merge_keeps_other_keys
  expect H7 "removing a merged key or undoing restores the old value and keeps program edits" settings_merge_undo_restores
  expect H7 "a broken file added by this change is refused, and one already in the profile is named" settings_merge_broken_file
  expect H7 "the settings example in the reference keeps the editor's font size" settings_example
  expect H7 "npm sees the profile setting and its own edit survives undo" settings_npm
  expect H7 "a restart reapplies the settings of the booted system" settings_merge_on_boot
  expect H7 "undo restores a folder link after a writable setting inside it" settings_folder_undo
  expect H15 "a folder preserves arbitrary bytes, run bits, empty folders, and internal links after GC" folder_contents_roundtrip
  expect H15 "a 96 MiB text file matches byte for byte and reapplies in at most 2 s (S3.1)" large_text
  expect H15 "invalid folder paths and links, text secrets, and PEM blocks in binary files are refused" folder_refusals
  expect H15 "four machines sharing a 40 kB profile evaluate and apply" shared_large_profile_fits
  timed "settings and folders"
}
