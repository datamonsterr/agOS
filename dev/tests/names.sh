# shellcheck shell=bash disable=SC2154
# Hosts, DNS, mDNS, time zones and locale (U17, U21).
# shellcheck source=dev/tests/everywhere.bash
. dev/tests/everywhere.bash

dns_servers_start() {
  in_vm 'bash -se' <<'SH'
set -euo pipefail
sudo rm -rf /tmp/ew-dns
sudo mkdir -p /tmp/ew-dns
sudo tee /tmp/ew-dns/server.py >/dev/null <<'PY'
import socket, struct, sys

bind_ip, answer_ip, log_path = sys.argv[1], sys.argv[2], sys.argv[3]
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind((bind_ip, 53))
ans_bytes = bytes(int(x) for x in answer_ip.split("."))

def parse_qname(data, offset=12):
    labels = []
    while offset < len(data):
        n = data[offset]
        if n == 0:
            return ".".join(labels), offset + 1
        offset += 1
        labels.append(data[offset:offset + n].decode("ascii", "replace"))
        offset += n
    return "", offset

while True:
    data, addr = sock.recvfrom(4096)
    if len(data) < 12:
        continue
    qname, qend = parse_qname(data, 12)
    with open(log_path, "a") as f:
        f.write(qname.lower() + "\n")
        f.flush()
    if qend + 4 > len(data):
        continue
    txid = data[:2]
    question = data[12:qend + 4]
    header = txid + b"\x81\x80\x00\x01\x00\x01\x00\x00\x00\x00"
    answer = b"\xc0\x0c\x00\x01\x00\x01\x00\x00\x00\x0a\x00\x04" + ans_bytes
    sock.sendto(header + question + answer, addr)
PY
sudo sh -c 'setsid python3 /tmp/ew-dns/server.py 127.0.0.2 192.0.2.42 /tmp/ew-dns/global.log </dev/null >/tmp/ew-dns/global.err 2>&1 & echo $! >/tmp/ew-dns/global.pid'
sudo sh -c 'setsid python3 /tmp/ew-dns/server.py 127.0.0.3 198.51.100.77 /tmp/ew-dns/corp.log </dev/null >/tmp/ew-dns/corp.err 2>&1 & echo $! >/tmp/ew-dns/corp.pid'
sudo tee /tmp/ew-dns/mdns.py >/dev/null <<'PY'
import socket, struct, sys

group, port, answer_ip, target = "224.0.0.251", 5353, "203.0.113.53", "ew-peer.local"
ans_bytes = bytes(int(x) for x in answer_ip.split("."))
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_LOOP, 1)
sock.bind(("", port))
mreq = struct.pack("4sl", socket.inet_aton(group), socket.INADDR_ANY)
sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq)

def parse_qname(data, offset=12):
    labels = []
    while offset < len(data):
        n = data[offset]
        if n == 0:
            return ".".join(labels), offset + 1
        offset += 1
        labels.append(data[offset:offset + n].decode("ascii", "replace"))
        offset += n
    return "", offset

while True:
    data, addr = sock.recvfrom(4096)
    if len(data) < 12:
        continue
    qname, qend = parse_qname(data, 12)
    if qname.lower().rstrip(".") != target:
        continue
    txid = data[:2]
    question = data[12:qend + 4]
    header = txid + b"\x84\x00\x00\x01\x00\x01\x00\x00\x00\x00"
    answer = b"\xc0\x0c\x00\x01\x80\x01\x00\x00\x00\x78\x00\x04" + ans_bytes
    sock.sendto(header + question + answer, (group, port))
PY
sudo sh -c 'setsid python3 /tmp/ew-dns/mdns.py </dev/null >/tmp/ew-dns/mdns.err 2>&1 & echo $! >/tmp/ew-dns/mdns.pid'
sleep 0.2
for p in global corp mdns; do
  sudo kill -0 "$(sudo cat /tmp/ew-dns/$p.pid)" || { echo "$p DNS server failed"; sudo cat /tmp/ew-dns/$p.err; exit 1; }
done
echo DNS_READY
SH
}

dns_servers_stop() {
  in_vm 'for p in global corp mdns; do if [[ -f /tmp/ew-dns/$p.pid ]]; then sudo kill "$(sudo cat /tmp/ew-dns/$p.pid)" 2>/dev/null || true; fi; done; sudo rm -rf /tmp/ew-dns' </dev/null || true
}

check_host_ip() { # HOST EXPECTED_IP
  local host=$1 want=$2 out
  out=$(in_vm "getent ahostsv4 $host" </dev/null 2>&1) || { echo "getent $host failed: $out"; return 1; }
  if ! grep -qE "^${want//./\\.}[[:space:]]" <<<"$out"; then
    echo "expected $host -> $want, got:"
    printf '%s\n' "$out"
    return 1
  fi
}

