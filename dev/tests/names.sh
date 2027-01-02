# shellcheck shell=bash disable=SC2034,SC2154
# Hosts (U17, partial until base C) and time zones / locales (U21).
builds=(dev-glibc-locales)
# shellcheck source=dev/tests/everywhere.bash
. dev/tests/everywhere.bash

check_host_ip() { # FAMILY HOST EXPECTED_IP [IN_BOX]
  local family=$1 host=$2 want=$3 in_box=${4:-no} cmd out
  cmd="getent $family $host"
  if [[ $in_box == box ]]; then
    out=$(in_vm "agos box rm --name hostsbox >/dev/null 2>&1 || true; agos box run --name hostsbox -- $cmd </dev/null" </dev/null 2>&1) || { echo "$cmd (box) failed: $out"; return 1; }
  else
    out=$(in_vm "$cmd" </dev/null 2>&1) || { echo "$cmd failed: $out"; return 1; }
  fi
  if ! grep -qE "^${want//./\\.}[[:space:]]" <<<"$out"; then
    echo "expected $host -> $want ($family/$in_box), got:"
    printf '%s\n' "$out"
    return 1
  fi
}

u17_hosts_outside() {
  if in_vm 'getent ahostsv4 ew-host.internal' </dev/null >/dev/null 2>&1; then
    echo "ew-host.internal already resolved before change"
    return 1
  fi
  config_ew 'Part { hosts: ["203.0.113.15 ew-host.internal", "2001:db8::15 ew-v6.internal"] }' || return
  check_host_ip ahostsv4 ew-host.internal 203.0.113.15 || return
  check_host_ip ahostsv6 ew-v6.internal 2001:db8::15 || return
}

u17_hosts_in_box() {
  check_host_ip ahostsv4 ew-host.internal 203.0.113.15 box || return
  check_host_ip ahostsv6 ew-v6.internal 2001:db8::15 box || return
}

u17_hosts_refused() {
  local before
  before=$(system) || return
  [[ -n $before ]] || return

  if config_ew 'Part { hosts: ["192.0.2.1 localhost"] }' >"$state/refused" 2>&1; then
    echo "localhost in hosts should have been refused"
    return 1
  fi
  if ! grep -qi 'hosts' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal for localhost in hosts:"
    cat "$state/refused"
    return 1
  fi

  if config_ew 'Part { hosts: ["192.0.2.1 vm"] }' >"$state/refused" 2>&1; then
    echo "machine name in hosts should have been refused"
    return 1
  fi
  if ! grep -qi 'hosts' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal for machine name in hosts:"
    cat "$state/refused"
    return 1
  fi

  if config_ew 'Part { hosts: ["not-an-ip bad.internal"] }' >"$state/refused" 2>&1; then
    echo "invalid IP in hosts should have been refused"
    return 1
  fi
  if ! grep -qi 'hosts' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal for invalid IP in hosts:"
    cat "$state/refused"
    return 1
  fi

  [[ $(system) == "$before" ]] || { echo "system changed after refused hosts"; return 1; }
}

u17_hosts_undo() {
  undo_within 1 || return
  if in_vm 'getent ahostsv4 ew-host.internal' </dev/null >/dev/null 2>&1; then
    echo "ew-host.internal still resolved after undo"
    return 1
  fi
  if in_vm 'getent ahostsv6 ew-v6.internal' </dev/null >/dev/null 2>&1; then
    echo "ew-v6.internal still resolved after undo"
    return 1
  fi
}

u21_berlin_tokyo_undo() {
  local out
  out=$(in_vm 'date +%Z' </dev/null) || return
  [[ $out == UTC ]] || { echo "expected initial timezone UTC, got $out"; return 1; }

  config_ew "" "" "Europe/Berlin" || return
  out=$(in_vm 'readlink /etc/localtime' </dev/null) || return
  [[ $out == /etc/zoneinfo/Europe/Berlin ]] || { echo "expected direct link /etc/zoneinfo/Europe/Berlin, got $out"; return 1; }

  config_ew "" "" "Asia/Tokyo" || return
  out=$(in_vm 'readlink /etc/localtime; date +%Z' </dev/null) || return
  grep -Fxq /etc/zoneinfo/Asia/Tokyo <<<"$out" || { echo "expected Tokyo link, got $out"; return 1; }
  grep -Fxq JST <<<"$out" || { echo "expected JST, got $out"; return 1; }

  undo_within 1 || return
  out=$(in_vm 'readlink /etc/localtime' </dev/null) || return
  [[ $out == /etc/zoneinfo/Europe/Berlin ]] || { echo "expected undo to restore Berlin, got $out"; return 1; }
}

