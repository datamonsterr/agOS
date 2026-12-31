# shellcheck shell=bash disable=SC2034,SC2154
# A new machine: it starts, it is made for agents, and a bad change goes back. dev/vm runs this.
builds=(dev-good dev-lockout)

activate() { in_vm sudo systemd-run --quiet --wait --collect --pipe agos-activate "$1"; }
base_is_small() {
  in_vm 'base=$(readlink /run/current-system/base)
    size=$(($(nix path-info -S "$base" | awk "{ print \$2 }") / 1000000)); echo "$size MB. The biggest parts, in MB:"
    nix path-info -rs "$base" | awk "{ printf \"%5d %s\n\", \$2 / 1000000, substr(\$1, 45) }" | sort -rn | sed 15q
    ((size > 500 && size <= 1800))'
}
good_system_stays() { activate "${built[0]}" && in_vm test -e /etc/agos/good; }
undo_works() { undo_within 5 && ! in_vm test -e /etc/agos/good; }
lockout_goes_back() {
  # The caller goes away in the middle, as it does when the new system cuts its connection.
  timeout 1 "$0" ssh sudo agos-activate "${built[1]}" || true
  local start=$SECONDS
  sleep 2
  while ((SECONDS - start < 90)); do
    # The lock is free when agos-activate has finished.
    if in_vm 'sudo flock /run/agos-activate.lock readlink /run/current-system; tail -n 3 /run/agos-activate.log' >"$state/now" 2>/dev/null; then break; fi
    sleep 0.5
  done
  cat "$state/now"
  [[ $(head -n 1 "$state/now") == "$base" ]] && in_vm "sudo grep -q FAIL /run/agos-activate.log"
}
newest_release_is_kept() {
  in_vm 'd=$(mktemp -d) && mkdir -p $d/repos/datamonsterr/agOS/releases &&
    echo "{\"tag_name\": \"v$(cat /etc/agos/version)\"}" >$d/repos/datamonsterr/agOS/releases/latest &&
    { python3 -m http.server 8099 --bind 127.0.0.1 --directory $d >/dev/null 2>&1 & } &&
    sleep 1; AGOS_API=http://127.0.0.1:8099 agos-update; r=$?; kill %1; exit $r' | grep 'is the newest'
}

many_checks_in_a_row() { in_vm 'for i in 1 2 3; do agos-check --all || exit; done'; }

package_is_found() {
  # A word with more results than one screen has, and one with none.
  in_vm 'agos search rg >found 2>more; cat found more; ! agos search no-such-package 2>/dev/null &&
    [[ $(head -n 1 found) =~ ^ripgrep\ +rg$ && $(wc -l <found) == 20 ]] && grep "and [0-9]* more" more && rm found more'
}

tests() {
  in_vm agos-check --all || failed=1
  timed "check"
  within S1.1 45 "boot and check a new VM"
  base=$(in_vm readlink /run/current-system)
  know "${built[@]}"
  expect - "agos-check passes many times in a row" many_checks_in_a_row
  expect S2.6 "the base system takes 1.8 GB or less" base_is_small
  expect - "agos search finds a package by its program" package_is_found
  # Parts of criteria that are not complete yet. dev/goals counts only an ID.
  expect - "a good system stays (S5.1)" good_system_stays
  expect S3.3 "undo of a new base system takes 5 s or less" undo_works
  expect - "a system that locks you out goes back, also when nobody listens (S5.1)" lockout_goes_back
  expect - "the updater leaves the newest release alone (S9.2)" newest_release_is_kept
  timed "activate and undo"
  if edit_to_live; then within S1.2 15 "edit to live"; else echo "FAIL S1.2  edit to live"; failed=1; fi
}