u17_names_dns_and_mdns() {
  local start_out before
  start_out=$(dns_servers_start) || { printf '%s\n' "$start_out"; return 1; }
  grep -Fxq "DNS_READY" <<<"$start_out" || { printf '%s\n' "$start_out"; return 1; }
  trap 'dns_servers_stop; trap - RETURN' RETURN

  # Before change: ew-host.internal does not resolve.
  if in_vm 'getent ahostsv4 ew-host.internal' </dev/null >/dev/null 2>&1; then
    echo "ew-host.internal already resolved before change"
    return 1
  fi

  # Apply hosts + global DNS + domain DNS + mDNS.
  config_ew '
    Part { hosts: ["203.0.113.15 ew-host.internal"] },
    dns(["127.0.0.2"]),
    dns(["127.0.0.3"], "corp.test"),
    mdns()
  ' || return

  # Host entry resolves to the configured IP.
  check_host_ip ew-host.internal 203.0.113.15 || return

  # Global query goes to 127.0.0.2 and NOT to 127.0.0.3.
  in_vm 'sudo truncate -s 0 /tmp/ew-dns/global.log /tmp/ew-dns/corp.log' </dev/null || return
  check_host_ip global-ew.test 192.0.2.42 || return
  in_vm 'sudo grep -Fxq global-ew.test /tmp/ew-dns/global.log' </dev/null || { echo "global DNS did not receive global-ew.test"; return 1; }
  if in_vm 'sudo grep -Fxq global-ew.test /tmp/ew-dns/corp.log' </dev/null 2>/dev/null; then
    echo "domain DNS received query outside its domain (global-ew.test)"
    return 1
  fi

  # Domain query goes to 127.0.0.3.
  check_host_ip api.corp.test 198.51.100.77 || return
  in_vm 'sudo grep -Fxq api.corp.test /tmp/ew-dns/corp.log' </dev/null || { echo "domain DNS did not receive api.corp.test"; return 1; }

  # mDNS enabled on resolved, UDP 5353 open, and a .local name resolves.
  in_vm 'bash -se' <<'SH' || return
set -euo pipefail
resolvectl status | grep -qi 'MulticastDNS.*yes'
ss -Hlup | grep -q ':5353'
echo MDNS_ON
SH
  check_host_ip ew-peer.local 203.0.113.53 || return

  # Refusals leave the system unchanged.
  before=$(system) || return
  if config_ew 'Part { hosts: ["192.0.2.1 localhost"] }' >"$state/refused" 2>&1; then
    echo "localhost in hosts should have been refused"
    return 1
  fi
  if config_ew 'Part { hosts: ["192.0.2.1 vm"] }' >"$state/refused" 2>&1; then
    echo "machine name in hosts should have been refused"
    return 1
  fi
  if config_ew 'Part { hosts: ["not-an-ip bad.internal"] }' >"$state/refused" 2>&1; then
    echo "invalid IP in hosts should have been refused"
    return 1
  fi
  [[ $(system) == "$before" ]] || { echo "system changed after refused hosts"; return 1; }

  # Undo removes the host entry.
  undo_within 1 || return
  if in_vm 'getent ahostsv4 ew-host.internal' </dev/null >/dev/null 2>&1; then
    echo "ew-host.internal still resolved after undo"
    return 1
  fi
}

u21_timezone_and_locale() {
  local before out
  # Default is UTC.
  out=$(in_vm 'date +%Z' </dev/null) || return
  [[ $out == UTC ]] || { echo "expected initial timezone UTC, got $out"; return 1; }

  # Berlin.
  config_ew "" "" "Europe/Berlin" || return
  out=$(in_vm 'readlink /etc/localtime' </dev/null) || return
  [[ $out == /etc/zoneinfo/Europe/Berlin ]] || { echo "expected direct link /etc/zoneinfo/Europe/Berlin, got $out"; return 1; }

  # Tokyo.
  config_ew "" "" "Asia/Tokyo" || return
  out=$(in_vm 'readlink /etc/localtime; date +%Z' </dev/null) || return
  grep -Fxq /etc/zoneinfo/Asia/Tokyo <<<"$out" || { echo "expected Tokyo link, got $out"; return 1; }
  grep -Fxq JST <<<"$out" || { echo "expected JST, got $out"; return 1; }

  # Undo returns to Berlin.
  undo_within 1 || return
  out=$(in_vm 'readlink /etc/localtime' </dev/null) || return
  [[ $out == /etc/zoneinfo/Europe/Berlin ]] || { echo "expected undo to restore Berlin, got $out"; return 1; }

  # Bad timezone refused.
  before=$(system) || return
  if config_ew "" "" "../UTC" >"$state/refused" 2>&1; then
    echo "traversal timezone should have been refused"
    return 1
  fi
  [[ $(system) == "$before" ]] || { echo "system changed after refused timezone"; return 1; }

  # Vietnamese locale: before change, date is English; after setting LANG=vi_VN.UTF-8, Vietnamese.
  out=$(in_vm 'LANG=vi_VN.UTF-8 date -d 2026-01-01 +%A' </dev/null) || return
  if grep -qi 'Thứ' <<<"$out"; then
    echo "Vietnamese locale was already installed before change: $out"
    return 1
  fi

  config_ew 'Part { env: [EnvVar { name: "LANG", value: "vi_VN.UTF-8" }] }' "" "UTC" || return
  out=$(in_vm 'sudo runuser -l agent -c "date -d 2026-01-01 +%A"' </dev/null) || return
  if ! grep -qi 'Thứ' <<<"$out"; then
    echo "expected Vietnamese weekday (Thứ ...), got: $out"
    return 1
  fi
}

tests() {
  expect U17 "hosts, global DNS, domain-scoped DNS, mDNS, refusals and undo work" u17_names_dns_and_mdns
  expect U21 "timezone switches Berlin -> Tokyo -> undo with direct symlink, refuses traversal, and formats dates in Vietnamese" u21_timezone_and_locale
}
