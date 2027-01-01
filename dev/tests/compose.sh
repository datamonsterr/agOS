# shellcheck shell=bash disable=SC2034,SC2154
# Blood builds the system: a config goes live, wrong ones change nothing, and undo goes back. dev/vm
# runs this.
system() { in_vm readlink /run/current-system; }
default() { in_vm realpath /nix/var/nix/profiles/system; }

# Makes a config with these packages live. The list is Blood code.
try=$state/try
packages() {
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  sed -i "0,/packages: .*/s||packages: $1|" "$try/config/machines.blood"
  apply "$try"
}
tool_is_live() { packages '["hello", "git"]' && in_vm 'hello && git --version && ! type -P rg'; }
new_package_is_downloaded() {
  in_vm '! type -P figlet' && packages '["hello", "git", "figlet"]' && in_vm 'figlet agOS'
}
# Only its maker may give it away, so it is not in the cache. The VM has it already, so Nix gets it once
# more with the recipe that "agos apply" uses, and compares.
claude_comes_from_its_maker() {
  in_vm 'file=$(awk -F "\t" "\$1 == \"claude-code\" { print \$2 }" /run/current-system/agos/packages)
    recipe=$(readlink -e "/run/current-system/agos/downloads/${file##*/}") && echo "$recipe" &&
    sudo nix-store --realise --check "$recipe" && "$file" --version && [[ ! -e ~/.local/bin/claude ]]'
}
# A program that only its maker has, a copy that nobody has, and a maker who writes down who asks. Nix's own download
# must never run in the process that also copies: now and then it would hang, see agos/apply.sh.
maker() {
  in_vm 'bash -se' <<'SH'
set -euo pipefail
mkdir -p maker/files maker/downloads
cd maker
printf '#!/bin/sh\necho from its maker\n' >good
cp good program && chmod 755 program
cat >serve.py <<'PY'
import glob, http.server, subprocess

class Maker(http.server.SimpleHTTPRequestHandler):
    def do_GET(self):
        with open("asked", "a") as log:
            print("GET", self.path, file=log)
            for file in glob.glob("/proc/[0-9]*/cmdline"):
                try:
                    words = open(file, "rb").read().decode().split("\0")
                except OSError:
                    continue
                if words[0].endswith("nix-store"):
                    print(*words, file=log)
            copied = subprocess.run(["/run/current-system/sw/bin/nix-store", "--check-validity", *open("copies").read().split()])
            print("copies", "missing" if copied.returncode else "there", file=log)
        super().do_GET()

http.server.ThreadingHTTPServer(("127.0.0.1", 8097), lambda *a: Maker(*a, directory="files")).serve_forever()
PY
base=$(readlink /run/current-system/base || readlink /run/current-system)
# The config has no Python at this moment, but the store does.
python=$(awk -F '\t' '$1 == "python3" { print $2 }' "$base/agos/packages")
awk -F '\t' '$1 == "sl" || $1 == "strace" { print $2 }' "$base/agos/packages" >copies
# It could be a cache too, and then it sees who asks.
echo "StoreDir: /nix/store" >files/nix-cache-info
systemd-run --quiet --user --unit=maker --working-directory="$PWD" "${python%% *}/bin/python3" serve.py
recipe=$(nix-instantiate --add-root recipe --expr "import <nix/fetchurl.nix> {
  name = \"own-tool\"; url = \"http://127.0.0.1:8097/own-tool\"; hash = \"$(nix hash path program)\"; executable = true; }")
recipe=$(readlink -f "$recipe")
own=$(nix-store --query --outputs "$recipe")
cp -P "$base"/agos/downloads/* downloads/
ln -s "$recipe" "downloads/${own##*/}"
{
  cat "$base/agos/packages"
  printf 'own-tool\t%s\town-tool\n' "$own"
  printf 'no-copy\t/nix/store/%032d-no-copy\t\n' 0
} | LC_ALL=C sort -t $'\t' -k 1,1 >packages
sudo mount --bind packages "$(realpath "$base/agos/packages")"
sudo mount --bind downloads "$(realpath "$base/agos/downloads")"
SH
}
# A failed download of one kind or the other says what is missing, and the machine stays as it was.
refused_download() { # PACKAGES, WHAT IT SAYS
  local before
  before=$(system)
  if packages "$1" >"$state/err" 2>&1; then cat "$state/err"; return 1; fi
  cat "$state/err"
  grep -E "$2" "$state/err" && [[ $(system) == "$before" && $(default) == "$before" ]]
}
missing_copy_is_refused() {
  refused_download '["hello", "git", "no-copy", "own-tool"]' 'could not download .*-no-copy, nothing changed' &&
    ! grep 'could not download .*-own-tool' "$state/err" && in_vm '[[ ! -e maker/asked ]]'
}
# A cleanup can remove a live program after "agos apply" looked. Here the live tools link to one that is not there. Its
# recipe would get another program, and must not run: this process may ask a cache.
vanished_program_is_refused() {
  local status=0
  in_vm 'mkdir maker/bin && cp -P /run/current-system/tools/bin/* maker/bin/ &&
    path=$(awk -F "\t" "\$1 == \"no-copy\" { print \$2 }" maker/packages) && ln -s "$path" maker/bin/no-copy &&
    ln -s "$(readlink -e maker/recipe)" "maker/downloads/${path##*/}" &&
    realpath /run/current-system/tools/bin >maker/tools && sudo mount --bind maker/bin "$(<maker/tools)"' || return
  missing_copy_is_refused && in_vm 'agos apply agos/config; [[ $? == 3 ]]' || status=1
  # Not where the tools are now: a switch that must not happen would leave the mount.
  in_vm 'sudo umount "$(<maker/tools)" && rm maker/downloads/*-no-copy' && return "$status"
}
maker_cache='Part { nix: "extra-substituters = http://127.0.0.1:8097?priority=50" }'
missing_download_is_refused() {
  refused_download '["hello", "git", "own-tool"], parts: ['"$maker_cache"']' 'could not download .*-own-tool, nothing changed' &&
    in_vm '[[ -s maker/asked ]]'
}
# Who asks a cache has a thread for it, and then the fork of the download could hang again. The first process may ask.
download_asks_no_cache() {
  in_vm 'rm -f maker/asked
    ! sudo agos-apply agos/config && cat maker/asked &&
    grep "^GET /own-tool" maker/asked &&
    awk "/^GET/ { cache = /nix-cache-info|narinfo/ } /-own-tool\.drv/ { seen = 1; if (cache) asks = 1 } END { exit asks || !seen }" maker/asked'
}
wrong_download_is_refused() {
  in_vm 'echo something else >maker/files/own-tool' && refused_download '["hello", "git", "own-tool"]' 'hash mismatch'
}
maker_tools='["hello", "git", "sl", "strace", "own-tool"]'
# "sl" is not on the machine yet, so Nix copies it and what it needs. The live config names the program in a comment,
# and that does not make it live.
own_process_for_downloads() {
  local own
  own=$(in_vm 'awk -F "\t" "\$1 == \"own-tool\" { print \$2 }" maker/packages') &&
    packages "[\"hello\", \"git\"] // $own" && in_vm "grep -rF $own /run/current-system/agos/config" || return
  in_vm "! nix-store --check-validity '$own' 2>/dev/null &&
    cp maker/good maker/files/own-tool && rm -f maker/asked && ! type -P sl" &&
    packages "$maker_tools, parts: [Part { nix: \"max-jobs = 0\" }]" &&
    in_vm '[[ $(nix config show max-jobs) == 0 ]] &&
      cat maker/asked && type -P sl && own-tool | grep "from its maker" && grep -- "-own-tool.drv" maker/asked &&
      grep -x "copies there" maker/asked && ! grep -- "-sl-" maker/asked && ! grep -x "copies missing" maker/asked'
}
# One process more would make each edit slower, and so would a question to a cache.
no_process_without_download() {
  in_vm 'nix config show substituters | grep -Fq "http://127.0.0.1:8097?priority=50" &&
    rm -f maker/asked &&
    sudo strace -f -s 4096 -qq -e trace=execve -o maker/trace agos-apply agos/config && [[ ! -e maker/asked ]]' &&
    in_vm 'grep -E "execve\(.*/nix-store\".*--realise" maker/trace | grep -v ENOENT' >"$state/realise" || return
  cat "$state/realise"
  [[ $(wc -l <"$state/realise") == 1 ]] && grep -- '-own-tool"' "$state/realise" && ! grep '\.drv' "$state/realise"
}
no_process_for_a_tool() {
  # Add the cache after the copies. The copy process may ask for nix-cache-info.
  packages "$maker_tools, parts: [$maker_cache]" && no_process_without_download
}
no_process_for_a_service() {
  packages '["hello", "git", "strace"], parts: ['"$maker_cache"'], services: [Service { name: "own", run: "own-tool; exec sleep infinity", packages: ["own-tool"] }]' &&
    in_vm '! type -P own-tool' && no_process_without_download
}
# Another order is another system, and everything for it is here.
applies_without_network() {
  local before status=0
  before=$(system)
  in_vm 'ip route show default >maker/route && systemctl --user stop maker && sudo ip route del default &&
    ! ip route get 1.1.1.1' || return
  packages '["own-tool", "strace", "sl", "git", "hello"]' || status=1
  in_vm 'sudo ip route add $(<maker/route)' || return
  echo "$before $(system)"
  [[ $status == 0 && $(system) != "$before" ]] && in_vm own-tool
}
# Also after a test that failed, or only half of maker().
maker_is_gone() {
  in_vm 'systemctl --user stop maker
    [[ ! -s maker/route || -n $(ip route show default) ]] || sudo ip route add $(<maker/route)
    base=$(readlink /run/current-system/base || readlink /run/current-system)
    for at in packages downloads; do
      at=$(realpath "$base/agos/$at")
      ! findmnt --mountpoint "$at" || sudo umount "$at"
    done
    rm -rf maker'
  packages '["hello", "git"]' && in_vm 'ip route show default | grep . && [[ ! -e maker ]] &&
    ! systemctl --user is-active maker && ! findmnt --raw --noheadings --output TARGET | grep -E "agos-(packages|downloads)$"'
}
same_config_does_nothing() { packages '["hello", "git"]' | grep "live already"; }
undo_is_fast() {
  packages '["hello", "git", "jq"]' || return
  local before after
  before=$(system)
  undo_within 1 || return
  after=$(system)
  echo "$before -> $after"
  [[ $after != "$before" && $after == "$(default)" ]] && in_vm 'hello && ! type -P jq'
}
undo_goes_back_in_steps() {
  local first
  first=$(system)
  # What an undo left is not a step: from "jq" we go back to the first one, and not to "fd".
  packages '["fd"]' && in_vm agos undo && packages '["jq"]' && in_vm agos undo && [[ $(system) == "$first" ]]
}
# The one who applies goes on with their work in the same folder.
folder_stays_mine() {
  in_vm 'cd agos/config && echo "// an edit" >>machines.blood && agos apply && echo "// one more" >>machines.blood && blood check &&
    find ~/agos ~/.cache ! -user agent' >"$state/mine" || return
  cat "$state/mine"
  ! grep "^/" "$state/mine"
}
# "halt" is a power cut: QEMU ends at once, and what is not on the disk is lost.
survives_restart() {
  local before boot
  before=$(system)
  boot=$(in_vm cat /proc/sys/kernel/random/boot_id)
  halt
  up "$(<"$state/vm")" && echo "$before $(system)" && [[ $(system) == "$before" ]] && in_vm hello &&
    [[ $(in_vm cat /proc/sys/kernel/random/boot_id) != "$boot" ]]
}
unknown_tool_is_refused() {
  local before
  before=$(system)
  ! packages '["ripgrap", "python"]' 2>"$state/err" && cat "$state/err" && grep '"ripgrap", did you mean ripgrep' "$state/err" &&
    grep '"python", did you mean python3' "$state/err" && [[ $(system) == "$before" && $(default) == "$before" ]]
}
# One edit fixes all of it, so one run must say all of it: what the schema finds, and what the index finds.
all_problems_at_once() {
  local before
  packages '["hello", "git"]' >/dev/null || return
  before=$(system)
  sed -i 's/open_ports: .*/open_ports: [22]/; 0,/packages: .*/s//packages: ["ripgrap"]/' "$try/config/machines.blood"
  ! apply "$try" 2>"$state/err" && cat "$state/err" && grep "port 22 must be" "$state/err" && grep '"ripgrap", did you mean' "$state/err" &&
    [[ $(system) == "$before" && $(default) == "$before" ]]
}
broken_config_is_refused() {
  local before
  before=$(system)
  ! packages '[7]' 2>"$state/err" && grep type_mismatch "$state/err" && [[ $(system) == "$before" ]]
}
base_setting_is_refused() {
  sed -i 's/watchdog_secs: 0/watchdog_secs: 30/' "$try/config/machines.blood" && ! apply "$try" 2>"$state/err" && grep 'watchdog_secs is part of the base' "$state/err"
}
boot_menu_names_the_profile() {
  in_vm 'sudo grep -m 1 -o "init=[^ ]*" /boot/grub/grub.cfg' | grep -x init=/nix/var/nix/profiles/system/init
}

