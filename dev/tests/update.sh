# shellcheck shell=bash disable=SC2034,SC2154
# A new release: the machine gets its finished base system, looks who signed it, and keeps the config.
# dev/vm runs this.
builds=(dev-next dev-release-key)
next=9.9.9

# Makes a release where the updater of the VM looks, signed with this key.
publish() { pack "$@" && send; } # KEY_FILE NAME=SYSTEM
pack() {
  local web=$state/web
  rm -rf "$web"
  mkdir -p "$web/latest/download" "$web/download/v$next"
  echo "$next" >"$web/latest/download/version.txt"
  ZSTD_CLEVEL=1 setup/pack.sh "$1" "$web/download/v$next/agos.tar.zst" "$2"
}
send() {
  du -m "$state/web/download"/*/* && tar -C "$state/web" -c . | in_vm 'rm -rf ~/web && mkdir ~/web && tar -C ~/web -x'
}
update() {
  in_vm '{ python3 -m http.server 8099 --bind 127.0.0.1 --directory ~/web >/dev/null 2>&1 & }
    for _ in $(seq 50); do curl -fsS -o /dev/null http://127.0.0.1:8099/ 2>/dev/null && break; sleep 0.1; done
    sudo AGOS_RELEASES=http://127.0.0.1:8099 NIX_CONFIG="'"${1:-}"'" agos-update; r=$?; kill %1; exit $r' 2>&1
}
stranger_is_refused() {
  local before
  before=$(in_vm readlink /run/current-system)
  nix key generate-secret --key-name agos-test-1 >"$state/stranger"
  publish "$state/stranger" "vm=${built[0]}" && ! update >"$state/refused" && cat "$state/refused" && grep "not signed by any" "$state/refused" &&
    [[ $(in_vm readlink /run/current-system) == "$before" ]] && ! in_vm test -e /var/lib/agos/failed-release
}
new_release_is_installed() {
  # Only machines from the installer have firmware of ours.
  publish "${built[1]}/secret" "vm=${built[0]}" && [[ ! -e $state/web/download/v$next/firmware.tar.zst ]] && update && [[ $(in_vm cat /etc/agos/version) == "$next" ]] &&
    [[ $(in_vm readlink /run/current-system/base) == "${built[0]}" ]] &&
    # Its config is the same, and no program has read Nix code.
    in_vm 'claude --version && cmp /run/current-system/agos/config/machines.blood ~/agos/config/machines.blood &&
      ! ls -d /var/tmp/agos-update.* && ! sudo ls /root/.cache/nix | grep -E "eval|fetcher|tarball"'
}
# An update runs the whole switch of NixOS, and an edit does not.
box() { in_vm "agos box --name stays run -- $1"; }
box_goes_on() { box 'cat /tmp/mark' | grep "from before"; }
newest_release_is_kept() { update | grep "$next is the newest"; }

update_retries() {
  # The release reuses the running config. Replace one of its links after applying that config.
  local before status=0
  in_vm 'bash -se' <<'SH' || return
agos undo
sed -i '0,/open_ports: .*/s//&, home: profile()/' agos/config/machines.blood
cat >>agos/config/machines.blood <<'BLOOD'

pub fn profile() -> Home {
    let h = empty_home()
    h.files = [HomeFile { path: ".config/agos-test/release", text: "updated", run: false }]
    h
}
BLOOD
agos apply agos/config
test -L .config/agos-test/release
unlink .config/agos-test/release
echo mine >.config/agos-test/release
SH
  before=$(in_vm readlink /run/current-system)
  update >"$state/refused" || status=$?
  cat "$state/refused"
  [[ $status == 3 && $(in_vm readlink /run/current-system) == "$before" ]] &&
    grep -Fq '.config/agos-test/release' "$state/refused" &&
    in_vm '[[ ! -e /var/lib/agos/failed-release && $(cat .config/agos-test/release) == mine ]] &&
      mv .config/agos-test/release .config/agos-test/mine-saved && chmod 500 .config/agos-test' || return
  status=0
  update >"$state/refused" || status=$?
  cat "$state/refused"
  in_vm 'chmod 700 .config/agos-test && test ! -e /var/lib/agos/failed-release' &&
    [[ $status == 3 && $(in_vm readlink /run/current-system) == "$before" ]] &&
    grep -Fq '.config/agos-test' "$state/refused" &&
    update && [[ $(in_vm cat /etc/agos/version) == "$next" ]] &&
    in_vm '[[ -L .config/agos-test/release && $(cat .config/agos-test/release) == updated && $(cat .config/agos-test/mine-saved) == mine ]]'
}

download_retries() {
  local before path status=0 cache='substituters = http://127.0.0.1:8099/cache'
  # Undo the broken service and put its failure record aside.
  in_vm 'agos undo && sudo mv /var/lib/agos/failed-release failed-service' || return
  before=$(in_vm readlink /run/current-system)
  # Give git one more output in the release index. The cache lists it but cannot serve it yet.
  path=$(in_vm 'bash -se' <<'SH'
mkdir -p extra/share
echo downloaded >extra/share/agos-test
path=$(nix store add --store "file://$HOME/web/cache" extra)
mv web/cache/nar .
index=$(realpath /run/current-system/agos/packages)
sed "s|^git\t|git\t$path |" "$index" >packages
sudo mount --bind packages "$index"
echo "$path"
SH
  ) || return
  update "$cache" >"$state/refused" || status=$?
  cat "$state/refused"
  echo "agos-update exited with $status"
  [[ $status == 3 && $(in_vm readlink /run/current-system) == "$before" ]] &&
    [[ $(in_vm realpath /nix/var/nix/profiles/system) == "$before" ]] &&
    grep -F "$path" "$state/refused" | grep -F 'nothing changed' &&
    in_vm "test ! -e $path && test ! -e /var/lib/agos/failed-release && mv nar web/cache/" &&
    update "$cache" && [[ $(in_vm cat /etc/agos/version) == "$next" ]] &&
    in_vm 'grep -qx downloaded /run/current-system/tools/share/agos-test && sudo umount "$(realpath /run/current-system/agos/packages)"'
}

bad_release_waits() {
  # An unchanged service keeps running across the switch. Fail as soon as the new base is live.
  local before
  in_vm 'bash -se' <<'SH' || return
agos undo
sed -i '0,/open_ports: .*/s//&, services: [Service { name: "old-only", run: "until grep -Fqx 9.9.9 \/etc\/agos\/version; do sleep 0.05; done; exit 1" }]/' agos/config/machines.blood
agos apply agos/config
SH
  before=$(in_vm readlink /run/current-system)
  if update >"$state/refused"; then cat "$state/refused"; return 1; fi
  cat "$state/refused"
  grep -q 'old-only' "$state/refused" &&
    [[ $(in_vm readlink /run/current-system) == "$before" && $(in_vm cat /var/lib/agos/failed-release) == "$next" ]] &&
    update | grep 'failed on this machine before'
}

tests() {
  expect S2.4 "a release with the signature of somebody else is refused" stranger_is_refused
  box 'sh -c "echo from before >/tmp/mark"' || { echo "FAIL S8.6  a box starts"; failed=1; }
  expect S2.4 "a new release is installed, and the config stays" new_release_is_installed
  expect S8.6 "an update ends no box" box_goes_on
  timed "update"
  expect - "the newest release stays (S9.2)" newest_release_is_kept
  expect H2 "a release blocked by a home file works on the next update" update_retries
  expect - "a release with a broken service waits for the next release" bad_release_waits
  expect - "a release installs on the next update after a failed download" download_retries
  timed "retry and rollback"
}
