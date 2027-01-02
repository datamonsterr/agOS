# shellcheck shell=bash disable=SC2034,SC2154
# Ports (U5): the networks, listeners and containers that ports.sh and ports-changes.sh need, and a config with their rules.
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

expect_u5() { ((failed == 0)); }