u21_zone_in_box() {
  local box_tz
  config_ew "" "" "Europe/Berlin" || return
  box_tz=$(in_vm 'agos box rm --name tzbox >/dev/null 2>&1 || true; agos box run --name tzbox -- date +%Z </dev/null' </dev/null 2>&1) || { echo "box date failed: $box_tz"; return 1; }
  [[ $box_tz == CET || $box_tz == CEST ]] || { echo "expected CET/CEST in box, got '$box_tz'"; return 1; }

  config_ew "" "" "Asia/Tokyo" || return
  box_tz=$(in_vm 'agos box run --name tzbox -- date +%Z </dev/null' </dev/null 2>&1) || { echo "box date failed: $box_tz"; return 1; }
  [[ $box_tz == CET || $box_tz == CEST ]] || { echo "running box lost Berlin, got '$box_tz'"; return 1; }
  box_tz=$(in_vm 'agos box rm --name tzbox >/dev/null 2>&1 || true; agos box run --name tzbox -- date +%Z </dev/null' </dev/null 2>&1) || { echo "box date failed: $box_tz"; return 1; }
  [[ $box_tz == JST ]] || { echo "expected JST in box, got '$box_tz'"; return 1; }
  ew_rm_box tzbox || return
}

u21_back_to_utc() {
  local out link
  config_ew "" "" "UTC" || return
  out=$(in_vm 'date +%Z' </dev/null) || return
  [[ $out == UTC ]] || { echo "expected UTC after switching back, got '$out'"; return 1; }
  link=$(in_vm 'readlink /etc/localtime 2>/dev/null || true' </dev/null) || return
  if [[ $link == *Berlin* ]]; then
    echo "/etc/localtime still links to Berlin after switching back to UTC: $link"
    return 1
  fi
}

u21_bad_zone() {
  local before
  before=$(system) || return
  [[ -n $before ]] || return

  if config_ew "" "" "../UTC" >"$state/refused" 2>&1; then
    echo "traversal timezone should have been refused"
    return 1
  fi
  if ! grep -qiE 'time zone|Asia/Ho_Chi_Minh' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal for traversal timezone:"
    cat "$state/refused"
    return 1
  fi

  if config_ew "" "" "Not/AZone" >"$state/refused" 2>&1; then
    echo "unknown timezone should have been refused"
    return 1
  fi
  if ! grep -qiE 'time zone|zoneinfo' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal for unknown timezone:"
    cat "$state/refused"
    return 1
  fi

  [[ $(system) == "$before" ]] || { echo "system changed after refused timezone"; return 1; }
}

u21_vietnamese_locale() {
  local out date_part
  know "${built[@]}" || return
  out=$(in_vm 'LANG=vi_VN.UTF-8 date -d 2026-01-01 +%A' </dev/null) || return
  if grep -qi 'Thứ' <<<"$out"; then
    echo "Vietnamese locale was already installed before change: $out"
    return 1
  fi

  date_part='Part { services: [Service { name: "ew-date", when: .OnDemand, run: "date -d 2026-01-01 +%A >/var/lib/ew-date/out" }] }'
  config_ew "$date_part" "" "UTC" 'EnvVar { name: "LANG", value: "vi_VN.UTF-8" }' || return

  out=$(in_vm 'sudo runuser -l agent -c "date -d 2026-01-01 +%A"' </dev/null) || return
  if ! grep -qi 'Thứ' <<<"$out"; then
    echo "expected Vietnamese weekday in login shell (Thứ ...), got: $out"
    return 1
  fi

  out=$(in_vm 'sudo date -d 2026-01-01 +%A' </dev/null) || return
  if ! grep -qi 'Thứ' <<<"$out"; then
    echo "expected Vietnamese weekday in sudo (Thứ ...), got: $out"
    return 1
  fi

  out=$(in_vm 'sudo rm -f /var/lib/ew-date/out && sudo systemctl start ew-date.service && for _ in $(seq 1 50); do [[ -s /var/lib/ew-date/out ]] && break; sleep 0.1; done && sudo cat /var/lib/ew-date/out' </dev/null) || return
  if ! grep -qi 'Thứ' <<<"$out"; then
    echo "expected Vietnamese weekday in fresh config service (Thứ ...), got: $out"
    return 1
  fi
}

tests() {
  trap 'ew_rm_box hostsbox; ew_rm_box tzbox; trap - RETURN' RETURN

  # U17 stays open until base C adds DNS and mDNS (moved to branch s3-names-dns).
  expect - "hosts outside" u17_hosts_outside
  expect - "hosts in a box" u17_hosts_in_box
  expect - "refused lines" u17_hosts_refused
  expect - "undo" u17_hosts_undo

  ew_id_failed=0
  expect - "Berlin, Tokyo, undo" ew_track u21_berlin_tokyo_undo
  expect - "back to UTC" ew_track u21_back_to_utc
  expect - "a bad zone" ew_track u21_bad_zone
  expect - "a date in Vietnamese" ew_track u21_vietnamese_locale
  expect - "the zone in a box" ew_track u21_zone_in_box
  expect U21 "timezone switches Berlin -> Tokyo -> undo -> UTC, checks box zone, refuses bad zones, and formats dates in Vietnamese" id_ok
}
