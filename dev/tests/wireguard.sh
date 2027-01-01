# shellcheck shell=bash disable=SC2034,SC2154
# WireGuard private networks without networkd (U24). dev/vm runs this.
builds=(wireguard-tools^out wireguard-tools^man)
try=$state/try
wg_name=mesh
wg_key_name=wg-mesh-key
wg_peer_ns=wg-peer
wg_host_ip=192.0.2.1
wg_peer_ip=192.0.2.2
wg_host_tun=198.18.0.1
wg_peer_tun=198.18.0.2
wg_second_tun=198.18.1.2
wg_port=51820

write_wg_config() { # PARTS (Blood list items)
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, parts: my_parts()/' "$try/config/machines.blood"
}

config_wg() { write_wg_config "$1" && apply "$try"; }

peer_block() { # PUBKEY ALLOWED_IPS [ENDPOINT]
  local block
  printf -v block '[Peer]\nPublicKey = %s\nAllowedIPs = %s\n' "$1" "$2"
  [[ -z ${3:-} ]] || printf -v block '%sEndpoint = %s\n' "$block" "$3"
  printf '%s' "$block"
}

blood_str() {
  jq -Rsa . <<<"$1"
}

put_wg_key() { # KEY_FILE_IN_VM
  in_vm "sudo bash -se -- '$wg_key_name' '$1'" <<'SH'
set -euo pipefail
[[ -d /run/agos/keys ]] || { echo "/run/agos/keys does not exist"; exit 1; }
tmp=$(mktemp -p /run agos-wg-key-XXXXXX)
trap 'rm -f "$tmp"' EXIT
cp "$2" "$tmp"
chmod 0600 "$tmp"
mv -f "$tmp" "/run/agos/keys/$1"
echo WG_KEY_SET
SH
}

