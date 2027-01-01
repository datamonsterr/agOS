# shellcheck shell=bash disable=SC2034,SC2154
# Ports (U5): TCP/UDP, ranges, interface/address rules, Podman forwarding, OnConnect forwards,
# UDP/range listener checks, IPAddressDeny for a service and a user slice, reload, restart and undo.
builds=()
try=$state/try

remote_bash() { # SCRIPT on stdin; runs from a temp file so commands cannot eat stdin
  in_vm 'f=$(mktemp /tmp/agos-ports-test.XXXXXX) && cat >"$f" && sudo bash -euo pipefail "$f" </dev/null; r=$?; rm -f "$f"; exit "$r"'
}

write_config() { # PARTS SERVICES
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
pub fn my_services() -> Vec<Service> { [$2] }
EOF
  sed -i '0,/open_ports: .*/s//open_ports: [], services: my_services(), parts: my_parts()/' "$try/config/machines.blood"
}

apply_config() { write_config "$@" && apply "$try"; }

main_parts() {
  cat <<'EOF'
Part { ports: [
  Port { number: 8090 },
  Port { number: 8092, from: "192.0.2.2" },
  Port { number: 8092, from: "2001:db8:1::2" },
  Port { number: 8093, from: "198.51.100.0/24" },
  Port { number: 8093, from: "2001:db8:2::/64" },
  Port { number: 8094, from: "p1" },
  Port { number: 8095, udp: true },
  Port { number: 8100, to: 8102 },
  Port { number: 8105, to: 8107, udp: true },
  Port { number: 8110 },
  Port { number: 8111 },
  Port { number: 8114, from: "192.0.2.2" },
  Port { number: 8115, from: "p1" },
] }
EOF
}

setup_env() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
cat >/run/agos-port-probe.py <<'PY'
import socket, sys, threading

def tcp_srv(port, tag):
    s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.bind(("::", port))
    s.listen(32)
    def handle(conn, addr):
        try:
            peer = addr[0]
            if peer.startswith("::ffff:"):
                peer = peer[7:]
            while True:
                data = conn.recv(4096)
                if not data:
                    break
                if data.startswith(b"WHO"):
                    conn.sendall(f"{tag}:{peer}\n".encode())
                else:
                    conn.sendall(data)
        except OSError:
            pass
        finally:
            conn.close()
    while True:
        c, a = s.accept()
        threading.Thread(target=handle, args=(c, a), daemon=True).start()

def udp_srv(port, tag):
    s = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
    s.bind(("::", port))
    while True:
        data, addr = s.recvfrom(4096)
        peer = addr[0]
        if peer.startswith("::ffff:"):
            peer = peer[7:]
        if data == b"PORT":
            s.sendto(str(addr[1]).encode(), addr)
        elif data.startswith(b"WHO"):
            s.sendto(f"{tag}:{peer}\n".encode(), addr)
        else:
            s.sendto(data, addr)

def tcp_cli(host, port, src, msg, timeout):
    fam = socket.AF_INET6 if ":" in host else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_STREAM)
    s.settimeout(timeout)
    if src:
        s.bind((src, 0))
    try:
        s.connect((host, port))
        s.sendall(msg.encode())
        print(s.recv(4096).decode(errors="replace"), end="")
    finally:
        s.close()

def udp_cli(host, port, src, msg, timeout):
    fam = socket.AF_INET6 if ":" in host else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    if src:
        s.bind((src, 0))
    try:
        s.sendto(msg.encode(), (host, port))
        data, _ = s.recvfrom(4096)
        print(data.decode(errors="replace"), end="")
    finally:
        s.close()

def udp_sessions(host, port):
    family = socket.AF_INET6 if ":" in host else socket.AF_INET
    with socket.socket(family, socket.SOCK_DGRAM) as a, socket.socket(family, socket.SOCK_DGRAM) as b:
        def peer(client):
            client.send(b"PORT")
            return int(client.recv(32))
        for client in (a, b):
            client.settimeout(1)
            client.connect((host, port))
        first = peer(a), peer(b)
        second = peer(a), peer(b)
        if first != second or first[0] == first[1]:
            sys.exit(f"UDP destination saw source ports {first} then {second}")

cmd = sys.argv[1]
if cmd == "tcp-srv":
    tcp_srv(int(sys.argv[2]), sys.argv[3])
elif cmd == "udp-srv":
    udp_srv(int(sys.argv[2]), sys.argv[3])
elif cmd == "tcp-cli":
    tcp_cli(sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5], float(sys.argv[6]))
elif cmd == "udp-cli":
    udp_cli(sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5], float(sys.argv[6]))
elif cmd == "udp-sessions":
    udp_sessions(sys.argv[2], int(sys.argv[3]))
elif cmd == "multi":
    for spec in sys.argv[2:]:
        kind, port = spec.split(":")
        fn = tcp_srv if kind == "t" else udp_srv
        threading.Thread(target=fn, args=(int(port), f"{kind}{port}"), daemon=True).start()
    threading.Event().wait()
PY
chmod 644 /run/agos-port-probe.py

for ns in ns2 ns3; do ip netns del "$ns" 2>/dev/null || true; done
for link in p1 p2; do ip link del "$link" 2>/dev/null || true; done
systemctl stop agos-port-host agos-port-ns2 agos-port-ns3 2>/dev/null || true
systemctl reset-failed agos-port-host agos-port-ns2 agos-port-ns3 2>/dev/null || true

ip netns add ns2
ip link add p1 type veth peer name n2 netns ns2
ip addr add 192.0.2.1/24 dev p1
ip addr add 2001:db8:1::1/64 dev p1 nodad
ip link set p1 up
ip -n ns2 link set lo up
ip -n ns2 addr add 192.0.2.2/24 dev n2
ip -n ns2 addr add 192.0.2.3/24 dev n2
ip -n ns2 addr add 2001:db8:1::2/64 dev n2 nodad
ip -n ns2 addr add 2001:db8:1::3/64 dev n2 nodad
ip -n ns2 link set n2 up
ip -n ns2 route add default via 192.0.2.1
# The UDP server listens on both addresses. Reply from ::2, the address the forwarder contacted.
ip -n ns2 -6 route replace 2001:db8:1::/64 dev n2 src 2001:db8:1::2 metric 128
ip -n ns2 -6 route add default via 2001:db8:1::1

ip netns add ns3
ip link add p2 type veth peer name n3 netns ns3
ip addr add 198.51.100.1/24 dev p2
ip addr add 2001:db8:2::1/64 dev p2 nodad
ip link set p2 up
ip -n ns3 link set lo up
ip -n ns3 addr add 198.51.100.2/24 dev n3
ip -n ns3 addr add 2001:db8:2::2/64 dev n3 nodad
ip -n ns3 link set n3 up
ip -n ns3 route add default via 198.51.100.1
ip -n ns3 -6 route add default via 2001:db8:2::1