tests() {
  expect U1 "a tool in the config is live, and one that is not there is gone (S3.1)" tool_is_live
  expect - "the same config again does nothing (S3.1)" same_config_does_nothing
  expect - "agos apply leaves no file of root in the folder" folder_stays_mine
  expect - "a package that the machine does not have is downloaded (S3.8)" new_package_is_downloaded
  expect S2.2 "Claude Code is downloaded from its maker" claude_comes_from_its_maker
  expect - "a program from its maker, and a package that no cache has" maker
  expect - "a package that the cache does not have changes nothing" missing_copy_is_refused
  expect - "a live program that a cleanup removed changes nothing, and its recipe does not run" vanished_program_is_refused
  expect - "a download that its maker does not have changes nothing" missing_download_is_refused
  expect - "a download from its maker asks no cache" download_asks_no_cache
  expect - "a download with another hash changes nothing" wrong_download_is_refused
  expect - "a download from its maker has its own process after the copies, even with max-jobs = 0" own_process_for_downloads
  expect - "an apply without a download starts no process for it" no_process_for_a_tool
  expect - "nor for a program that only a service uses" no_process_for_a_service
  expect - "a config goes live without the network when everything is there" applies_without_network
  expect - "the maker is gone, and the normal packages are back" maker_is_gone
  expect S3.3 "undo takes 1 s or less" undo_is_fast
  expect S3.3 "undo goes back step by step" undo_goes_back_in_steps
  expect S3.2 "a package that does not exist is refused, with the closest names" unknown_tool_is_refused
  expect S1.3 "a config with two mistakes says both" all_problems_at_once
  expect - "a config with a wrong type changes nothing (S3.9)" broken_config_is_refused
  packages '["hello", "git"]' >/dev/null || { echo "FAIL -     a good config after the bad ones"; failed=1; }
  expect - "a setting that needs a new base is refused, and not lost" base_setting_is_refused
  timed "apply and undo"
  expect S3.3 "the boot menu starts the default system" boot_menu_names_the_profile
  { packages '["hello", "git", "fd"]' && in_vm agos undo; } >/dev/null || { echo "FAIL -     an undo before the power cut"; failed=1; }
  expect S3.3 "undo survives a power cut right after it" survives_restart
}
