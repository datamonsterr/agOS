# shellcheck shell=bash disable=SC2034,SC2154
# DNS and mDNS via systemd-resolved after base C (U17).
try=$state/try

write_dns_config() { # PARTS
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, parts: my_parts()/' "$try/config/machines.blood"
}

config_dns() { write_dns_config "$1" && apply "$try"; }

system() { in_vm readlink /run/current-system; }

remote_bash() { # [sudo], script on stdin; runs from a temp file so commands cannot eat it
  local as=${1:-}
  in_vm "f=\$(mktemp /tmp/agos-dns-test.XXXXXX) && cat >\"\$f\" && ${as:+$as }bash -euo pipefail \"\$f\" </dev/null; r=\$?; rm -f \"\$f\"; exit \"\$r\""
}

# Start global DNS (192.0.2.2:53), domain DNS (192.0.2.3:53) and mDNS responder (224.0.0.251:5353)
# in a separate network namespace connected via veth so resolved accepts mDNS replies and firewall rules apply.
dns_servers_start() {
  local out
  out=$(remote_bash sudo <<'SH'
rm -rf /run/ew-dns
mkdir -p /run/ew-dns
ip netns del ew-dns 2>/dev/null || true
ip link del ew0 2>/dev/null || true

ip netns add ew-dns
ip link add ew0 type veth peer name ew1 netns ew-dns
ip addr add 192.0.2.1/24 dev ew0
ip link set ew0 up
ip -n ew-dns addr add 192.0.2.2/24 dev ew1
ip -n ew-dns addr add 192.0.2.3/24 dev ew1
ip -n ew-dns link set ew1 up

cat >/run/ew-dns/server.py <<'PY'
import socket, sys

bind_ip, answer_ip, log_path = sys.argv[1], sys.argv[2], sys.argv[3]
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sock.bind((bind_ip, 53))
ans_bytes = socket.inet_aton(answer_ip)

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

cat >/run/ew-dns/mdns.py <<'PY'
import socket, struct

group, port, iface_ip, answer_ip, target = "224.0.0.251", 5353, "192.0.2.2", "203.0.113.53", "ew-peer.local"
ans_bytes = socket.inet_aton(answer_ip)
sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
sock.bind(("", port))
mreq = struct.pack("4s4s", socket.inet_aton(group), socket.inet_aton(iface_ip))
sock.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, mreq)
sock.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(iface_ip))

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

setsid ip netns exec ew-dns python3 /run/ew-dns/server.py 192.0.2.2 192.0.2.42 /run/ew-dns/global.log </dev/null >/run/ew-dns/global.err 2>&1 & echo $! >/run/ew-dns/global.pid
setsid ip netns exec ew-dns python3 /run/ew-dns/server.py 192.0.2.3 198.51.100.77 /run/ew-dns/corp.log </dev/null >/run/ew-dns/corp.err 2>&1 & echo $! >/run/ew-dns/corp.pid
setsid ip netns exec ew-dns python3 /run/ew-dns/mdns.py </dev/null >/run/ew-dns/mdns.err 2>&1 & echo $! >/run/ew-dns/mdns.pid

for _ in $(seq 1 30); do
  if ip netns exec ew-dns ss -Hlun | grep -q '192.0.2.2:53' &&
     ip netns exec ew-dns ss -Hlun | grep -q '192.0.2.3:53' &&
     ip netns exec ew-dns ss -Hlun | grep -q ':5353'; then
    break
  fi
  sleep 0.1
done
for p in global corp mdns; do
  kill -0 "$(cat /run/ew-dns/$p.pid)" || { echo "$p DNS server failed"; cat /run/ew-dns/$p.err; exit 1; }
done
echo DNS_READY
SH
) || { printf '%s\n' "$out"; return 1; }
  grep -Fxq "DNS_READY" <<<"$out" || { printf '%s\n' "$out"; return 1; }
}

