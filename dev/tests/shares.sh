# shellcheck shell=bash disable=SC2034,SC2154
# Shares (U36): NFSv4-only exports, port 2049 restricted to `to`, all_squash to agent (1000:100),
# read-only, spaces in folder names, above/beside denial, live edit while another share stays open,
# SIGKILL recovery, waiting client across server restart, undo within S3.3, and machine restart.
builds=(dev-nfs-utils)
try=$state/try

remote_bash() {
  in_vm 'f=$(mktemp /tmp/agos-shares-test.XXXXXX) && cat >"$f" && sudo bash -euo pipefail "$f" </dev/null; r=$?; rm -f "$f"; exit "$r"'
}

write_config() { # PARTS
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//open_ports: [], parts: my_parts()/' "$try/config/machines.blood"
}

apply_config() {
  write_config "$@" || return 1
  if ! apply "$try"; then
    in_vm 'sudo journalctl -b --no-pager -n 40 -t sh -t rpc.nfsd -t rpc.mountd -t nfsdcld -t exportfs' 2>/dev/null || true
    return 1
  fi
}

shares_main() {
  cat <<'EOF'
shares([
  Share { folder: "/srv/agos-share-ro", to: ["192.0.2.2", "2001:db8:1::2"] },
  Share { folder: "/srv/agos-share-rw", to: ["192.0.2.2", "2001:db8:1::2"], write: true },
  Share { folder: "/srv/agos-share-space/my folder", to: ["192.0.2.2"], write: true },
  Share { folder: "/srv/agos-share-ns3", to: ["198.51.100.2"], write: true },
])
EOF
}

shares_edited() {
  cat <<'EOF'
shares([
  Share { folder: "/srv/agos-share-ro", to: ["192.0.2.2", "2001:db8:1::2"], write: true },
  Share { folder: "/srv/agos-share-rw", to: ["192.0.2.2", "2001:db8:1::2"], write: true },
  Share { folder: "/srv/agos-share-space/my folder", to: ["192.0.2.2"], write: true },
])
EOF
}

