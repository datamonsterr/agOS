# shellcheck shell=bash disable=SC2154
# Folders of a home profile in a real VM. settings.sh has the settings. dev/vm runs this.
# shellcheck source=dev/tests/home.bash
. dev/tests/home.bash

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
  expect H7 "undo restores a folder link after a writable setting inside it" settings_folder_undo
  expect H15 "a folder preserves arbitrary bytes, run bits, empty folders, and internal links after GC" folder_contents_roundtrip
  expect H15 "a 96 MiB text file matches byte for byte and reapplies in at most 2 s (S3.1)" large_text
  expect H15 "invalid folder paths and links, text secrets, and PEM blocks in binary files are refused" folder_refusals
  expect H15 "four machines sharing a 40 kB profile evaluate and apply" shared_large_profile_fits
  timed "folders"
}