setup_wg_peer() {
  local wg_bin=${built[0]}/bin/wg
  in_vm "sudo bash -se -- '$wg_bin' '$wg_peer_ns' '$wg_host_ip' '$wg_peer_ip' '$wg_host_tun' '$wg_peer_tun' '$wg_port'" <<'SH'
set -euo pipefail
wg=$1 ns=$2 hip=$3 pip=$4 htun=$5 ptun=$6 port=$7
dir=/run/agos-wg-test
rm -rf "$dir"
mkdir -p "$dir"
chmod 0700 "$dir"

umask 077
"$wg" genkey >"$dir/host.key"
"$wg" pubkey <"$dir/host.key" >"$dir/host.pub"
"$wg" genkey >"$dir/peer.key"
"$wg" pubkey <"$dir/peer.key" >"$dir/peer.pub"
"$wg" genkey >"$dir/peer2.key"
"$wg" pubkey <"$dir/peer2.key" >"$dir/peer2.pub"
"$wg" genkey >"$dir/wrong.key"
"$wg" pubkey <"$dir/wrong.key" >"$dir/wrong.pub"
printf 'not-a-valid-wg-key-%s\n' "$((6 * 7))" >"$dir/garbage.key"
chmod 0600 "$dir"/*.key

ip netns del "$ns" 2>/dev/null || true
ip link del veth-wgh 2>/dev/null || true
ip netns add "$ns"
ip link add veth-wgh type veth peer name veth-wgp netns "$ns"
ip addr add "$hip/24" dev veth-wgh
ip link set veth-wgh up
ip -n "$ns" link set lo up
ip -n "$ns" addr add "$pip/24" dev veth-wgp
ip -n "$ns" link set veth-wgp up

ip -n "$ns" link add dev wg0 type wireguard
ip -n "$ns" addr add "$ptun/24" dev wg0
host_pub=$(<"$dir/host.pub")
ip netns exec "$ns" "$wg" set wg0 listen-port "$port" private-key "$dir/peer.key" peer "$host_pub" allowed-ips "$htun/32"
ip -n "$ns" link set wg0 up

cat >"$dir/server.py" <<'PY'
import socket, sys, threading
addr = sys.argv[1]
token = sys.argv[2]

def oneshot():
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((addr, 19001))
    s.listen(8)
    while True:
        c, _ = s.accept()
        try:
            data = c.recv(1024).decode("utf-8", "replace").strip()
            c.sendall(f"wg-echo-{token}:{data}\n".encode())
        finally:
            c.close()

def persist():
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind((addr, 19002))
    s.listen(8)
    n = 0
    while True:
        c, _ = s.accept()
        n += 1
        cid = n
        def handle(conn, my_id):
            try:
                f = conn.makefile("rwb", buffering=0)
                while True:
                    line = f.readline()
                    if not line:
                        break
                    msg = line.decode("utf-8", "replace").strip()
                    f.write(f"pong:conn={my_id}:{msg}\n".encode())
            finally:
                conn.close()
        threading.Thread(target=handle, args=(c, cid), daemon=True).start()

threading.Thread(target=oneshot, daemon=True).start()
persist()
PY
token=$((6 * 7))
py=$(command -v python3)
ip_bin=$(command -v ip)
systemd-run --quiet --unit=agos-wg-peer-srv --collect -- "$ip_bin" netns exec "$ns" "$py" "$dir/server.py" "$ptun" "$token"
for _ in $(seq 1 50); do
  if ip netns exec "$ns" ss -Hltn 'sport = :19001' | grep -q . && ip netns exec "$ns" ss -Hltn 'sport = :19002' | grep -q .; then
    echo PEER_READY
    exit 0
  fi
  sleep 0.1
done
echo "peer echo servers did not start"
journalctl -u agos-wg-peer-srv --no-pager -n 20 -o cat || true
exit 1
SH
}

wireguard_two_namespaces_and_undo() {
  local p1 peer1 host_priv peer_pub part1
  local out
  out=$(setup_wg_peer) || { echo "$out"; return 1; }
  [[ $out == *PEER_READY* ]] || { echo "could not set up wg peer namespace: $out"; return 1; }
  in_vm 'if ip link show mesh >/dev/null 2>&1; then echo "mesh link already exists before apply"; exit 1; fi; echo NO_LINK_OK' || return 1

  config_wg "" || return 1
  put_wg_key /run/agos-wg-test/host.key || return 1

  peer_pub=$(in_vm 'sudo cat /run/agos-wg-test/peer.pub') || return 1
  host_priv=$(in_vm 'sudo cat /run/agos-wg-test/host.key') || return 1
  p1=$(peer_block "$peer_pub" "$wg_peer_tun/32" "$wg_peer_ip:$wg_port")
  peer1=$(blood_str "$p1")
  part1="wireguard(\"$wg_name\", \"$wg_host_tun/24\", \"$wg_key_name\", [$peer1])"
  config_wg "$part1" || return 1

  printf '%s' "$host_priv" | in_vm "sudo bash -c '
set -euo pipefail
secret=\$(cat)
name=\$1 htun=\$2 ptun=\$3 wg=\$4
for unit in \"wg-\$name.service\" \"wg-\$name-peers.service\"; do
  state=\$(systemctl show -P ActiveState \"\$unit\")
  [[ \$state == active ]] || { echo \"\$unit is \$state (want active)\"; exit 1; }
  user=\$(systemctl show -P User \"\$unit\")
  [[ -z \$user ]] || { echo \"\$unit User=\$user (want root/empty)\"; exit 1; }
  typ=\$(systemctl show -P Type \"\$unit\")
  [[ \$typ == oneshot ]] || { echo \"\$unit Type=\$typ (want oneshot)\"; exit 1; }
done
if compgen -G \"/etc/systemd/network/*\$name*\" >/dev/null; then
  echo \"unexpected networkd file for \$name\"
  exit 1
fi
ip -4 addr show dev \"\$name\" | grep -qF \"\$htun/24\" || { echo \"\$name missing address \$htun/24\"; ip addr show dev \"\$name\"; exit 1; }
ip route get \"\$ptun\" | grep -qF \"dev \$name\" || { echo \"route to \$ptun is not via \$name\"; ip route get \"\$ptun\"; exit 1; }

reply=\$(python3 -c \"import socket, sys; s=socket.create_connection((sys.argv[1], 19001), timeout=5); s.sendall(b\\\"hello-wg\\\\n\\\"); print(s.recv(1024).decode().strip()); s.close()\" \"\$ptun\")
[[ \$reply == \"wg-echo-42:hello-wg\" ]] || { echo \"unexpected reply over wireguard: \$reply\"; exit 1; }

hs=\$(\"\$wg\" show \"\$name\" latest-handshakes | awk \"{print \\\$2}\")
[[ -n \$hs && \$hs -gt 0 ]] || { echo \"no wireguard handshake recorded\"; \"\$wg\" show \"\$name\"; exit 1; }

jlog=\$(mktemp -p /run agos-wg-jlog-XXXXXX)
trap \"rm -f \\\$jlog\" EXIT
journalctl -b -u \"wg-\$name.service\" -u \"wg-\$name-peers.service\" --no-pager >\"\$jlog\"
if grep -qF -- \"\$secret\" \"\$jlog\"; then echo \"private key leaked in journal\"; exit 1; fi
if grep -rqF -- \"\$secret\" /etc /run/current-system/units /run/current-system/files 2>/dev/null; then
  echo \"private key leaked in /etc or system tree\"
  exit 1
fi
echo WG_TWO_NS_OK
' _ $(printf '%q ' "$wg_name" "$wg_host_tun" "$wg_peer_tun" "${built[0]}/bin/wg") || return 1"
  # Undo must remove the link and its route.
  in_vm 'agos undo' || return 1
  in_vm "sudo bash -se -- '$wg_name' '$wg_peer_tun'" <<'SH'
set -euo pipefail
name=$1 ptun=$2
if ip link show "$name" >/dev/null 2>&1; then
  echo "$name link still exists after undo"
  ip link show "$name"
  exit 1
fi
if ip route show "$ptun/32" | grep -q .; then
  echo "route to $ptun/32 still exists after undo"
  ip route show "$ptun/32"
  exit 1
fi
for unit in "wg-$name.service" "wg-$name-peers.service"; do
  state=$(systemctl show -P ActiveState "$unit")
  [[ $state != active ]] || { echo "$unit still active after undo"; exit 1; }
done
echo WG_UNDO_OK
SH
}

wireguard_new_peers_keep_connection() {
  local peer_pub peer2_pub p1 p2 peer1 peer2 part1 part2 before_link before_if after_link after_if before_peers after_peers wg_bin
  wg_bin=${built[0]}/bin/wg
  peer_pub=$(in_vm 'sudo cat /run/agos-wg-test/peer.pub') || return 1
  peer2_pub=$(in_vm 'sudo cat /run/agos-wg-test/peer2.pub') || return 1
  p1=$(peer_block "$peer_pub" "$wg_peer_tun/32" "$wg_peer_ip:$wg_port")
  p2=$(peer_block "$peer2_pub" "$wg_second_tun/32" "192.0.2.3:$wg_port")
  peer1=$(blood_str "$p1")
  peer2=$(blood_str "$p2")
  part1="wireguard(\"$wg_name\", \"$wg_host_tun/24\", \"$wg_key_name\", [$peer1])"
  part2="wireguard(\"$wg_name\", \"$wg_host_tun/24\", \"$wg_key_name\", [$peer1, $peer2])"

  config_wg "$part1" || return 1
  in_vm "sudo bash -se -- '$wg_peer_tun'" <<'SH'
set -euo pipefail
ptun=$1
rm -rf /run/agos-wg-conn
mkdir -p /run/agos-wg-conn
cat >/run/agos-wg-conn/hold.py <<'PY'
import os, socket, sys, time
ptun = sys.argv[1]
s = socket.create_connection((ptun, 19002), timeout=5)
f = s.makefile("rwb", buffering=0)
f.write(b"ping-1\n")
first = f.readline().decode().strip()
open("/run/agos-wg-conn/first", "w").write(first + "\n")
while not os.path.exists("/run/agos-wg-conn/go"):
    time.sleep(0.05)
f.write(b"ping-2\n")
second = f.readline().decode().strip()
open("/run/agos-wg-conn/second", "w").write(second + "\n")
s.close()
PY
py=$(command -v python3)
systemd-run --quiet --unit=agos-wg-hold --collect -- "$py" /run/agos-wg-conn/hold.py "$ptun"
for _ in $(seq 1 50); do [[ -s /run/agos-wg-conn/first ]] && break; sleep 0.1; done
[[ -s /run/agos-wg-conn/first ]] || { echo "hold client did not connect"; journalctl -u agos-wg-hold --no-pager -n 20 -o cat || true; exit 1; }
first=$(</run/agos-wg-conn/first)
[[ $first == "pong:conn=1:ping-1" ]] || { echo "unexpected first response: $first"; exit 1; }
echo CONN_OPEN_OK
SH
  local hold_rc=$?
  ((hold_rc == 0)) || return 1
  before_link=$(in_vm "systemctl show -P ExecMainStartTimestampMonotonic wg-$wg_name.service") || return 1
  before_peers=$(in_vm "systemctl show -P ExecMainStartTimestampMonotonic wg-$wg_name-peers.service") || return 1
  before_if=$(in_vm "cat /sys/class/net/$wg_name/ifindex") || return 1
  [[ -n $before_link && $before_link != 0 ]] || { echo "bad wg-$wg_name start timestamp: $before_link"; return 1; }

  config_wg "$part2" || return 1
  after_link=$(in_vm "systemctl show -P ExecMainStartTimestampMonotonic wg-$wg_name.service") || return 1
  after_peers=$(in_vm "systemctl show -P ExecMainStartTimestampMonotonic wg-$wg_name-peers.service") || return 1
  after_if=$(in_vm "cat /sys/class/net/$wg_name/ifindex") || return 1
  [[ $after_link == "$before_link" ]] || { echo "wg-$wg_name restarted on peer change: $before_link -> $after_link"; return 1; }
  [[ $after_if == "$before_if" ]] || { echo "$wg_name ifindex changed on peer change: $before_if -> $after_if"; return 1; }
  [[ $after_peers != "$before_peers" ]] || { echo "wg-$wg_name-peers did not re-run on peer change"; return 1; }

  in_vm "sudo bash -se -- '$wg_bin' '$wg_name' '$peer2_pub' '$wg_second_tun'" <<'SH'
set -euo pipefail
wg=$1 name=$2 p2=$3 tun2=$4
"$wg" show "$name" peers | grep -Fxq "$p2" || { echo "new peer missing from wg show"; "$wg" show "$name" peers; exit 1; }
ip route get "$tun2" | grep -qF "dev $name" || { echo "route to $tun2 missing"; ip route get "$tun2"; exit 1; }
touch /run/agos-wg-conn/go
for _ in $(seq 1 50); do [[ -s /run/agos-wg-conn/second ]] && break; sleep 0.1; done
second=$(</run/agos-wg-conn/second)
[[ $second == "pong:conn=1:ping-2" ]] || { echo "open connection broke across peer update: $second"; exit 1; }
echo CONN_KEPT_OK
SH
  local kept_rc=$?
  ((kept_rc == 0)) || return 1
  # Removing the second peer must sync it away without touching wg-mesh.
  config_wg "$part1" || return 1
  [[ $(in_vm "systemctl show -P ExecMainStartTimestampMonotonic wg-$wg_name.service") == "$before_link" ]] || { echo "wg-$wg_name restarted on peer removal"; return 1; }
  [[ $(in_vm "cat /sys/class/net/$wg_name/ifindex") == "$before_if" ]] || { echo "$wg_name ifindex changed on peer removal"; return 1; }
  in_vm "sudo bash -se -- '$wg_bin' '$wg_name' '$peer2_pub'" <<'SH'
set -euo pipefail
if "$1" show "$2" peers | grep -Fxq "$3"; then
  echo "removed peer still present after syncconf"
  exit 1
fi
echo PEER_REMOVED_OK
SH
}

wireguard_wrong_key() {
  local wg_bin=${built[0]}/bin/wg before_peers wrong_pub garbage
  wrong_pub=$(in_vm 'sudo cat /run/agos-wg-test/wrong.pub') || return 1
  before_peers=$(in_vm "systemctl show -P ExecMainStartTimestampMonotonic wg-$wg_name-peers.service") || return 1

  # Mismatched valid key: peer rejects handshake, traffic cannot pass.
  put_wg_key /run/agos-wg-test/wrong.key || return 1
  in_vm "sudo bash -se -- '$wg_bin' '$wg_name' '$wrong_pub' '$wg_peer_tun' '$before_peers'" <<'SH'
set -euo pipefail
wg=$1 name=$2 wpub=$3 ptun=$4 before=$5
for _ in $(seq 1 50); do
  now=$(systemctl show -P ExecMainStartTimestampMonotonic "wg-$name-peers.service")
  cur=$("$wg" show "$name" public-key 2>/dev/null || true)
  if [[ $now != "$before" && $cur == "$wpub" ]]; then break; fi
  sleep 0.1
done
cur=$("$wg" show "$name" public-key 2>/dev/null || true)
[[ $cur == "$wpub" ]] || { echo "wg-$name-peers did not load wrong key (cur=$cur want=$wpub)"; exit 1; }
if python3 -c "import socket; s=socket.create_connection(('$ptun', 19001), timeout=2); print(s.recv(64)); s.close()" 2>/dev/null; then
  echo "connection succeeded with a wrong WireGuard key"
  exit 1
fi
echo WRONG_KEY_BLOCKED
SH
  local wk_rc=$?
  ((wk_rc == 0)) || return 1

  # Invalid non-key text: wg-NAME-peers fails without leaking the text.
  garbage=$(in_vm 'sudo cat /run/agos-wg-test/garbage.key') || return 1
  before_peers=$(in_vm "systemctl show -P ExecMainStartTimestampMonotonic wg-$wg_name-peers.service") || return 1
  put_wg_key /run/agos-wg-test/garbage.key || return 1
  printf '%s' "$garbage" | in_vm "sudo bash -c '
set -euo pipefail
garbage=\$(cat)
name=\$1 before=\$2
for _ in \$(seq 1 50); do
  now=\$(systemctl show -P ExecMainStartTimestampMonotonic \"wg-\$name-peers.service\")
  state=\$(systemctl show -P ActiveState \"wg-\$name-peers.service\")
  if [[ \$now != \"\$before\" && \$state == failed ]]; then break; fi
  sleep 0.1
done
state=\$(systemctl show -P ActiveState \"wg-\$name-peers.service\")
[[ \$state == failed ]] || { echo \"wg-\$name-peers is \$state with garbage key (want failed)\"; exit 1; }
jlog=\$(mktemp -p /run agos-wg-bad-XXXXXX)
trap \"rm -f \\\$jlog\" EXIT
journalctl -b -u \"wg-\$name-peers.service\" --no-pager >\"\$jlog\"
if grep -qF -- \"\$garbage\" \"\$jlog\"; then echo \"garbage key leaked in journal\"; exit 1; fi
echo GARBAGE_KEY_FAILED
' _ $(printf '%q ' "$wg_name" "$before_peers")"
}

cleanup_wg() {
  in_vm "sudo bash -se -- '$wg_peer_ns' '$wg_key_name'" <<'SH'
set -euo pipefail
systemctl stop agos-wg-peer-srv agos-wg-hold 2>/dev/null || true
ip netns del "$1" 2>/dev/null || true
ip link del veth-wgh 2>/dev/null || true
rm -rf /run/agos-wg-test /run/agos-wg-conn "/run/agos/keys/$2"
SH
}

tests() {
  know "${built[@]}" || return 1
  expect - "wireguard joins two namespaces without leaking key and undo removes the link" wireguard_two_namespaces_and_undo
  expect - "wireguard updates peers without touching the link or dropping an open connection" wireguard_new_peers_keep_connection
  expect - "wireguard refuses a wrong key and blocks traffic with a mismatched key" wireguard_wrong_key
  cleanup_wg || true
}