dns_servers_stop() {
  remote_bash sudo <<'SH' || true
for p in global corp mdns; do
  if [[ -f /run/ew-dns/$p.pid ]]; then
    kill "$(cat /run/ew-dns/$p.pid)" 2>/dev/null || true
  fi
done
ip netns del ew-dns 2>/dev/null || true
ip link del ew0 2>/dev/null || true
rm -rf /run/ew-dns
SH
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

dns_global() {
  config_dns '
    dns(["192.0.2.2"]),
    dns(["192.0.2.3"], "corp.test"),
    mdns()
  ' || return
  in_vm 'sudo truncate -s 0 /run/ew-dns/global.log /run/ew-dns/corp.log && sudo resolvectl flush-caches' </dev/null || return
  check_host_ip global-ew.test 192.0.2.42 || return
  in_vm 'sudo grep -Fxq global-ew.test /run/ew-dns/global.log' </dev/null || { echo "global DNS did not receive global-ew.test"; return 1; }
  if in_vm 'sudo grep -Fxq global-ew.test /run/ew-dns/corp.log' </dev/null 2>/dev/null; then
    echo "domain DNS received query outside its domain (global-ew.test)"
    return 1
  fi
}

dns_domain() {
  in_vm 'sudo truncate -s 0 /run/ew-dns/global.log /run/ew-dns/corp.log && sudo resolvectl flush-caches' </dev/null || return
  check_host_ip api.corp.test 198.51.100.77 || return
  in_vm 'sudo grep -Fxq api.corp.test /run/ew-dns/corp.log' </dev/null || { echo "domain DNS did not receive api.corp.test"; return 1; }
  if in_vm 'sudo grep -Fxq api.corp.test /run/ew-dns/global.log' </dev/null 2>/dev/null; then
    echo "global DNS received domain-delegated query (api.corp.test)"
    return 1
  fi
}

dns_mdns() {
  remote_bash <<'SH' || return
resolvectl status | grep -qi 'MulticastDNS.*yes' || { echo "MulticastDNS is not enabled in resolved"; exit 1; }
SH
  check_host_ip ew-peer.local 203.0.113.53 || return
}

dns_refusals() {
  local before
  before=$(system) || return
  if config_dns 'dns(["not-an-ip"])' >"$state/refused" 2>&1; then
    echo "invalid DNS server should have been refused"
    return 1
  fi
  if ! grep -qi 'DNS server' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal for invalid DNS server:"
    cat "$state/refused"
    return 1
  fi
  if config_dns 'dns(["192.0.2.2"], "bad domain")' >"$state/refused" 2>&1; then
    echo "invalid DNS domain should have been refused"
    return 1
  fi
  if ! grep -qi 'DNS domain' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal for invalid DNS domain:"
    cat "$state/refused"
    return 1
  fi
  [[ $(system) == "$before" ]] || { echo "system changed after refused DNS config"; return 1; }
}

dns_undo() {
  undo_within 1 || return
  in_vm 'sudo resolvectl flush-caches' </dev/null || return
  if in_vm 'getent ahostsv4 global-ew.test' </dev/null >/dev/null 2>&1; then
    echo "global-ew.test still resolved after undo"
    return 1
  fi
  if in_vm 'getent ahostsv4 api.corp.test' </dev/null >/dev/null 2>&1; then
    echo "api.corp.test still resolved after undo"
    return 1
  fi
  if in_vm 'getent ahostsv4 ew-peer.local' </dev/null >/dev/null 2>&1; then
    echo "ew-peer.local still resolved after undo"
    return 1
  fi
}

tests() {
  dns_servers_start || { echo "FAIL -     DNS test servers did not start"; failed=1; return; }
  trap 'dns_servers_stop; trap - RETURN' RETURN
  expect - "DNS for all answers global queries and does not send them to the domain server" dns_global
  expect - "DNS for a domain answers domain queries and does not leak them to the global server" dns_domain
  expect - "mDNS resolves a .local peer across a veth namespace" dns_mdns
  expect - "invalid DNS server and domain are refused before switching" dns_refusals
  expect - "undo removes global DNS, domain DNS and mDNS" dns_undo
}
