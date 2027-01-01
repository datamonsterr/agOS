# shellcheck shell=bash disable=SC2154
# Interrupted switches, a stale /etc link, a crash loop and a power cut.
# shellcheck source=dev/tests/services.bash
. dev/tests/services.bash

file_follows_switch() {
  config "" "$file" "" || return
  # An older base's switch left this link pointing at a single generation.
  in_vm 'sudo ln -sfnT "$(realpath /run/current-system)/etc" /etc/static' || return
  config "" "${file/100/200}" "" && in_vm 'cat /etc/app/app.conf' | grep -Fx '200% "$HOME"'
}

cut_off_switch_is_finished() {
  local before
  quiet_config 8090 "$file" "$(page one), $steady" || return
  before=$(in_vm systemctl show -P MainPID web-8081)
  sed -i 's/"one"/"cut"/' "$try/config/mine.blood"
  cut_switch || return
  [[ $(in_vm systemctl show -P MainPID web-8081) == "$before" ]] || { echo "the service was started again before the cut"; return 1; }
  in_vm agos apply agos/config && [[ $(outside 8081) == cut && $(in_vm systemctl show -P MainPID web-8081) != "$before" ]]
}
cut_off_switch_checks_new_service() {
  local before
  config "" "" "" || return
  before=$(system)
  sed -i 's/Vec<Service> { \[\] }/Vec<Service> { [Service { name: "cut-job", run: "echo failed >agos-state; exit 3" }] }/' "$try/config/mine.blood"
  cut_switch "$@" || return
  if [[ ${1:-} != check ]]; then
    in_vm 'sudo systemctl daemon-reload && [[ $(systemctl show -P ActiveState cut-job) == inactive ]]' || return
  fi
  if in_vm agos apply agos/config >"$state/refused" 2>&1; then cat "$state/refused"; return 1; fi
  cat "$state/refused"
  grep -q 'cut-job.service does not run' "$state/refused" &&
    [[ $(in_vm realpath /nix/var/nix/profiles/system) == "$before" && $(system) == "$before" ]]
}

service_access() {
  local reader files policy opened
  files='File { path: "/etc/reader/one", mode: "0644", text: "one" }, File { path: "/etc/reader/two", mode: "0644", text: "two" }'
  reader='Service { name: "reader", user: .Own,
    run: "{ cat prepared; id -un; for path in /etc/reader/one /etc/reader/two /dev/zero /dev/urandom; do if head -c1 \"$$path\" >/dev/null; then echo \"$$path\"; fi; done; } >opened; exec sleep infinity",
    more: "[Service]\nExecStartPre=/bin/sh -c '\''test -e prepared || echo ready >prepared'\''\n'
  config "" "$files" "$reader\" }" || return
  opened=$(in_vm 'sudo cat /var/lib/reader/opened') || return
  [[ $opened == $'ready\nagos-reader\n/etc/reader/one\n/etc/reader/two\n/dev/zero\n/dev/urandom' ]] || { echo "$opened"; return 1; }
  policy='InaccessiblePaths=/etc/reader/two\nDevicePolicy=strict\nDeviceAllow=/dev/null rw\nDeviceAllow=/dev/zero r\n'
  config "" "$files" "$reader$policy\" }" || return
  opened=$(in_vm 'sudo cat /var/lib/reader/opened') || return
  [[ $opened == $'ready\nagos-reader\n/etc/reader/one\n/dev/zero' ]] || { echo "$opened"; return 1; }
}

restarting_service_allows_change() {
  local loop='Service { name: "loop", run: "test ! -e /run/unavailable && echo up >>started && exec sleep infinity" }'
  config "" "" "$loop" || return
  in_vm 'sudo touch /run/unavailable && sudo systemctl restart loop && timeout 10 bash -se' <<'SH' | grep -Fx restarting || return
until [[ $(systemctl show -P NRestarts loop) -ge 2 && $(systemctl show -P SubState loop) == auto-restart ]]; do sleep 0.1; done
echo restarting
SH
  config "" "$file" "$loop" && in_vm 'cat /etc/app/app.conf && sudo systemctl stop loop' || return
  # Even if we cannot bring it back, the next change must still work.
  config "" "" "$loop" && in_vm '[[ ! -e /etc/app/app.conf && $(systemctl show -P ActiveState loop) != inactive ]]' || return
  in_vm 'sudo rm /run/unavailable && timeout 15 bash -se' <<'SH' | grep -Fx recovered
until [[ $(wc -l </var/lib/loop/started) == 2 ]] && systemctl is-active --quiet loop; do sleep 0.1; done
echo recovered
SH
}

all_there_after_a_power_cut() {
  quiet_config 8090 "$file" "$(page last), $steady, $clock, $long" || return
  halt
  up "$(<"$state/vm")" && make_outside && [[ $(outside 8081) == last ]] && in_vm 'agos-check && cat /etc/app/app.conf && systemctl is-active clock.timer && systemctl is-active steady' &&
    in_vm 'systemd-run --quiet --user python3 -m http.server 8090 --directory /etc/agos' && outside 8090/version
}
nothing_is_left() {
  config "" "" "" && closed 8081 && closed 8090 && in_vm 'find /etc/app /etc/web-8081 ! -type d; systemctl list-units --plain --no-legend --all "web-*" steady "clock.*" "long.*"' | tee -a /dev/stderr | wc -c | grep -x 0
}

tests() {
  make_outside
  expect - "a switch that was cut off is finished by the next one (S3.5)" cut_off_switch_is_finished
  expect - "a new service that fails after a cut is still refused" cut_off_switch_checks_new_service
  expect - "a broken service is still refused after a cut during agos-check" cut_off_switch_checks_new_service check
  expect - "a change of text repairs an old link in /etc" file_follows_switch
  expect U2 "a service with its own user and folder opens only the permitted file and device after its setup step" service_access
  expect U2 "a service restarts after a crash and a crash loop leaves file changes possible" restarting_service_allows_change
  expect U2 "the web service, background service and timer start at boot after a power cut" all_there_after_a_power_cut
  expect - "nothing is left when it is gone from the config" nothing_is_left
}