py=$(readlink -f "$(command -v python3 || true)" || true)
[[ -n $py && -x $py ]] || { echo "missing python3 in sudo PATH=$PATH"; exit 1; }
echo "$py" >/run/agos-python3
systemd-run --quiet --unit=agos-port-host "$py" /run/agos-port-probe.py multi \
  t:8090 t:8091 t:8092 t:8093 t:8094 t:8100 t:8102 t:8103 t:8130 \
  u:8095 u:8096 u:8105 u:8107 u:8108
systemd-run --quiet --unit=agos-port-ns2 --property=NetworkNamespacePath=/var/run/netns/ns2 -- \
  "$py" /run/agos-port-probe.py multi t:443 t:8097 t:8098 u:8099
systemd-run --quiet --unit=agos-port-ns3 --property=NetworkNamespacePath=/var/run/netns/ns3 -- \
  "$py" /run/agos-port-probe.py multi t:443

for port in 8090 8092 8094 8100 8130; do
  timeout 5 bash -c "until '$py' /run/agos-port-probe.py tcp-cli 127.0.0.1 $port '' WHO 0.5 >/dev/null 2>&1; do sleep 0.1; done" || {
    echo "host listener on port $port did not start:"
    journalctl -u agos-port-host --no-pager -n 20 || true
    exit 1
  }
done
for port in 443 8097 8098; do
  timeout 5 bash -c "until ip netns exec ns2 '$py' /run/agos-port-probe.py tcp-cli 192.0.2.2 $port '' WHO 0.5 >/dev/null 2>&1; do sleep 0.1; done" || {
    echo "ns2 listener on port $port did not start:"
    journalctl -u agos-port-ns2 --no-pager -n 20 || true
    exit 1
  }
done
timeout 5 bash -c "until ip netns exec ns3 '$py' /run/agos-port-probe.py tcp-cli 198.51.100.2 443 '' WHO 0.5 >/dev/null 2>&1; do sleep 0.1; done" || {
  echo "ns3 listener on port 443 did not start:"
  journalctl -u agos-port-ns3 --no-pager -n 20 || true
  exit 1
}
echo agos-ports-setup-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-setup-ok <<<"$out" || { echo "setup did not reach marker"; return 1; }
}

