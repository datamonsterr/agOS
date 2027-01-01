# shellcheck shell=bash disable=SC2034,SC2119,SC2154
# A new release: the machine gets its finished base system, looks who signed it, and keeps the config.
# dev/vm runs this.
# shellcheck source=dev/tests/update.bash
. dev/tests/update.bash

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

tests() {
  expect S2.4 "a release with the signature of somebody else is refused" stranger_is_refused
  box 'sh -c "echo from before >/tmp/mark"' || { echo "FAIL S8.6  a box starts"; failed=1; }
  expect S2.4 "a new release is installed, and the config stays" new_release_is_installed
  expect S8.6 "an update ends no box" box_goes_on
  timed "update"
  expect - "the newest release stays (S9.2)" newest_release_is_kept
  expect H2 "a release blocked by a home file works on the next update" update_retries
  timed "retry"
}