setup_net() {
  local nfs_farm=${built[0]} out
  out=$(remote_bash 2>&1 <<EOF
farm=$nfs_farm
mount_bin=\$(echo "\$farm"/*/bin/mount.nfs4)
nfs_bin=\$(dirname "\$(readlink -f "\$mount_bin")")
[[ -x \$nfs_bin/mount.nfs4 ]] || { echo "missing mount.nfs4 in \$farm"; exit 1; }
echo "\$nfs_bin" >/run/agos-nfs-bin

cat >/run/agos-share-probe.py <<'PY'
import socket, sys

def tcp_try(host, port, src, timeout):
    fam = socket.AF_INET6 if ":" in host else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_STREAM)
    s.settimeout(timeout)
    if src:
        s.bind((src, 0))
    try:
        s.connect((host, port))
        print("OPEN")
    except (TimeoutError, socket.timeout):
        print("TIMEOUT")
    except OSError as e:
        print(f"ERR:{e.errno}:{e.strerror}")
    finally:
        s.close()

def udp_try(host, port, src, timeout):
    fam = socket.AF_INET6 if ":" in host else socket.AF_INET
    s = socket.socket(fam, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    if src:
        s.bind((src, 0))
    try:
        # Minimal ONC RPC NULL call header (xid=1, call, rpc=2, prog=100003, vers=4, proc=0)
        pkt = bytes.fromhex("000000010000000000000002000186a3000000040000000000000000000000000000000000000000")
        s.sendto(pkt, (host, port))
        data, _ = s.recvfrom(4096)
        print(f"OPEN:{len(data)}")
    except (TimeoutError, socket.timeout):
        print("TIMEOUT")
    except OSError as e:
        print(f"ERR:{e.errno}:{e.strerror}")
    finally:
        s.close()

cmd, host, port, src, timeout = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], float(sys.argv[5])
if cmd == "tcp":
    tcp_try(host, port, src, timeout)
elif cmd == "udp":
    udp_try(host, port, src, timeout)
else:
    sys.exit(f"unknown cmd: {cmd}")
PY
chmod 644 /run/agos-share-probe.py

for ns in ns2 ns3; do ip netns del "\$ns" 2>/dev/null || true; done
for link in p1 p2; do ip link del "\$link" 2>/dev/null || true; done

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

py=\$(readlink -f "\$(command -v python3 || true)" || true)
[[ -n \$py && -x \$py ]] || { echo "missing python3 in sudo PATH=\$PATH"; exit 1; }
echo "\$py" >/run/agos-python3
echo agos-shares-net-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-net-ok <<<"$out" || { echo "net setup missing marker"; return 1; }
}

setup_folders() {
  local tok_ro tok_space tok_ns3 tok_secret tok_above out
  tok_ro="ro-$((6 * 7))-seed"
  tok_rw="rw-$((7 * 9))-seed"
  tok_space="space-$((8 * 11))-seed"
  tok_ns3="ns3-$((9 * 13))-seed"
  tok_secret="secret-$((11 * 17))-hidden"
  tok_above="above-$((13 * 19))-hidden"
  out=$(remote_bash 2>&1 <<EOF
rm -rf /srv/agos-share-ro /srv/agos-share-rw /srv/agos-share-space /srv/agos-share-ns3 /srv/agos-share-secret /srv/agos-above.txt
install -d -m 0755 -o 1000 -g 100 /srv/agos-share-ro /srv/agos-share-rw /srv/agos-share-space "/srv/agos-share-space/my folder" /srv/agos-share-ns3 /srv/agos-share-secret
printf '%s\n' '$tok_ro' >/srv/agos-share-ro/readme.txt
printf '%s\n' '$tok_rw' >/srv/agos-share-rw/seed.txt
printf '%s\n' '$tok_space' >"/srv/agos-share-space/my folder/space.txt"
printf '%s\n' '$tok_ns3' >/srv/agos-share-ns3/peer.txt
printf '%s\n' '$tok_secret' >/srv/agos-share-secret/secret.txt
printf '%s\n' '$tok_above' >/srv/agos-above.txt
chown 1000:100 /srv/agos-share-ro/readme.txt /srv/agos-share-rw/seed.txt "/srv/agos-share-space/my folder/space.txt" /srv/agos-share-ns3/peer.txt /srv/agos-share-secret/secret.txt /srv/agos-above.txt
chmod 0644 /srv/agos-share-ro/readme.txt /srv/agos-share-rw/seed.txt "/srv/agos-share-space/my folder/space.txt" /srv/agos-share-ns3/peer.txt /srv/agos-share-secret/secret.txt /srv/agos-above.txt
printf '%s\n' '$tok_ro' >/run/agos-tok-ro
printf '%s\n' '$tok_rw' >/run/agos-tok-rw
printf '%s\n' '$tok_space' >/run/agos-tok-space
printf '%s\n' '$tok_ns3' >/run/agos-tok-ns3
printf '%s\n' '$tok_secret' >/run/agos-tok-secret
printf '%s\n' '$tok_above' >/run/agos-tok-above
echo agos-shares-folders-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-folders-ok <<<"$out" || { echo "folder setup missing marker"; return 1; }
}

setup_env() {
  know "${built[@]}" || return 1
  setup_net || return 1
  setup_folders || return 1
}

# Shared shell helper loaded inside remote_bash to discover the 4 share services dynamically.
discover_units='
find_share_unit() {
  local needle=$1 unit
  [[ -f /run/current-system/agos/services ]] || return 1
  while read -r unit _; do
    [[ $unit == *.service ]] || continue
    if systemctl cat "$unit" 2>/dev/null | grep -Fq "$needle"; then
      echo "$unit"
      return 0
    fi
  done </run/current-system/agos/services
  return 1
}
require_share_units() {
  UNIT_MOUNTD=$(find_share_unit "rpc.mountd") || { echo "MISS: no service runs rpc.mountd"; exit 1; }
  UNIT_CLD=$(find_share_unit "nfsdcld") || { echo "MISS: no service runs nfsdcld"; exit 1; }
  UNIT_NFSD=$(find_share_unit "rpc.nfsd") || { echo "MISS: no service runs rpc.nfsd"; exit 1; }
  UNIT_EXPORT=$(find_share_unit "exportfs -ra") || { echo "MISS: no service runs exportfs -ra"; exit 1; }
  for u in "$UNIT_MOUNTD" "$UNIT_CLD" "$UNIT_NFSD" "$UNIT_EXPORT"; do
    systemctl is-active --quiet "$u" || { echo "MISS: $u is not active"; systemctl status --no-pager "$u" || true; exit 1; }
  done
}
nfs_mount() {
  local ns=$1 src=$2 mnt=$3 opts=${4:-nfsvers=4,timeo=20,retrans=2,retry=0,soft} fstype
  mkdir -p "$mnt"
  nsenter --net="/var/run/netns/$ns" "$nfs_bin/mount.nfs4" "$src" "$mnt" -o "$opts" </dev/null || return 1
  mountpoint -q "$mnt" || { echo "MISS: $mnt is not mounted after mount.nfs4"; return 1; }
  fstype=$(stat -f -c %T "$mnt")
  [[ $fstype == nfs* ]] || { echo "MISS: $mnt fstype is $fstype (want nfs*)"; return 1; }
}
nfs_umount() {
  local mnt=$1
  if mountpoint -q "$mnt" 2>/dev/null; then
    umount -l "$mnt" 2>/dev/null || umount -f "$mnt" 2>/dev/null || true
  fi
}
'

check_closed_before() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
nfs_bin=$(</run/agos-nfs-bin)
for proto in tcp udp; do
  r=$(ip netns exec ns2 "$py" /run/agos-share-probe.py "$proto" 192.0.2.1 2049 192.0.2.2 0.8)
  if [[ $r == OPEN* ]]; then
    echo "FAIL: $proto 2049 was open before apply: $r"
    exit 1
  fi
done
mnt=$(mktemp -d /tmp/agos-mnt-before.XXXXXX)
trap 'umount -l "$mnt" 2>/dev/null || true; rmdir "$mnt" 2>/dev/null || true' EXIT
if timeout 5 nsenter --net=/var/run/netns/ns2 "$nfs_bin/mount.nfs4" 192.0.2.1:/srv/agos-share-rw "$mnt" -o nfsvers=4,timeo=10,retrans=1,retry=0,soft </dev/null 2>/dev/null; then
  echo "FAIL: mounted share before apply"
  exit 1
fi
echo agos-shares-closed-before-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-closed-before-ok <<<"$out"
}

check_shares_basic() {
  local out tok_u0 tok_u2000 tok_v6 tok_ns3_w
  tok_u0="uid0-$((17 * 19))"
  tok_u2000="uid2000-$((23 * 29))"
  tok_v6="v6-$((31 * 37))"
  tok_ns3_w="ns3w-$((41 * 43))"
  out=$(remote_bash 2>&1 <<EOF
nfs_bin=\$(</run/agos-nfs-bin)
$discover_units
require_share_units
mnt_rw=\$(mktemp -d /tmp/agos-mnt-rw.XXXXXX)
mnt_ro=\$(mktemp -d /tmp/agos-mnt-ro.XXXXXX)
mnt_v6=\$(mktemp -d /tmp/agos-mnt-v6.XXXXXX)
mnt_ns3=\$(mktemp -d /tmp/agos-mnt-ns3.XXXXXX)
mnt_v3=\$(mktemp -d /tmp/agos-mnt-v3.XXXXXX)
cleanup() {
  nfs_umount "\$mnt_rw"; nfs_umount "\$mnt_ro"; nfs_umount "\$mnt_v6"; nfs_umount "\$mnt_ns3"; nfs_umount "\$mnt_v3"
  rmdir "\$mnt_rw" "\$mnt_ro" "\$mnt_v6" "\$mnt_ns3" "\$mnt_v3" 2>/dev/null || true
}
trap cleanup EXIT

# 1. Read-write share from allowed IPv4 192.0.2.2: read seed, write as uid 0 and uid 2000.
nfs_mount ns2 192.0.2.1:/srv/agos-share-rw "\$mnt_rw"
got=\$(cat "\$mnt_rw/seed.txt")
want=\$(</run/agos-tok-rw)
[[ \$got == "\$want" ]] || { echo "MISS: rw seed got '\$got' want '\$want'"; exit 1; }

printf '%s\n' '$tok_u0' >"\$mnt_rw/from-root.txt"
ip netns exec ns2 setpriv --reuid=2000 --regid=2000 --clear-groups sh -c 'printf "%s\n" "\$1" >"\$2/from-2000.txt"' _ '$tok_u2000' "\$mnt_rw"
for f_tok in "from-root.txt:$tok_u0" "from-2000.txt:$tok_u2000"; do
  f=\${f_tok%%:*} t=\${f_tok#*:}
  owner=\$(stat -c '%u:%g' "/srv/agos-share-rw/\$f")
  [[ \$owner == 1000:100 ]] || { echo "MISS: \$f owner is \$owner (want 1000:100)"; exit 1; }
  [[ \$(cat "/srv/agos-share-rw/\$f") == "\$t" ]] || { echo "MISS: \$f content mismatch"; exit 1; }
done

# 2. Read-only share from allowed 192.0.2.2: read works, writes as uid 0 and uid 2000 fail with EROFS.
nfs_mount ns2 192.0.2.1:/srv/agos-share-ro "\$mnt_ro"
got=\$(cat "\$mnt_ro/readme.txt")
want=\$(</run/agos-tok-ro)
[[ \$got == "\$want" ]] || { echo "MISS: ro readme got '\$got' want '\$want'"; exit 1; }

if err=\$(ip netns exec ns2 sh -c 'echo bad >"\$1/nope-root"' _ "\$mnt_ro" 2>&1); then
  echo "MISS: uid 0 wrote to read-only share"
  exit 1
fi
[[ \$err == *"Read-only file system"* ]] || { echo "MISS: ro root write error was '\$err'"; exit 1; }

if err=\$(ip netns exec ns2 setpriv --reuid=2000 --regid=2000 --clear-groups sh -c 'echo bad >"\$1/nope-2000"' _ "\$mnt_ro" 2>&1); then
  echo "MISS: uid 2000 wrote to read-only share"
  exit 1
fi
[[ \$err == *"Read-only file system"* ]] || { echo "MISS: ro uid 2000 write error was '\$err'"; exit 1; }

# 3. Allowed IPv6 2001:db8:1::2 can mount and write (squashed to 1000:100).
nfs_mount ns2 '[2001:db8:1::1]:/srv/agos-share-rw' "\$mnt_v6"
printf '%s\n' '$tok_v6' >"\$mnt_v6/from-v6.txt"
[[ \$(stat -c '%u:%g' /srv/agos-share-rw/from-v6.txt) == 1000:100 ]] || { echo "MISS: v6 file not owned by 1000:100"; exit 1; }
[[ \$(cat /srv/agos-share-rw/from-v6.txt) == '$tok_v6' ]] || { echo "MISS: v6 file content mismatch"; exit 1; }

# 4. Allowed ns3 (198.51.100.2) can mount and write /srv/agos-share-ns3, squashed to 1000:100.
nfs_mount ns3 198.51.100.1:/srv/agos-share-ns3 "\$mnt_ns3"
[[ \$(cat "\$mnt_ns3/peer.txt") == "\$(</run/agos-tok-ns3)" ]] || { echo "MISS: ns3 seed mismatch"; exit 1; }
ip netns exec ns3 setpriv --reuid=2000 --regid=2000 --clear-groups sh -c 'printf "%s\n" "\$1" >"\$2/ns3-2000.txt"' _ '$tok_ns3_w' "\$mnt_ns3"
[[ \$(stat -c '%u:%g' /srv/agos-share-ns3/ns3-2000.txt) == 1000:100 ]] || { echo "MISS: ns3 file not owned by 1000:100"; exit 1; }

# 5. NFSv4 only: NFSv3 and NFSv2 mounts from allowed 192.0.2.2 must fail.
for ver in 3 2; do
  if timeout 5 nsenter --net=/var/run/netns/ns2 "\$nfs_bin/mount.nfs" 192.0.2.1:/srv/agos-share-rw "\$mnt_v3" -o "nfsvers=\$ver,nolock,timeo=10,retrans=1,retry=0,soft" </dev/null 2>/dev/null; then
    echo "MISS: NFSv\$ver mount succeeded (must be NFSv4 only)"
    exit 1
  fi
done
echo agos-shares-basic-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-basic-ok <<<"$out"
}

check_blocked_ports() {
  local out
  out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
nfs_bin=\$(</run/agos-nfs-bin)
$discover_units
require_share_units
mnt=\$(mktemp -d /tmp/agos-mnt-deny.XXXXXX)
cleanup() {
  nfs_umount "\$mnt"
  rmdir "\$mnt" 2>/dev/null || true
  ip -n ns2 route replace 192.0.2.0/24 dev n2 src 192.0.2.2 2>/dev/null || true
  ip -n ns2 route del 192.0.2.1/32 2>/dev/null || true
  ip -n ns2 -6 route del 2001:db8:1::1/128 2>/dev/null || true
}
trap cleanup EXIT

# Collect every listening TCP and UDP port (excluding SSH 22).
mapfile -t ports < <(ss -Hlntu | awk '{
  proto=\$1; addr=\$5;
  sub(/.*:/, "", addr);
  if (addr ~ /^[0-9]+\$/ && addr != 22) print proto " " addr
}' | sort -u)
# Always include 2049 and 111 even if not listening.
ports+=("tcp 2049" "udp 2049" "tcp 111" "udp 111")
mapfile -t ports < <(printf '%s\n' "\${ports[@]}" | sort -u)

errs=()
for entry in "\${ports[@]}"; do
  proto=\${entry%% *} port=\${entry#* }
  r=\$(ip netns exec ns2 "\$py" /run/agos-share-probe.py "\$proto" 192.0.2.1 "\$port" 192.0.2.3 0.6)
  if [[ \$r == OPEN* ]]; then
    errs+=("192.0.2.3 reached \$proto \$port: \$r")
  fi
  r6=\$(ip netns exec ns2 "\$py" /run/agos-share-probe.py "\$proto" 2001:db8:1::1 "\$port" 2001:db8:1::3 0.6)
  if [[ \$r6 == OPEN* ]]; then
    errs+=("2001:db8:1::3 reached \$proto \$port: \$r6")
  fi
  if [[ \$port != 2049 ]]; then
    r3=\$(ip netns exec ns3 "\$py" /run/agos-share-probe.py "\$proto" 198.51.100.1 "\$port" 198.51.100.2 0.6)
    if [[ \$r3 == OPEN* ]]; then
      errs+=("ns3 reached non-2049 \$proto \$port: \$r3")
    fi
  fi
done

# Unauthorized source IP 192.0.2.3 on same interface cannot mount /srv/agos-share-rw.
ip -n ns2 route replace 192.0.2.1/32 dev n2 src 192.0.2.3
if timeout 5 nsenter --net=/var/run/netns/ns2 "\$nfs_bin/mount.nfs4" 192.0.2.1:/srv/agos-share-rw "\$mnt" -o nfsvers=4,timeo=10,retrans=1,retry=0,soft </dev/null 2>/dev/null; then
  errs+=("unauthorized 192.0.2.3 mounted /srv/agos-share-rw")
  nfs_umount "\$mnt"
fi
ip -n ns2 route del 192.0.2.1/32

# ns3 is allowed only /srv/agos-share-ns3, NOT /srv/agos-share-rw.
if timeout 5 nsenter --net=/var/run/netns/ns3 "\$nfs_bin/mount.nfs4" 192.0.2.1:/srv/agos-share-rw "\$mnt" -o nfsvers=4,timeo=10,retrans=1,retry=0,soft </dev/null 2>/dev/null; then
  errs+=("ns3 mounted /srv/agos-share-rw via 192.0.2.1")
  nfs_umount "\$mnt"
fi
if timeout 5 nsenter --net=/var/run/netns/ns3 "\$nfs_bin/mount.nfs4" 198.51.100.1:/srv/agos-share-rw "\$mnt" -o nfsvers=4,timeo=10,retrans=1,retry=0,soft </dev/null 2>/dev/null; then
  errs+=("ns3 mounted /srv/agos-share-rw via 198.51.100.1")
  nfs_umount "\$mnt"
fi

if ((\${#errs[@]})); then
  printf 'MISS: %s\n' "\${errs[@]}"
  exit 1
fi
echo agos-shares-blocked-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-blocked-ok <<<"$out"
}

check_above_and_beside() {
  local out
  out=$(remote_bash 2>&1 <<EOF
nfs_bin=\$(</run/agos-nfs-bin)
$discover_units
require_share_units
mnt=\$(mktemp -d /tmp/agos-mnt-escape.XXXXXX)
trap 'nfs_umount "\$mnt"; rmdir "\$mnt" 2>/dev/null || true' EXIT
secret=\$(</run/agos-tok-secret)
above=\$(</run/agos-tok-above)

# Beside the share: must fail outright.
for path in /srv/agos-share-secret /srv/agos-share-rw/../agos-share-secret; do
  if timeout 5 nsenter --net=/var/run/netns/ns2 "\$nfs_bin/mount.nfs4" "192.0.2.1:\$path" "\$mnt" -o nfsvers=4,timeo=10,retrans=1,retry=0,soft </dev/null 2>/dev/null; then
    echo "MISS: mounted unshared path \$path"
    exit 1
  fi
done

# Above the share: either mount fails, or pseudo-root hides unshared siblings and parent files and is read-only.
for path in /srv /; do
  if timeout 5 nsenter --net=/var/run/netns/ns2 "\$nfs_bin/mount.nfs4" "192.0.2.1:\$path" "\$mnt" -o nfsvers=4,timeo=10,retrans=1,retry=0,soft </dev/null 2>/dev/null; then
    mountpoint -q "\$mnt" || { echo "MISS: \$path mount vanished before check"; exit 1; }
    if [[ -e "\$mnt/agos-share-secret/secret.txt" || -e "\$mnt/srv/agos-share-secret/secret.txt" ]]; then
      echo "MISS: \$path mount exposed agos-share-secret"
      exit 1
    fi
    if [[ -e "\$mnt/agos-above.txt" || -e "\$mnt/srv/agos-above.txt" ]]; then
      echo "MISS: \$path mount exposed agos-above.txt"
      exit 1
    fi
    if grep -rqsF "\$secret" "\$mnt/agos-share-secret" "\$mnt/srv/agos-share-secret" 2>/dev/null; then
      echo "MISS: \$path mount leaked secret token"
      exit 1
    fi
    if grep -qsF "\$above" "\$mnt/agos-above.txt" "\$mnt/srv/agos-above.txt" 2>/dev/null; then
      echo "MISS: \$path mount leaked above token"
      exit 1
    fi
    if sh -c 'echo x >"\$1/agos-escape-write"' _ "\$mnt" 2>/dev/null; then
      echo "MISS: \$path pseudo-root allowed writing"
      exit 1
    fi
    nfs_umount "\$mnt"
  fi
done
echo agos-shares-escape-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-escape-ok <<<"$out"
}

check_space_folder() {
  local out tok
  tok="spacew-$((47 * 53))"
  out=$(remote_bash 2>&1 <<EOF
nfs_bin=\$(</run/agos-nfs-bin)
$discover_units
require_share_units
mnt=\$(mktemp -d /tmp/agos-mnt-space.XXXXXX)
trap 'nfs_umount "\$mnt"; rmdir "\$mnt" 2>/dev/null || true' EXIT
nfs_mount ns2 "192.0.2.1:/srv/agos-share-space/my folder" "\$mnt"
got=\$(cat "\$mnt/space.txt")
want=\$(</run/agos-tok-space)
[[ \$got == "\$want" ]] || { echo "MISS: space folder seed got '\$got' want '\$want'"; exit 1; }
ip netns exec ns2 setpriv --reuid=2000 --regid=2000 --clear-groups sh -c 'printf "%s\n" "\$1" >"\$2/wrote space.txt"' _ '$tok' "\$mnt"
owner=\$(stat -c '%u:%g' "/srv/agos-share-space/my folder/wrote space.txt")
[[ \$owner == 1000:100 ]] || { echo "MISS: space file owner \$owner (want 1000:100)"; exit 1; }
[[ \$(cat "/srv/agos-share-space/my folder/wrote space.txt") == '$tok' ]] || { echo "MISS: space file content mismatch"; exit 1; }
echo agos-shares-space-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-space-ok <<<"$out"
}

check_undo_open_file() {
  local out
  # Hold a file open in ns2 while undo runs.
  out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
nfs_bin=\$(</run/agos-nfs-bin)
$discover_units
require_share_units
rm -rf /tmp/agos-undo-mnt /run/agos-undo-holder.pid
mkdir -p /tmp/agos-undo-mnt
nfs_mount ns2 192.0.2.1:/srv/agos-share-rw /tmp/agos-undo-mnt nfsvers=4,timeo=10,retrans=1,retry=0,soft
ip netns exec ns2 "\$py" -c '
import os, time
f = open("/tmp/agos-undo-mnt/open-during-undo.txt", "w+")
f.write("open\n")
f.flush()
os.fsync(f.fileno())
with open("/run/agos-undo-holder.pid", "w") as p:
    p.write(str(os.getpid()))
time.sleep(30)
' </dev/null >/dev/null 2>&1 &
for _ in \$(seq 50); do [[ -s /run/agos-undo-holder.pid ]] && break; sleep 0.05; done
[[ -s /run/agos-undo-holder.pid ]] || { echo "MISS: holder did not open file"; exit 1; }
echo "\$UNIT_MOUNTD \$UNIT_CLD \$UNIT_NFSD \$UNIT_EXPORT" >/run/agos-undo-units
echo agos-shares-holder-ok
EOF
) || { echo "$out"; return 1; }
  grep -qx agos-shares-holder-ok <<<"$out" || { echo "$out"; return 1; }

  local undo_rc=0
  undo_within 1 || undo_rc=$?

  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
nfs_bin=$(</run/agos-nfs-bin)
units=$(</run/agos-undo-units)
if [[ -s /run/agos-undo-holder.pid ]]; then
  kill -KILL "$(</run/agos-undo-holder.pid)" 2>/dev/null || true
fi
umount -l /tmp/agos-undo-mnt 2>/dev/null || true
rmdir /tmp/agos-undo-mnt 2>/dev/null || true
rm -f /run/agos-undo-holder.pid /run/agos-undo-units

for u in $units; do
  state=$(systemctl show -P ActiveState "$u" 2>/dev/null || echo inactive)
  if [[ $state == active || $state == activating ]]; then
    echo "MISS: $u still $state after undo"
    exit 1
  fi
done
for host in 192.0.2.1 2001:db8:1::1; do
  r=$(ip netns exec ns2 "$py" /run/agos-share-probe.py tcp "$host" 2049 "" 0.6)
  if [[ $r == OPEN* ]]; then
    echo "MISS: port 2049 still open on $host after undo: $r"
    exit 1
  fi
done
echo agos-shares-undo-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  [[ $undo_rc == 0 ]] && grep -qx agos-shares-undo-ok <<<"$out"
}

check_change_one_share() {
  local out before_pids tok_keep tok_ro_new
  tok_keep="keep-$((59 * 61))"
  tok_ro_new="ro-now-rw-$((67 * 71))"

  # Open /srv/agos-share-rw in ns2 and record daemon PIDs before applying the edit.
  out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
nfs_bin=\$(</run/agos-nfs-bin)
$discover_units
require_share_units
rm -rf /tmp/agos-keep-mnt /run/agos-keep-go /run/agos-keep-done /run/agos-keep-err
mkdir -p /tmp/agos-keep-mnt
nfs_mount ns2 192.0.2.1:/srv/agos-share-rw /tmp/agos-keep-mnt nfsvers=4,timeo=20,retrans=2,retry=0,soft
ip netns exec ns2 "\$py" -c '
import os, time
f = open("/tmp/agos-keep-mnt/kept-open.txt", "w+")
f.write("before\n")
f.flush()
os.fsync(f.fileno())
with open("/run/agos-keep-ready", "w") as r:
    r.write("ready\n")
for _ in range(300):
    if os.path.exists("/run/agos-keep-go"):
        break
    time.sleep(0.05)
try:
    f.write("$tok_keep\n")
    f.flush()
    os.fsync(f.fileno())
    f.seek(0)
    data = f.read()
    with open("/run/agos-keep-done", "w") as d:
        d.write(data)
except Exception as e:
    with open("/run/agos-keep-err", "w") as err:
        err.write(repr(e))
finally:
    f.close()
' </dev/null >/dev/null 2>&1 &
for _ in \$(seq 50); do [[ -s /run/agos-keep-ready ]] && break; sleep 0.05; done
[[ -s /run/agos-keep-ready ]] || { echo "MISS: keep-open client not ready"; exit 1; }
for u in "\$UNIT_MOUNTD" "\$UNIT_CLD" "\$UNIT_NFSD"; do
  echo "\$u=\$(systemctl show -P MainPID "\$u")"
done >/run/agos-share-pids
cat /run/agos-share-pids
echo agos-shares-change-setup-ok
EOF
) || { echo "$out"; return 1; }
  grep -qx agos-shares-change-setup-ok <<<"$out" || { echo "$out"; return 1; }

  apply_config "$(shares_edited)" || return 1

  out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
nfs_bin=\$(</run/agos-nfs-bin)
$discover_units
require_share_units
mnt_ro=\$(mktemp -d /tmp/agos-mnt-ro2.XXXXXX)
mnt_ns3=\$(mktemp -d /tmp/agos-mnt-ns3-2.XXXXXX)
cleanup() {
  nfs_umount /tmp/agos-keep-mnt; nfs_umount "\$mnt_ro"; nfs_umount "\$mnt_ns3"
  rmdir /tmp/agos-keep-mnt "\$mnt_ro" "\$mnt_ns3" 2>/dev/null || true
  rm -f /run/agos-keep-ready /run/agos-keep-go /run/agos-keep-done /run/agos-keep-err /run/agos-share-pids
}
trap cleanup EXIT

# 1. Daemons did not restart.
while IFS='=' read -r u old_pid; do
  now_pid=\$(systemctl show -P MainPID "\$u")
  if [[ \$now_pid != "\$old_pid" ]]; then
    echo "MISS: \$u restarted (PID \$old_pid -> \$now_pid)"
    exit 1
  fi
done </run/agos-share-pids

# 2. The open file descriptor on the untouched share still writes and reads back.
: >/run/agos-keep-go
for _ in \$(seq 100); do
  [[ -s /run/agos-keep-done || -s /run/agos-keep-err ]] && break
  sleep 0.05
done
if [[ -s /run/agos-keep-err ]]; then
  echo "MISS: kept-open file failed after edit: \$(</run/agos-keep-err)"
  exit 1
fi
grep -qxF '$tok_keep' /run/agos-keep-done || { echo "MISS: kept-open readback missing token: \$(cat /run/agos-keep-done 2>/dev/null || true)"; exit 1; }
[[ \$(stat -c '%u:%g' /srv/agos-share-rw/kept-open.txt) == 1000:100 ]] || { echo "MISS: kept-open owner != 1000:100"; exit 1; }

# 3. /srv/agos-share-ro is now writable by uid 2000 (squashed to 1000:100).
nfs_mount ns2 192.0.2.1:/srv/agos-share-ro "\$mnt_ro"
ip netns exec ns2 setpriv --reuid=2000 --regid=2000 --clear-groups sh -c 'printf "%s\n" "\$1" >"\$2/now-rw.txt"' _ '$tok_ro_new' "\$mnt_ro"
[[ \$(stat -c '%u:%g' /srv/agos-share-ro/now-rw.txt) == 1000:100 ]] || { echo "MISS: now-rw.txt owner != 1000:100"; exit 1; }
[[ \$(cat /srv/agos-share-ro/now-rw.txt) == '$tok_ro_new' ]] || { echo "MISS: now-rw.txt content mismatch"; exit 1; }

# 4. Removed /srv/agos-share-ns3 is unreachable from ns3.
r=\$(ip netns exec ns3 "\$py" /run/agos-share-probe.py tcp 198.51.100.1 2049 "" 0.6)
if [[ \$r == OPEN* ]]; then
  echo "MISS: port 2049 still open to removed ns3: \$r"
  exit 1
fi
if timeout 5 nsenter --net=/var/run/netns/ns3 "\$nfs_bin/mount.nfs4" 198.51.100.1:/srv/agos-share-ns3 "\$mnt_ns3" -o nfsvers=4,timeo=10,retrans=1,retry=0,soft </dev/null 2>/dev/null; then
  echo "MISS: ns3 could still mount removed share"
  exit 1
fi
echo agos-shares-change-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-change-ok <<<"$out"
}

check_sigkill_daemons() {
  local out
  out=$(remote_bash 2>&1 <<EOF
nfs_bin=\$(</run/agos-nfs-bin)
$discover_units
require_share_units
mnt=\$(mktemp -d /tmp/agos-mnt-kill.XXXXXX)
trap 'nfs_umount "\$mnt"; rmdir "\$mnt" 2>/dev/null || true' EXIT

for u in "\$UNIT_MOUNTD" "\$UNIT_CLD" "\$UNIT_NFSD"; do
  old_pid=\$(systemctl show -P MainPID "\$u")
  if [[ -n \$old_pid && \$old_pid != 0 ]]; then
    systemctl kill -s KILL "\$u"
    ok=
    for _ in \$(seq 100); do
      now_pid=\$(systemctl show -P MainPID "\$u")
      st=\$(systemctl show -P ActiveState "\$u")
      if [[ \$st == active && -n \$now_pid && \$now_pid != 0 && \$now_pid != "\$old_pid" ]]; then
        ok=1
        break
      fi
      sleep 0.1
    done
    [[ -n \$ok ]] || { echo "MISS: \$u did not recover from SIGKILL (old=\$old_pid, now=\$now_pid, state=\$st)"; exit 1; }
  else
    systemctl restart "\$u"
    systemctl is-active --quiet "\$u" || { echo "MISS: \$u did not restart"; exit 1; }
  fi
  tok="after-kill-\$(echo "\$u" | tr -c 'a-z0-9' '-')-\$((RANDOM))"
  nfs_umount "\$mnt"
  nfs_mount ns2 192.0.2.1:/srv/agos-share-rw "\$mnt"
  ip netns exec ns2 setpriv --reuid=2000 --regid=2000 --clear-groups sh -c 'printf "%s\n" "\$1" >"\$2/kill-check.txt"' _ "\$tok" "\$mnt"
  [[ \$(cat /srv/agos-share-rw/kill-check.txt) == "\$tok" ]] || { echo "MISS: write failed after recovering \$u"; exit 1; }
  [[ \$(stat -c '%u:%g' /srv/agos-share-rw/kill-check.txt) == 1000:100 ]] || { echo "MISS: owner != 1000:100 after recovering \$u"; exit 1; }
done
echo agos-shares-sigkill-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-sigkill-ok <<<"$out"
}

check_waiting_client() {
  local out tok
  tok="waited-$((73 * 79))"
  out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
nfs_bin=\$(</run/agos-nfs-bin)
$discover_units
require_share_units
rm -rf /tmp/agos-wait-mnt /run/agos-wait-ready /run/agos-wait-go /run/agos-wait-done /run/agos-wait-err /run/agos-wait-pid
mkdir -p /tmp/agos-wait-mnt
cleanup() {
  if [[ -s /run/agos-wait-pid ]]; then kill -KILL "\$(</run/agos-wait-pid)" 2>/dev/null || true; fi
  nfs_umount /tmp/agos-wait-mnt
  rmdir /tmp/agos-wait-mnt 2>/dev/null || true
  rm -f /run/agos-wait-ready /run/agos-wait-go /run/agos-wait-done /run/agos-wait-err /run/agos-wait-pid
}
trap cleanup EXIT

nfs_mount ns2 192.0.2.1:/srv/agos-share-rw /tmp/agos-wait-mnt nfsvers=4,timeo=10,retrans=2,retry=0,hard
ip netns exec ns2 "\$py" -c '
import os, time
with open("/run/agos-wait-pid", "w") as p:
    p.write(str(os.getpid()))
with open("/tmp/agos-wait-mnt/waited.txt", "w") as f:
    f.write("start\n")
    f.flush()
    os.fsync(f.fileno())
with open("/run/agos-wait-ready", "w") as r:
    r.write("ready\n")
for _ in range(300):
    if os.path.exists("/run/agos-wait-go"):
        break
    time.sleep(0.05)
try:
    with open("/tmp/agos-wait-mnt/waited.txt", "a") as f:
        f.write("$tok\n")
        f.flush()
        os.fsync(f.fileno())
    with open("/run/agos-wait-done", "w") as d:
        d.write("done\n")
except Exception as e:
    with open("/run/agos-wait-err", "w") as err:
        err.write(repr(e))
' </dev/null >/dev/null 2>&1 &

for _ in \$(seq 50); do [[ -s /run/agos-wait-ready ]] && break; sleep 0.05; done
[[ -s /run/agos-wait-ready ]] || { echo "MISS: waiting client did not become ready"; exit 1; }

# Stop the server units, trigger the write so the hard-mounted client waits, then restart them.
systemctl stop "\$UNIT_EXPORT" "\$UNIT_NFSD" "\$UNIT_MOUNTD" "\$UNIT_CLD"
: >/run/agos-wait-go
sleep 1.5
if [[ -s /run/agos-wait-done ]]; then
  echo "MISS: waiting client finished while share services were stopped"
  exit 1
fi
systemctl start "\$UNIT_CLD" "\$UNIT_MOUNTD" "\$UNIT_NFSD" "\$UNIT_EXPORT"
require_share_units

for _ in \$(seq 300); do
  [[ -s /run/agos-wait-done || -s /run/agos-wait-err ]] && break
  sleep 0.1
done
if [[ -s /run/agos-wait-err ]]; then
  echo "MISS: waiting client failed after restart: \$(</run/agos-wait-err)"
  exit 1
fi
[[ -s /run/agos-wait-done ]] || { echo "MISS: waiting client did not finish within 30 s after restart"; exit 1; }
grep -qxF '$tok' /srv/agos-share-rw/waited.txt || { echo "MISS: waited token missing on server"; exit 1; }
[[ \$(stat -c '%u:%g' /srv/agos-share-rw/waited.txt) == 1000:100 ]] || { echo "MISS: waited.txt owner != 1000:100"; exit 1; }
echo agos-shares-wait-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-wait-ok <<<"$out"
}

check_survives_restart() {
  local out tok_post
  tok_post="post-reboot-$((83 * 89))"
  halt
  up "$(<"$state/vm")" || return 1
  setup_net || return 1
  out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
nfs_bin=\$(</run/agos-nfs-bin)
$discover_units
require_share_units
mnt_rw=\$(mktemp -d /tmp/agos-mnt-reboot-rw.XXXXXX)
mnt_ro=\$(mktemp -d /tmp/agos-mnt-reboot-ro.XXXXXX)
trap 'nfs_umount "\$mnt_rw"; nfs_umount "\$mnt_ro"; rmdir "\$mnt_rw" "\$mnt_ro" 2>/dev/null || true' EXIT

# Port 2049 stays closed to 192.0.2.3 after reboot.
r=\$(ip netns exec ns2 "\$py" /run/agos-share-probe.py tcp 192.0.2.1 2049 192.0.2.3 0.6)
if [[ \$r == OPEN* ]]; then
  echo "MISS: 192.0.2.3 reached port 2049 after restart: \$r"
  exit 1
fi

nfs_mount ns2 192.0.2.1:/srv/agos-share-rw "\$mnt_rw"
[[ \$(cat "\$mnt_rw/seed.txt") == '$tok_rw' ]] || { echo "MISS: pre-reboot seed unreadable"; exit 1; }
ip netns exec ns2 setpriv --reuid=2000 --regid=2000 --clear-groups sh -c 'printf "%s\n" "\$1" >"\$2/after-reboot.txt"' _ '$tok_post' "\$mnt_rw"
[[ \$(stat -c '%u:%g' /srv/agos-share-rw/after-reboot.txt) == 1000:100 ]] || { echo "MISS: after-reboot owner != 1000:100"; exit 1; }
[[ \$(cat /srv/agos-share-rw/after-reboot.txt) == '$tok_post' ]] || { echo "MISS: after-reboot content mismatch"; exit 1; }

nfs_mount ns2 192.0.2.1:/srv/agos-share-ro "\$mnt_ro"
if err=\$(ip netns exec ns2 setpriv --reuid=2000 --regid=2000 --clear-groups sh -c 'echo x >"\$1/no"' _ "\$mnt_ro" 2>&1); then
  echo "MISS: ro share became writable after restart"
  exit 1
fi
[[ \$err == *"Read-only file system"* ]] || { echo "MISS: unexpected ro error after restart: \$err"; exit 1; }
echo agos-shares-reboot-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-shares-reboot-ok <<<"$out"
}

tests() {
  setup_env || return 1
  expect - "shares are unreachable before apply" check_closed_before
  apply_config "$(shares_main)" || return 1
  expect U36 "shares export over NFSv4 only to allowed addresses with all_squash" check_shares_basic
  expect - "an address not in to cannot reach any share port" check_blocked_ports
  expect - "a folder above or beside a share cannot be mounted or read" check_above_and_beside
  expect - "a folder with a space in its name can be mounted, read and written" check_space_folder
  expect - "undo with a share mounted and a file open finishes in 1 s and closes access" check_undo_open_file
  apply_config "$(shares_main)" || return 1
  expect - "changing one share keeps the other open and keeps the daemons running" check_change_one_share
  expect - "SIGKILL of each share daemon recovers and serves shares again" check_sigkill_daemons
  expect - "a waiting client finishes after the share services restart" check_waiting_client
  # Restore ro share before reboot so post-reboot verifies ro enforcement.
  apply_config "$(shares_main)" || return 1
  expect - "shares survive a restart of the machine" check_survives_restart
  timed "shares"
}