setup_containers() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
shell_root=$(sed -nE 's/.*SHELL_ROOT=["'\'']?([^"'\'' ]+).*/\1/p' "$(command -v agos-check)" | head -n 1)
[[ -n $shell_root && -d $shell_root/bin ]] || { echo "missing SHELL_ROOT in agos-check (got '$shell_root')"; exit 1; }

if podman image exists agos-port-img </dev/null; then
  :
else
  tar -C "$shell_root" -c bin | podman import - agos-port-img >/dev/null
fi
if runuser -l agent -c 'podman image exists agos-port-img' </dev/null; then
  :
else
  tar -C "$shell_root" -c bin | runuser -l agent -c 'podman import - agos-port-img' >/dev/null
fi

podman rm -f agos-ctr-root </dev/null >/dev/null 2>&1 || true
runuser -l agent -c 'podman rm -f agos-ctr-agent' </dev/null >/dev/null 2>&1 || true

podman run -d --name agos-ctr-root \
  -p 8110:8110 \
  -p 8114:8114 \
  -p 8115:8115 \
  -v /nix/store:/nix/store:ro \
  -v /run/agos-port-probe.py:/probe.py:ro \
  agos-port-img "$py" /probe.py multi t:8110 t:8112 t:8113 t:8114 t:8115 </dev/null >/dev/null

runuser -l agent -c "podman run -d --name agos-ctr-agent \
  -p 8111:8111 \
  -v /nix/store:/nix/store:ro \
  -v /run/agos-port-probe.py:/probe.py:ro \
  agos-port-img '$py' /probe.py multi t:8111" </dev/null >/dev/null

ctr_ip=$(podman inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' agos-ctr-root </dev/null)
[[ -n $ctr_ip ]] || { echo "root container has no IPv4 address"; podman logs agos-ctr-root </dev/null || true; exit 1; }
echo "$ctr_ip" >/run/agos-ctr-root-ip

pod_cidr=$(ip -4 -o addr show dev podman0 | awk '{print $4}' | head -n 1)
[[ -n $pod_cidr ]] || { echo "podman0 has no IPv4 address"; exit 1; }
pod_gw=${pod_cidr%/*}
echo "$pod_gw" >/run/agos-podman-gw
net_cidr=$("$py" -c "import ipaddress, sys; print(ipaddress.ip_interface(sys.argv[1]).network)" "$pod_cidr")
echo "$net_cidr" >/run/agos-podman-cidr
ip -n ns2 route replace "$net_cidr" via 192.0.2.1
ip -n ns3 route replace "$net_cidr" via 198.51.100.1

for port in 8110 8114 8115; do
  timeout 10 bash -c "until '$py' /run/agos-port-probe.py tcp-cli 127.0.0.1 $port '' WHO 0.5 >/dev/null 2>&1; do sleep 0.1; done" || {
    echo "root container $port did not answer"; podman logs agos-ctr-root </dev/null || true; exit 1
  }
done
timeout 10 bash -c "until '$py' /run/agos-port-probe.py tcp-cli 127.0.0.1 8111 '' WHO 0.5 >/dev/null 2>&1; do sleep 0.1; done" || {
  echo "agent container 8111 did not answer"; runuser -l agent -c 'podman logs agos-ctr-agent' </dev/null || true; exit 1
}
timeout 10 bash -c "until '$py' /run/agos-port-probe.py tcp-cli '$ctr_ip' 8112 '' WHO 0.5 >/dev/null 2>&1; do sleep 0.1; done" || {
  echo "root container $ctr_ip:8112 did not answer"; podman logs agos-ctr-root </dev/null || true; exit 1
}
echo "ctr_ip=$ctr_ip pod_gw=$pod_gw net_cidr=$net_cidr"
echo agos-ports-ctr-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-ctr-ok <<<"$out" || { echo "container setup did not reach marker"; return 1; }
}

check_podman_closed_before_open() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
ctr_ip=$(</run/agos-ctr-root-ip)
failed=0
for port in 8110 8111 8114 8115; do
  if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 "$port" "" WHO 0.6 >/dev/null 2>&1; then
    echo "FAIL: published podman port $port was open before config opened it"
    failed=1
  fi
done
podman exec agos-ctr-root "$py" /probe.py tcp-cli 192.0.2.2 443 "" WHO 2.0 </dev/null >/dev/null 2>&1 || {
  echo "FAIL: root container could not reach 192.0.2.2:443 before opening ports"
  failed=1
}
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli "$ctr_ip" 8112 "" WHO 0.6 >/dev/null 2>&1; then
  echo "FAIL: unpublished root container port $ctr_ip:8112 is reachable without agos-forward"
  failed=1
fi
((failed == 0)) || exit 1
echo agos-ports-podman-closed-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-podman-closed-ok <<<"$out"
}

check_rule_matrix() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }

for f in /run/current-system/agos/ports4 /run/current-system/agos/ports6; do
  if [[ -f $f ]]; then
    grep -qx ':agos-ports - \[0:0\]' "$f" || miss "$f missing :agos-ports chain"
    grep -qx ':agos-forward - \[0:0\]' "$f" || miss "$f missing :agos-forward chain"
  else
    miss "missing $f"
  fi
done
if [[ -f /run/current-system/agos/ports4 ]]; then
  if grep -q '2001:db8:' /run/current-system/agos/ports4; then
    miss "agos/ports4 contains IPv6 address rule"
  fi
fi
if [[ -f /run/current-system/agos/ports6 ]]; then
  if grep -qE '192\.0\.2\.|198\.51\.100\.' /run/current-system/agos/ports6; then
    miss "agos/ports6 contains IPv4 address rule"
  fi
fi
if [[ -f /run/current-system/agos/live ]]; then
  ports_lines=$(grep -c '^ports ' /run/current-system/agos/live || true)
  [[ $ports_lines == 1 ]] || miss "agos/live has $ports_lines 'ports' lines (want 1)"
else
  miss "missing /run/current-system/agos/live"
fi

# Wait for independent drops together. A broken probe must not count as a closed port.
probes=()
wait_probes() {
  local pid
  for pid in "${probes[@]}"; do wait "$pid" || errs+=("$pid"); done
  probes=()
}
probe() { # PROTOCOL EXPECT(open|closed) NS HOST PORT SRC LABEL
  local proto=$1 want=$2 ns=$3 host=$4 port=$5 src=$6 label=$7 out rc=0
  (
    out=$(ip netns exec "$ns" "$py" /run/agos-port-probe.py "$proto-cli" "$host" "$port" "$src" WHO 0.8 2>&1 | tail -n 1) || rc=$?
    if [[ $want == open && $rc == 0 && $out == "${proto:0:1}$port:"* ]]; then exit 0; fi
    if [[ $want == closed && $rc != 0 && $out == TimeoutError:* ]]; then exit 0; fi
    echo "MISS: $label: want $want, got rc=$rc out=$out"
    exit 1
  ) &
  probes+=("$!")
  if ((${#probes[@]} == 6)); then wait_probes; fi
}
probe_tcp() { probe tcp "$@"; }
probe_udp() { probe udp "$@"; }

# Closed controls.
probe_tcp closed ns2 192.0.2.1 8091 "" "control closed v4 8091 ns2"
probe_tcp closed ns3 198.51.100.1 8091 "" "control closed v4 8091 ns3"
probe_tcp closed ns2 2001:db8:1::1 8091 "" "control closed v6 8091 ns2"
probe_tcp closed ns3 2001:db8:2::1 8091 "" "control closed v6 8091 ns3"
probe_udp closed ns2 192.0.2.1 8096 "" "control closed udp v4 8096 ns2"
probe_udp closed ns2 2001:db8:1::1 8096 "" "control closed udp v6 8096 ns2"

# Open to all (v4 + v6, ns2 + ns3).
probe_tcp open ns2 192.0.2.1 8090 "" "open-all v4 8090 ns2"
probe_tcp open ns3 198.51.100.1 8090 "" "open-all v4 8090 ns3"
probe_tcp open ns2 2001:db8:1::1 8090 "" "open-all v6 8090 ns2"
probe_tcp open ns3 2001:db8:2::1 8090 "" "open-all v6 8090 ns3"

# Only from one address (v4 + v6).
probe_tcp open ns2 192.0.2.1 8092 192.0.2.2 "from-addr v4 8092 allowed 192.0.2.2"
probe_tcp closed ns2 192.0.2.1 8092 192.0.2.3 "from-addr v4 8092 blocked 192.0.2.3"
probe_tcp closed ns3 198.51.100.1 8092 198.51.100.2 "from-addr v4 8092 blocked ns3"
probe_tcp open ns2 2001:db8:1::1 8092 2001:db8:1::2 "from-addr v6 8092 allowed 2001:db8:1::2"
probe_tcp closed ns2 2001:db8:1::1 8092 2001:db8:1::3 "from-addr v6 8092 blocked 2001:db8:1::3"
probe_tcp closed ns3 2001:db8:2::1 8092 2001:db8:2::2 "from-addr v6 8092 blocked ns3"

# Only from CIDR (v4 + v6).
probe_tcp open ns3 198.51.100.1 8093 "" "from-cidr v4 8093 allowed ns3"
probe_tcp closed ns2 192.0.2.1 8093 "" "from-cidr v4 8093 blocked ns2"
probe_tcp open ns3 2001:db8:2::1 8093 "" "from-cidr v6 8093 allowed ns3"
probe_tcp closed ns2 2001:db8:1::1 8093 "" "from-cidr v6 8093 blocked ns2"

# Only on one interface (p1 allowed, p2 blocked; v4 + v6).
probe_tcp open ns2 192.0.2.1 8094 "" "from-iface p1 v4 8094 allowed ns2"
probe_tcp closed ns3 198.51.100.1 8094 "" "from-iface p1 v4 8094 blocked ns3"
probe_tcp open ns2 2001:db8:1::1 8094 "" "from-iface p1 v6 8094 allowed ns2"
probe_tcp closed ns3 2001:db8:2::1 8094 "" "from-iface p1 v6 8094 blocked ns3"

# UDP (v4 + v6).
probe_udp open ns2 192.0.2.1 8095 "" "udp v4 8095 ns2"
probe_udp open ns3 198.51.100.1 8095 "" "udp v4 8095 ns3"
probe_udp open ns2 2001:db8:1::1 8095 "" "udp v6 8095 ns2"
probe_udp open ns3 2001:db8:2::1 8095 "" "udp v6 8095 ns3"

# Port range TCP & UDP (v4 + v6), plus outside-range closed controls.
for p in 8100 8102; do
  probe_tcp open ns2 192.0.2.1 "$p" "" "range tcp v4 $p"
  probe_tcp open ns2 2001:db8:1::1 "$p" "" "range tcp v6 $p"
done
probe_tcp closed ns2 192.0.2.1 8103 "" "range tcp v4 outside 8103"
probe_tcp closed ns2 2001:db8:1::1 8103 "" "range tcp v6 outside 8103"
for p in 8105 8107; do
  probe_udp open ns2 192.0.2.1 "$p" "" "range udp v4 $p"
  probe_udp open ns2 2001:db8:1::1 "$p" "" "range udp v6 $p"
done
probe_udp closed ns2 192.0.2.1 8108 "" "range udp v4 outside 8108"
probe_udp closed ns2 2001:db8:1::1 8108 "" "range udp v6 outside 8108"

wait_probes
((${#errs[@]} == 0)) || exit 1
echo agos-ports-matrix-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-matrix-ok <<<"$out"
}

check_podman_ports() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
ctr_ip=$(</run/agos-ctr-root-ip)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }

for tbl in iptables ip6tables; do
  if fwd_chain=$("$tbl" -S agos-forward 2>/dev/null); then
    fwd=$("$tbl" -S FORWARD)
    [[ $(grep -c ' -o podman+ -j agos-forward$' <<<"$fwd" || true) == 1 ]] || miss "$tbl FORWARD missing single -o podman+ jump to agos-forward"
    [[ $(grep -c ' --ctstate DNAT -j agos-forward$' <<<"$fwd" || true) == 1 ]] || miss "$tbl FORWARD missing single DNAT jump to agos-forward"
    grep -qxF -- '-A agos-forward -i podman+ -j RETURN' <<<"$fwd_chain" || miss "$tbl agos-forward missing -i podman+ RETURN"
    grep -qxF -- '-A agos-forward -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN' <<<"$fwd_chain" || miss "$tbl agos-forward missing RELATED,ESTABLISHED RETURN"
    grep -qxF -- '-A agos-forward -p tcp -m conntrack --ctstate DNAT --ctorigdstport 8090 -j RETURN' <<<"$fwd_chain" || miss "$tbl agos-forward missing 8090 rule"
    grep -qxF -- '-A agos-forward -j DROP' <<<"$fwd_chain" || miss "$tbl agos-forward missing final DROP"
  else
    miss "$tbl is missing chain agos-forward"
  fi
done
if v4_fwd=$(iptables -S agos-forward 2>/dev/null); then
  grep -qxF -- '-A agos-forward -s 192.0.2.2/32 -p tcp -m conntrack --ctstate DNAT --ctorigdstport 8114 -j RETURN' <<<"$v4_fwd" ||
    miss "iptables agos-forward missing -s 192.0.2.2/32 rule for 8114"
  grep -qxF -- '-A agos-forward -i p1 -p tcp -m conntrack --ctstate DNAT --ctorigdstport 8115 -j RETURN' <<<"$v4_fwd" ||
    miss "iptables agos-forward missing -i p1 rule for 8115"
fi

# Published port of root (8110) and agent (8111) open to all.
for ns_host in "ns2:192.0.2.1" "ns3:198.51.100.1"; do
  ns=${ns_host%%:*} host=${ns_host#*:}
  ip netns exec "$ns" "$py" /run/agos-port-probe.py tcp-cli "$host" 8110 "" WHO 1.0 >/dev/null 2>&1 ||
    miss "published root podman port 8110 is closed from $ns"
  ip netns exec "$ns" "$py" /run/agos-port-probe.py tcp-cli "$host" 8111 "" WHO 1.0 >/dev/null 2>&1 ||
    miss "published agent podman port 8111 is closed from $ns"
done

# Published root port 8114 only from 192.0.2.2.
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8114 192.0.2.2 WHO 1.0 >/dev/null 2>&1 ||
  miss "published root podman port 8114 is closed from allowed 192.0.2.2"
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8114 192.0.2.3 WHO 0.8 >/dev/null 2>&1; then
  miss "published root podman port 8114 is open from blocked 192.0.2.3"
fi
if ip netns exec ns3 "$py" /run/agos-port-probe.py tcp-cli 198.51.100.1 8114 198.51.100.2 WHO 0.8 >/dev/null 2>&1; then
  miss "published root podman port 8114 is open from blocked ns3"
fi

# Published root port 8115 only on interface p1.
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8115 "" WHO 1.0 >/dev/null 2>&1 ||
  miss "published root podman port 8115 is closed on allowed interface p1"
if ip netns exec ns3 "$py" /run/agos-port-probe.py tcp-cli 198.51.100.1 8115 "" WHO 0.8 >/dev/null 2>&1; then
  miss "published root podman port 8115 is open on blocked interface p2"
fi

# Unpublished container port (8112) over direct route must stay closed.
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli "$ctr_ip" 8112 "" WHO 0.8 >/dev/null 2>&1; then
  miss "unpublished container port $ctr_ip:8112 is reachable from ns2 over route"
fi

# Container still reaches port 443 outside.
podman exec agos-ctr-root "$py" /probe.py tcp-cli 192.0.2.2 443 "" WHO 2.0 </dev/null >/dev/null 2>&1 ||
  miss "root container cannot reach 192.0.2.2:443 outside"

((${#errs[@]} == 0)) || exit 1
echo agos-ports-podman-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-podman-ok <<<"$out"
}

check_forward_services() {
  local ctr_ip pod_gw out svcs apply_rc=0 apply_out
  ctr_ip=$(in_vm cat /run/agos-ctr-root-ip) || return
  pod_gw=$(in_vm cat /run/agos-podman-gw) || return
  svcs="
Service { name: \"fwd-addr\", run: \"\", when: .OnConnect { to: \"192.0.2.2:8097\" }, ports: [Port { number: 8120 }] },
Service { name: \"fwd-addr6\", run: \"\", when: .OnConnect { to: \"[2001:db8:1::2]:8097\" }, ports: [Port { number: 8122 }] },
Service { name: \"fwd-ctr\", run: \"\", when: .OnConnect { to: \"$ctr_ip:8112\" }, ports: [Port { number: 8121 }] },
Service { name: \"fwd-udp\", run: \"exec socat -T 5 UDP4-LISTEN:8123,reuseaddr,fork UDP4:192.0.2.2:8099\", packages: [\"socat\"], ports: [Port { number: 8123, udp: true }] },
Service { name: \"fwd-udp6\", run: \"exec socat -T 5 UDP6-LISTEN:8124,reuseaddr,fork UDP6:[2001:db8:1::2]:8099\", packages: [\"socat\"], ports: [Port { number: 8124, udp: true }] }
"
  apply_out=$(apply_config "$(main_parts)" "$svcs" 2>&1) || apply_rc=$?
  ((apply_rc == 0)) || echo "MISS: apply with OnConnect ports failed (rc=$apply_rc): $(tail -n 5 <<<"$apply_out")"

  out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
ctr_ip=$ctr_ip
pod_gw=$pod_gw
errs=()
miss() { errs+=("\$1"); echo "MISS: \$1"; }

# The host routes between two networks independently of the port forwarders.
echo 1 >/proc/sys/net/ipv4/ip_forward
echo 1 >/proc/sys/net/ipv6/conf/all/forwarding
ip -n ns3 route replace 192.0.2.0/24 via 198.51.100.1
ip -n ns3 -6 route replace 2001:db8:1::/64 via 2001:db8:2::1
"\$py" /run/agos-port-probe.py udp-cli 2001:db8:1::2 8099 "" WHO 0.8 | grep -qx 'u8099:2001:db8:1::1' ||
  miss "setup: IPv6 UDP target did not answer the host"
ip netns exec ns2 "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 8098 "" WHO 0.8 >/dev/null 2>&1 ||
  miss "setup: ns2 target port 8098 is not listening on IPv4"
ip netns exec ns2 "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::2 8098 "" WHO 0.8 >/dev/null 2>&1 ||
  miss "setup: ns2 target port 8098 is not listening on IPv6"

r=\$(ip netns exec ns3 "\$py" /run/agos-port-probe.py tcp-cli 198.51.100.1 8120 "" WHO 1.0 2>&1 | tail -n 1) || r="ERR:\$r"
[[ \$r == "t8097:192.0.2.1" ]] || miss "fwd-addr v4 got '\$r' (want t8097:192.0.2.1)"

r=\$(ip netns exec ns3 "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:2::1 8122 "" WHO 1.0 2>&1 | tail -n 1) || r="ERR:\$r"
[[ \$r == "t8097:2001:db8:1::1" ]] || miss "fwd-addr v6 got '\$r' (want t8097:2001:db8:1::1)"

r=\$(ip netns exec ns3 "\$py" /run/agos-port-probe.py tcp-cli 198.51.100.1 8121 "" WHO 1.0 2>&1 | tail -n 1) || r="ERR:\$r"
[[ \$r == "t8112:\$pod_gw" ]] || miss "fwd-ctr got '\$r' (want t8112:\$pod_gw)"

r=\$(ip netns exec ns3 "\$py" /run/agos-port-probe.py udp-cli 198.51.100.1 8123 "" WHO 1.0 2>&1 | tail -n 1) || r="ERR:\$r"
[[ \$r == "u8099:192.0.2.1" ]] || miss "fwd-udp got '\$r' (want u8099:192.0.2.1)"

r=\$(ip netns exec ns3 "\$py" /run/agos-port-probe.py udp-cli 2001:db8:2::1 8124 "" WHO 1.0 2>&1 | tail -n 1) || r="ERR:\$r"
[[ \$r == "u8099:2001:db8:1::1" ]] || miss "fwd-udp6 got '\$r' (want u8099:2001:db8:1::1)"
ip netns exec ns3 "\$py" /run/agos-port-probe.py udp-sessions 198.51.100.1 8123 || miss "IPv4 UDP sessions"
ip netns exec ns3 "\$py" /run/agos-port-probe.py udp-sessions 2001:db8:2::1 8124 || miss "IPv6 UDP sessions"

# Ordinary routing must still work. An unpublished container port stays closed.
for target in 192.0.2.2 2001:db8:1::2; do
  ip netns exec ns3 "\$py" /run/agos-port-probe.py tcp-cli "\$target" 8098 "" WHO 0.8 | grep -q '^t8098:' ||
    miss "routing between ns3 and \$target stopped"
done
if ip netns exec ns3 "\$py" /run/agos-port-probe.py tcp-cli "\$ctr_ip" 8113 "" WHO 0.6 >/dev/null 2>&1; then
  miss "container other port \$ctr_ip:8113 reachable from ns3"
fi

((\${#errs[@]} == 0)) || exit 1
echo agos-ports-fwd-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  [[ $apply_rc == 0 ]] && grep -qx agos-ports-fwd-ok <<<"$out"
}

check_udp_and_range_listener_checks() {
  local out rc=0
  # Unlistening single UDP port must be refused by agos-check.
  out=$(apply_config "" 'Service { name: "udp-dead", run: "exec sleep infinity", ports: [Port { number: 8140, udp: true }] }' 2>&1) || rc=$?
  if ((rc == 0)); then
    echo "FAIL: unlistening single UDP port 8140 passed agos apply"
    return 1
  fi
  if [[ $out == *udp-dead* && $out == *8140* ]]; then
    :
  else
    echo "FAIL: refusal did not name udp-dead and 8140:"
    tail -n 20 <<<"$out"
    return 1
  fi

  # Single UDP port with a real listener passes.
  apply_config "" 'Service { name: "udp-live", run: "exec python3 /run/agos-port-probe.py udp-srv 8140 u8140", packages: ["python3"], ports: [Port { number: 8140, udp: true }] }' || return

  # TCP and UDP ranges without listeners pass.
  apply_config "" 'Service { name: "range-quiet", run: "exec sleep infinity", ports: [Port { number: 8141, to: 8143 }, Port { number: 8144, to: 8146, udp: true }] }' || return

  # Restore main_parts for subsequent checks.
  apply_config "$(main_parts)" "" || return
  echo agos-ports-listener-ok
}

check_bad_ipv4_leaves_both() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
orig=$(readlink -f /run/current-system)
bad=$(mktemp -d -p /run agos-ports4-bad.XXXXXX)
chmod 755 "$bad"
cleanup() {
  if [[ $(readlink -f /run/current-system) != "$orig" ]]; then
    ln -sfn "$orig" /run/current-system.new && mv -Tf /run/current-system.new /run/current-system || true
    systemctl restart firewall.service || true
  fi
  rm -rf "$bad"
}
trap cleanup EXIT

for entry in "$orig"/*; do
  name=${entry##*/}
  [[ $name == agos ]] || ln -s "$entry" "$bad/$name"
done
mkdir -p "$bad/agos"
for entry in "$orig/agos"/*; do
  name=${entry##*/}
  [[ $name == ports || $name == ports4 || $name == ports6 || $name == live ]] || ln -s "$entry" "$bad/agos/$name"
done

cat >"$bad/agos/ports6" <<'R6'
*filter
:agos-ports - [0:0]
:agos-forward - [0:0]
-A agos-ports -p tcp --dport 8130 -j ACCEPT
-A agos-forward -i podman+ -j RETURN
-A agos-forward -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
-A agos-forward -p tcp -m conntrack --ctstate DNAT --ctorigdstport 8130 -j RETURN
-A agos-forward -j DROP
COMMIT
R6

v4_before=$(iptables -S agos-ports)
v6_before=$(ip6tables -S agos-ports)
v4_fwd_before=$(iptables -S agos-forward 2>/dev/null || echo missing)
v6_fwd_before=$(ip6tables -S agos-forward 2>/dev/null || echo missing)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }

for kind in syntax kernel; do
  if [[ $kind == syntax ]]; then
    bad_rule='-A agos-ports -p tcp --dport 8130 --no-such-flag -j ACCEPT'
  else
    bad_rule='-A agos-ports -j agos-missing'
  fi
  cat >"$bad/agos/ports4" <<R4
*filter
:agos-ports - [0:0]
:agos-forward - [0:0]
-A agos-ports -p tcp --dport 8130 -j ACCEPT
$bad_rule
-A agos-forward -i podman+ -j RETURN
-A agos-forward -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
-A agos-forward -j DROP
COMMIT
R4
  hash=$(sha256sum "$bad/agos/ports4" "$bad/agos/ports6" | sha256sum | cut -d' ' -f1)
  printf 'ports %s\n' "$hash" >"$bad/agos/live"

  if [[ $kind == syntax ]]; then
    if iptables-restore --test --noflush <"$bad/agos/ports4" >/dev/null 2>&1; then
      miss "setup: syntax rule passed --test"
    fi
  else
    iptables-restore --test --noflush <"$bad/agos/ports4" >/dev/null 2>&1 || miss "setup: kernel rule failed --test"
  fi

  # A rollback can restore the same target, but replacing the link gives it a new inode.
  before=$(stat -c %i /run/current-system)
  if agos-activate "$bad" >"$bad/log" 2>&1; then
    miss "bad IPv4 ports4 ($kind) switch succeeded instead of failing"
  elif [[ -s $bad/log ]] && grep -q 'iptables-restore' "$bad/log"; then
    :
  else
    miss "bad IPv4 ports4 ($kind) did not report iptables-restore failure"
  fi
  [[ $(readlink -f /run/current-system) == "$orig" ]] || miss "current-system changed after bad $kind ports4"
  if [[ $kind == syntax ]]; then
    [[ $(stat -c %i /run/current-system) == "$before" ]] || miss "the switch began before testing ports4"
  else
    [[ $(stat -c %i /run/current-system) != "$before" ]] || miss "the kernel case did not reach the real switch"
  fi
  [[ $(iptables -S agos-ports) == "$v4_before" ]] || miss "IPv4 agos-ports changed after bad $kind ports4"
  [[ $(ip6tables -S agos-ports) == "$v6_before" ]] || miss "IPv6 agos-ports changed after bad $kind ports4"
  [[ $(iptables -S agos-forward 2>/dev/null || echo missing) == "$v4_fwd_before" ]] || miss "IPv4 agos-forward changed after bad $kind ports4"
  [[ $(ip6tables -S agos-forward 2>/dev/null || echo missing) == "$v6_fwd_before" ]] || miss "IPv6 agos-forward changed after bad $kind ports4"
done
((${#errs[@]} == 0)) || exit 1
echo agos-ports-bad-v4-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-bad-v4-ok <<<"$out"
}

check_reload_one_jump() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
# Tailscale can put an allow rule ahead of our jumps. A reload must keep their order.
declare -A before=()
allow=(-i p2 -p tcp --dport 8115 -j ACCEPT)
for tbl in iptables ip6tables; do
  "$tbl" -I FORWARD "${allow[@]}"
  before[$tbl]=$("$tbl" -S FORWARD)
done
allowed() {
  ip netns exec ns3 "$(</run/agos-python3)" /run/agos-port-probe.py tcp-cli 198.51.100.1 8115 "" WHO 1.0 | grep -q '^t8115:'
}
allowed || miss "the allow rule did not open 8115 before reload"
systemctl reload firewall.service
systemctl reload firewall.service
allowed || miss "the allow rule no longer opens 8115 after reload"
for tbl in iptables ip6tables; do
  inp=$("$tbl" -S INPUT)
  fw=$("$tbl" -S nixos-fw)
  [[ $("$tbl" -S FORWARD) == "${before[$tbl]}" ]] || miss "$tbl reordered FORWARD on reload"
  "$tbl" -D FORWARD "${allow[@]}"
  [[ $(grep -c ' -j nixos-fw$' <<<"$inp" || true) == 1 ]] || miss "$tbl INPUT jump to nixos-fw count != 1"
  [[ $(grep -c ' -j agos-ports$' <<<"$fw" || true) == 1 ]] || miss "$tbl nixos-fw jump to agos-ports count != 1"
done
((${#errs[@]} == 0)) || exit 1
echo agos-ports-reload-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-reload-ok <<<"$out" || return 1
  check_podman_ports
}

check_survives_restart() {
  halt
  up "$(<"$state/vm")" || return
  setup_env || return
  setup_containers || return
  check_rule_matrix || return
  check_podman_ports
}

check_undo_closes() {
  local out
  apply_config "$(main_parts), Part { ports: [Port { number: 8130 }] }" "" || return
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
[[ -f /run/current-system/agos/ports4 && -f /run/current-system/agos/ports6 ]] || miss "missing agos/ports4 or agos/ports6"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8130 "" WHO 0.8 >/dev/null 2>&1 || miss "8130 v4 did not open"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::1 8130 "" WHO 0.8 >/dev/null 2>&1 || miss "8130 v6 did not open"
((${#errs[@]} == 0)) || exit 1
echo agos-ports-open-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-open-ok <<<"$out" || return 1

  undo_within 1 || return
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8130 "" WHO 0.6 >/dev/null 2>&1; then
  miss "8130 v4 stayed open after undo"
fi
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::1 8130 "" WHO 0.6 >/dev/null 2>&1; then
  miss "8130 v6 stayed open after undo"
fi
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8090 "" WHO 0.8 >/dev/null 2>&1 || miss "8090 v4 did not stay open after undo"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::1 8090 "" WHO 0.8 >/dev/null 2>&1 || miss "8090 v6 did not stay open after undo"
((${#errs[@]} == 0)) || exit 1
echo agos-ports-undo-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-undo-ok <<<"$out"
}

check_open_conn_stays() {
  local out
  # Base generation has only 8090; next generation adds host port 8130 and root Podman port 8110.
  apply_config "Part { ports: [Port { number: 8090 }] }" "" || return
  apply_config "Part { ports: [Port { number: 8090 }, Port { number: 8110 }, Port { number: 8130 }] }" "" || return

  # Require ports4/ports6 and agos-forward before opening connections.
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
[[ -f /run/current-system/agos/ports4 && -f /run/current-system/agos/ports6 ]] || miss "missing agos/ports4 or agos/ports6"
if iptables -S agos-forward >/dev/null 2>&1; then
  :
else
  miss "iptables is missing chain agos-forward"
fi
rm -f /run/agos-conn-host.log /run/agos-conn-ctr.log /run/agos-conn.go
cat >/run/agos-conn-client.py <<'PY'
import os, socket, sys, time
port = int(sys.argv[1])
s = socket.create_connection(("192.0.2.1", port), timeout=2)
s.settimeout(5)
s.sendall(b"WHO\n")
print("before=" + s.recv(1024).decode().strip(), flush=True)
deadline = time.monotonic() + 30
while not os.path.exists("/run/agos-conn.go"):
    if time.monotonic() > deadline:
        raise TimeoutError("go flag never appeared")
    time.sleep(0.05)
s.sendall(b"WHO\n")
print("after=" + s.recv(1024).decode().strip(), flush=True)
s.close()
PY
setsid ip netns exec ns2 "$py" /run/agos-conn-client.py 8130 >/run/agos-conn-host.log 2>&1 </dev/null &
echo $! >/run/agos-conn-host.pid
setsid ip netns exec ns2 "$py" /run/agos-conn-client.py 8110 >/run/agos-conn-ctr.log 2>&1 </dev/null &
echo $! >/run/agos-conn-ctr.pid
timeout 5 bash -c 'until grep -q "^before=" /run/agos-conn-host.log && grep -q "^before=" /run/agos-conn-ctr.log; do sleep 0.05; done' || {
  miss "persistent connections did not establish: host=$(cat /run/agos-conn-host.log) ctr=$(cat /run/agos-conn-ctr.log)"
}
((${#errs[@]} == 0)) || {
  touch /run/agos-conn.go
  kill "$(</run/agos-conn-host.pid)" "$(</run/agos-conn-ctr.pid)" 2>/dev/null || true
  exit 1
}
echo agos-ports-conn-started
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-conn-started <<<"$out" || return 1

  # Close both 8130 (agos-ports) and 8110 (agos-forward) via agos undo.
  in_vm agos undo || {
    in_vm 'sudo touch /run/agos-conn.go' >/dev/null 2>&1 || true
    return 1
  }

  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
for port in 8130 8110; do
  if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 "$port" "" WHO 0.6 >/dev/null 2>&1; then
    miss "new connection to $port succeeded after agos undo"
  fi
done
touch /run/agos-conn.go
for pidfile in /run/agos-conn-host.pid /run/agos-conn-ctr.pid; do
  pid=$(<"$pidfile")
  timeout 5 bash -c "while kill -0 $pid 2>/dev/null; do sleep 0.05; done" || {
    miss "client pid $pid did not exit"
    kill "$pid" 2>/dev/null || true
  }
done
host_log=$(</run/agos-conn-host.log)
ctr_log=$(</run/agos-conn-ctr.log)
echo "host: $(tr '\n' ' ' <<<"$host_log")"
echo "ctr:  $(tr '\n' ' ' <<<"$ctr_log")"
grep -qx 'before=t8130:192.0.2.2' <<<"$host_log" || miss "host conn missing before=t8130:192.0.2.2"
grep -qx 'after=t8130:192.0.2.2' <<<"$host_log" || miss "host conn dropped after undo"
grep -qE '^before=t8110:' <<<"$ctr_log" || miss "root Podman conn missing before=t8110:*"
grep -qE '^after=t8110:' <<<"$ctr_log" || miss "root Podman conn dropped after undo"
rm -f /run/agos-conn.go /run/agos-conn-host.pid /run/agos-conn-ctr.pid /run/agos-conn-host.log /run/agos-conn-ctr.log /run/agos-conn-client.py
((${#errs[@]} == 0)) || exit 1
echo agos-ports-conn-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-conn-ok <<<"$out"
}

check_service_network_deny() {
  local svcs='
Service { name: "net-no", run: "exec sleep infinity", more: "[Service]\nIPAddressDeny=any\n" },
Service { name: "net-sub", run: "exec sleep infinity", more: "[Service]\nIPAddressDeny=192.0.2.0/24\n" },
Service { name: "net-yes", run: "exec sleep infinity" }
'
  apply_config "" "$svcs" || return
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
try_conn() { # UNIT HOST PORT
  local pid cg
  pid=$(systemctl show -P MainPID "$1")
  [[ -n $pid && $pid -gt 0 ]] || { echo "$1 not running"; return 2; }
  cg=$(<"/proc/$pid/cgroup")
  [[ $cg == *"/$1.service"* ]] || { echo "$1 pid $pid in unexpected cgroup: $cg"; return 2; }
  nsenter -t "$pid" -c -n -- "$py" /run/agos-port-probe.py tcp-cli "$2" "$3" "" WHO 1.0
}
# Opposite first: net-yes reaches ns2 (v4, v6) and ns3 (v4).
try_conn net-yes 192.0.2.2 443 | grep -q '^t443:' || miss "net-yes could not reach 192.0.2.2:443"
try_conn net-yes 2001:db8:1::2 443 | grep -q '^t443:' || miss "net-yes could not reach [2001:db8:1::2]:443"
try_conn net-yes 198.51.100.2 443 | grep -q '^t443:' || miss "net-yes could not reach 198.51.100.2:443"
# IPAddressDeny=any blocks v4, v6, and ns3.
if try_conn net-no 192.0.2.2 443 >/dev/null 2>&1; then miss "net-no reached 192.0.2.2:443"; fi
if try_conn net-no 2001:db8:1::2 443 >/dev/null 2>&1; then miss "net-no reached [2001:db8:1::2]:443"; fi
if try_conn net-no 198.51.100.2 443 >/dev/null 2>&1; then miss "net-no reached 198.51.100.2:443"; fi
# IPAddressDeny=192.0.2.0/24 blocks ns2 but allows ns3.
if try_conn net-sub 192.0.2.2 443 >/dev/null 2>&1; then miss "net-sub reached denied 192.0.2.2:443"; fi
try_conn net-sub 198.51.100.2 443 | grep -q '^t443:' || miss "net-sub could not reach allowed 198.51.100.2:443"
((${#errs[@]} == 0)) || exit 1
echo agos-ports-svc-deny-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-svc-deny-ok <<<"$out"
}

check_person_network_deny() {
  local out before_pid before_out status=0 restore_rc=0
  in_vm 'sudo systemctl stop agos-agent-sess >/dev/null 2>&1 || true; sudo systemctl reset-failed agos-agent-sess >/dev/null 2>&1 || true; systemd-run --quiet --user --unit=agos-agent-sess sleep infinity </dev/null' || return
  before_pid=$(in_vm 'systemctl --user show -P MainPID agos-agent-sess') || return
  [[ -n $before_pid && $before_pid -gt 0 ]] || { echo "agent session PID=$before_pid"; return 1; }

  before_out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
cg=\$(<"/proc/$before_pid/cgroup")
[[ \$cg == *"/user-1000.slice/"* ]] || { echo "agent session pid $before_pid not in user-1000.slice: \$cg"; exit 1; }
nsenter -t $before_pid -c -n -- "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 1.0 | grep -q '^t443:'
nsenter -t $before_pid -c -n -- "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::2 443 "" WHO 1.0 | grep -q '^t443:'
runuser -u agent -- "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 1.0 | grep -q '^t443:'
echo before-ok
EOF
) || { echo "$before_out"; return 1; }
  grep -qx before-ok <<<"$before_out" || { echo "$before_out"; return 1; }

  if apply_config "" 'Service { name: "user-1000.slice", run: "", more: "[Slice]\nIPAddressDeny=any\n" }'; then
    out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
errs=()
miss() { errs+=("\$1"); echo "MISS: \$1"; }
runtime=/run/user/\$(id -u agent)
after_pid=\$(runuser -u agent -- env XDG_RUNTIME_DIR="\$runtime" systemctl --user show -P MainPID agos-agent-sess) || after_pid=""
[[ \$after_pid == $before_pid ]] || miss "agent session PID changed: before=$before_pid after=\$after_pid"
if nsenter -t $before_pid -c -n -- "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 0.8 >/dev/null 2>&1; then
  miss "open agent session still reached 192.0.2.2:443"
fi
if nsenter -t $before_pid -c -n -- "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::2 443 "" WHO 0.8 >/dev/null 2>&1; then
  miss "open agent session still reached [2001:db8:1::2]:443"
fi
if runuser -u agent -- "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 0.8 >/dev/null 2>&1; then
  miss "new agent command still reached 192.0.2.2:443"
fi
if runuser -u agent -- "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::2 443 "" WHO 0.8 >/dev/null 2>&1; then
  miss "new agent command still reached [2001:db8:1::2]:443"
fi
# Opposite: root outside user-1000.slice still reaches both IPv4 and IPv6.
systemd-run --quiet --pipe --wait -- "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 1.0 | grep -q '^t443:' ||
  miss "root outside user-1000.slice could not reach 192.0.2.2:443"
systemd-run --quiet --pipe --wait -- "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::2 443 "" WHO 1.0 | grep -q '^t443:' ||
  miss "root outside user-1000.slice could not reach [2001:db8:1::2]:443"
((\${#errs[@]} == 0)) || exit 1
echo agos-ports-person-deny-ok
EOF
) || status=1
    echo "$out"
    ((status != 0)) || grep -qx agos-ports-person-deny-ok <<<"$out" || status=1
  else
    status=1
  fi

  # Restore user-1000.slice and verify agent network returns.
  apply_config "" "" || restore_rc=1
  if ((restore_rc == 0)); then
    remote_bash <<'EOF' | grep -q '^t443:' || restore_rc=1
py=$(</run/agos-python3)
runuser -u agent -- "$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 1.0
EOF
  fi
  in_vm 'systemctl --user stop agos-agent-sess >/dev/null 2>&1 || true' || true
  ((status == 0 && restore_rc == 0))
}

check_undo_to_legacy_ports() {
  local out
  apply_config 'Part { ports: [Port { number: 8130 }] }' "" || return
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
current=$(realpath /run/current-system)
[[ -f $current/agos/ports4 && -f $current/agos/ports6 ]] || miss "current system lacks agos/ports4 and agos/ports6"

old=$(mktemp -d)
cleanup() { chmod -R u+w "$old" 2>/dev/null || true; rm -rf "$old"; }
trap cleanup EXIT
tar -C /run/current-system --exclude=./agos/live --exclude=./agos/ports4 --exclude=./agos/ports6 -c . | tar -C "$old" -x
chmod -R u+w "$old/agos"
rm -f "$old/agos/ports"
cat >"$old/agos/ports" <<'R'
*filter
:agos-ports - [0:0]
-A agos-ports -p tcp --dport 22 -j ACCEPT
-A agos-ports -p tcp --dport 8090 -j ACCEPT
COMMIT
R
legacy=$(nix store add "$old")
agos-activate "$legacy"
agos-activate "$current"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8130 "" WHO 0.8 | grep -q '^t8130:'
agos undo
[[ /run/current-system -ef $legacy ]] || miss "undo did not restore the legacy system"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8090 "" WHO 0.8 >/dev/null 2>&1 || miss "legacy agos/ports did not open 8090 v4"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::1 8090 "" WHO 0.8 >/dev/null 2>&1 || miss "legacy agos/ports did not open 8090 v6"
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8130 "" WHO 0.6 >/dev/null 2>&1; then
  miss "8130 stayed open on legacy system"
fi
for tbl in iptables ip6tables; do
  fwd=$("$tbl" -S agos-forward 2>/dev/null || echo missing)
  [[ $fwd == "-N agos-forward" ]] || miss "legacy agos/ports left $tbl agos-forward as: $fwd"
done
((${#errs[@]} == 0)) || exit 1
echo agos-ports-legacy-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-legacy-ok <<<"$out"
}

expect_u5() { ((failed == 0)); }

tests() {
  setup_env
  setup_containers
  expect - "published Podman ports are closed and container reaches 443 before opening" check_podman_closed_before_open
  expect - "apply the port rules" apply_config "$(main_parts)" ""
  expect - "open to all, from address/CIDR, from interface, UDP, range and IPv6" check_rule_matrix
  expect - "Podman root and agent published ports (with from) open, unpublished blocked, 443 reachable" check_podman_ports
  expect - "TCP and UDP forwards keep other routes working and unpublished container ports closed" check_forward_services
  expect - "agos-check refuses an unlistening single UDP port and allows ranges" check_udp_and_range_listener_checks
  expect - "wrong IPv4-only ports4 leaves both IPv4 and IPv6 lists unchanged" check_bad_ipv4_leaves_both
  expect - "firewall reload keeps one jump per rule and preserves earlier allow rules" check_reload_one_jump
  expect - "all port and Podman rules survive a restart" check_survives_restart
  expect - "undo closes a newly opened port for IPv4 and IPv6" check_undo_closes
  expect - "an open connection stays when its port closes via undo (host and root Podman)" check_open_conn_stays
  expect - "service with IPAddressDeny loses network next to one with network" check_service_network_deny
  expect - "user-1000.slice IPAddressDeny=any cuts open agent session and new commands" check_person_network_deny
  expect - "undo to a system that has only agos/ports loads it and empties agos-forward" check_undo_to_legacy_ports
  expect U5 "all port, forwarding, isolation and rollback checks passed" expect_u5
}
