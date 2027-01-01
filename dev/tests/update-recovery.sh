# shellcheck shell=bash disable=SC2034,SC2119,SC2154
# After an update: a release with a broken service, and one that could not be downloaded. dev/vm runs this.
# shellcheck source=dev/tests/update.bash
. dev/tests/update.bash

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

download_retries() {
  local before path status=0
  # Undo the broken service and put its failure record aside.
  in_vm 'bash -se' <<'SH' || return
agos undo
sudo mv /var/lib/agos/failed-release failed-service
sed -i 's|, services: \[Service { name: "old-only".*|, parts: [Part { nix: "extra-substituters = http://127.0.0.1:8099/cache?priority=50\\n" }]|' agos/config/machines.blood
agos apply agos/config
SH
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
  update >"$state/refused" || status=$?
  cat "$state/refused"
  echo "agos-update exited with $status"
  [[ $status == 3 && $(in_vm readlink /run/current-system) == "$before" ]] &&
    [[ $(in_vm realpath /nix/var/nix/profiles/system) == "$before" ]] &&
    grep -F "$path" "$state/refused" | grep -F 'nothing changed' &&
    in_vm "test ! -e $path && test ! -e /var/lib/agos/failed-release && mv nar web/cache/" &&
    update && [[ $(in_vm cat /etc/agos/version) == "$next" ]] &&
    in_vm 'grep -qx downloaded /run/current-system/tools/share/agos-test && sudo umount "$(realpath /run/current-system/agos/packages)"'
}

tests() {
  # Both tests begin on the new release.
  { publish "${built[1]}/secret" "vm=${built[0]}" && update; } >"$state/first" || { cat "$state/first"; echo "FAIL S2.4  the first update"; failed=1; }
  expect - "a release with a broken service waits for the next release" bad_release_waits
  expect - "a release installs on the next update after a failed download" download_retries
  timed "rollback"
}
