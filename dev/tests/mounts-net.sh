# shellcheck shell=bash disable=SC2034,SC2154
# NFS mount from a second network namespace, and silent server behavior during switch, undo and check.
builds=(test-nfs)

try=$state/try
export_dir=/var/tmp/agos-nfs-export

write_net_mounts() { # PARTS [PACKAGES]
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn mount_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, parts: mount_parts()/' "$try/config/machines.blood"
  if [[ -n ${2:-} ]]; then
    sed -i "0,/packages: .*/s//packages: $2/" "$try/config/machines.blood"
  fi
}

config_net_mounts() { write_net_mounts "$@" && apply "$try"; }

remote_bash() {
  in_vm 'f=$(mktemp /tmp/agos-mounts-net.XXXXXX) && cat >"$f" && sudo bash -euo pipefail "$f" </dev/null; r=$?; rm -f "$f"; exit "$r"'
}

nfs_tool_path() {
  local d dirs=()
  for d in "${built[0]}"/*; do
    [[ -d $d/bin ]] && dirs+=("$d/bin")
    [[ -d $d/sbin ]] && dirs+=("$d/sbin")
  done
  local IFS=:
  echo "${dirs[*]}:/run/current-system/sw/bin"
}

setup_nfs_netns() {
  local path
  know "${built[@]}" || return
  path=$(nfs_tool_path)
  remote_bash <<EOF | grep -Fx nfs-ready || return
export PATH="$path"
ip netns del nfs 2>/dev/null || true
ip link del nfs-host 2>/dev/null || true
rm -rf "$export_dir" /var/lib/nfs-test /var/tmp/agos-nfs-probe
mkdir -p "$export_dir" /var/lib/nfs-test /var/tmp/agos-nfs-probe
echo "nfs-\$((6 * 7))" >"$export_dir/token"

ip netns add nfs
ip link add nfs-host type veth peer name nfs-srv netns nfs
ip addr add 192.0.2.1/24 dev nfs-host
ip link set nfs-host up
ip -n nfs addr add 192.0.2.2/24 dev nfs-srv
ip -n nfs link set lo up
ip -n nfs link set nfs-srv up

modprobe nfsd 2>/dev/null || true
ip netns exec nfs bash -euo pipefail -c '
  export PATH="$path"
  mount -t nfsd nfsd /proc/fs/nfsd 2>/dev/null || true
  mkdir -p /var/lib/nfs/v4recovery /var/lib/nfs/sm /var/lib/nfs/sm.bak
  : >/var/lib/nfs/etab
  : >/var/lib/nfs/rmtab
  cat >/etc/exports <<EXPORTS
$export_dir 192.0.2.1(rw,sync,no_subtree_check,no_root_squash,fsid=0)
EXPORTS
  exportfs -ra
  rpc.nfsd --no-nfs-version 3 2
  rpc.mountd --no-nfs-version 3
'
# Verify the server answers before testing agOS mount support.
mount.nfs 192.0.2.2:/ /var/tmp/agos-nfs-probe -o vers=4,soft,timeo=20,retrans=1
got=\$(cat /var/tmp/agos-nfs-probe/token)
umount /var/tmp/agos-nfs-probe
rmdir /var/tmp/agos-nfs-probe
if [[ \$got != nfs-42 ]]; then echo "probe token=\$got want=nfs-42"; exit 1; fi
echo nfs-ready
EOF
}

refuses_nfs_without_package() {
  if config_net_mounts "Part { mounts: [Mount { to: \"/srv/nfs\", from: \"192.0.2.2:/\", kind: \"nfs4\" }] }" >"$state/refused" 2>&1; then
    echo "accepted nfs4 mount without nfs-utils"
    return 1
  fi
  grep -q 'nfs-utils' "$state/refused" || { cat "$state/refused"; return 1; }
}

mounts_nfs_from_netns() {
  config_net_mounts "Part { mounts: [Mount { to: \"/srv/nfs\", from: \"192.0.2.2:/\", kind: \"nfs4\", options: \"soft,timeo=20,retrans=1\" }] }" '["nfs-utils"]' || return
  remote_bash <<'EOF' | grep -Fx nfs-mounted || return
for _ in $(seq 1 30); do
  if mountpoint -q /srv/nfs; then break; fi
  sleep 0.2
done
if ! mountpoint -q /srv/nfs; then echo "/srv/nfs is not mounted"; exit 1; fi
got=$(cat /srv/nfs/token)
if [[ $got != nfs-42 ]]; then echo "nfs token=$got want=nfs-42"; exit 1; fi
echo nfs-mounted
EOF
}

silent_nfs_does_not_hang_switch_undo_or_check() {
  local start elapsed
  remote_bash <<'EOF' | grep -Fx nfs-present || return
if ! mountpoint -q /srv/nfs; then echo "/srv/nfs is not mounted before silencing"; exit 1; fi
echo nfs-present
EOF
  remote_bash <<'EOF' | grep -Fx nfs-silenced || return
iptables -I OUTPUT -d 192.0.2.2 -j DROP
iptables -I INPUT -s 192.0.2.2 -j DROP
echo nfs-silenced
EOF

  start=$SECONDS
  config_net_mounts "Part {
    mounts: [Mount { to: \"/srv/nfs\", from: \"192.0.2.2:/\", kind: \"nfs4\", options: \"hard,timeo=600\" }],
    services: [Service { name: \"nfs-side\", run: \"exec sleep infinity\" }],
  }" '["nfs-utils"]' || return
  elapsed=$((SECONDS - start))
  echo "--    switch with silent NFS: ${elapsed} s"
  ((elapsed <= 15)) || { echo "switch hung for ${elapsed} s"; return 1; }

  start=$SECONDS
  in_vm 'sudo agos-check' </dev/null >"$state/check" 2>&1 || { cat "$state/check"; return 1; }
  elapsed=$((SECONDS - start))
  echo "--    agos-check with silent NFS: ${elapsed} s"
  ((elapsed <= 15)) || { echo "agos-check hung for ${elapsed} s"; return 1; }

  start=$SECONDS
  in_vm 'sudo agos undo' </dev/null >"$state/undo" 2>&1 || { cat "$state/undo"; return 1; }
  elapsed=$((SECONDS - start))
  echo "--    undo with silent NFS: ${elapsed} s"
  ((elapsed <= 15)) || { echo "undo hung for ${elapsed} s"; return 1; }

  remote_bash <<'EOF' || true
iptables -D OUTPUT -d 192.0.2.2 -j DROP 2>/dev/null || true
iptables -D INPUT -s 192.0.2.2 -j DROP 2>/dev/null || true
EOF
}

cleanup_nfs() {
  remote_bash <<'EOF' || true
iptables -D OUTPUT -d 192.0.2.2 -j DROP 2>/dev/null || true
iptables -D INPUT -s 192.0.2.2 -j DROP 2>/dev/null || true
if mountpoint -q /srv/nfs; then umount -l /srv/nfs 2>/dev/null || true; fi
ip netns exec nfs sh -c 'pkill -x rpc.mountd 2>/dev/null || true; umount /proc/fs/nfsd 2>/dev/null || true' 2>/dev/null || true
ip netns del nfs 2>/dev/null || true
ip link del nfs-host 2>/dev/null || true
rm -rf /var/tmp/agos-nfs-export /var/lib/nfs-test
EOF
}

tests() {
  expect - "start NFSv4 server in a second network namespace" setup_nfs_netns
  expect - "nfs4 mount without nfs-utils is refused" refuses_nfs_without_package
  expect - "NFSv4 share from second namespace mounts and serves its token" mounts_nfs_from_netns
  expect - "silent NFS server leaves switch, agos-check and undo fast" silent_nfs_does_not_hang_switch_undo_or_check
  cleanup_nfs
  timed "mounts-net"
}
