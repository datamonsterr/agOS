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
    sudo AGOS_RELEASES=http://127.0.0.1:8099 agos-update; r=$?; kill %1; exit $r' 2>&1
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
newest_release_is_kept() { update | grep "$next is the newest"; }

tests() {
  expect S2.4 "a release with the signature of somebody else is refused" stranger_is_refused
  expect S2.4 "a new release is installed, and the config stays" new_release_is_installed
  timed "update"
  expect - "the newest release stays (S9.2)" newest_release_is_kept
}
