# shellcheck shell=bash disable=SC2034,SC2154
# NFS mount from a second network namespace, silent server (service-only, check, busy+silent, undo) and missing NFS on reboot.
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

check_apply_ms() { # MAX_SEC LOG LABEL
  local max_sec=$1 log=$2 label=$3 ms limit_ms
  ms=$(sed -nE 's/^--    agos apply: ([0-9]+) ms$/\1/p' "$log" | tail -n 1)
  if [[ -z $ms ]]; then
    echo "$label: missing agos apply time in output"
    cat "$log"
    return 1
  fi
  limit_ms=$((max_sec * 10 * ${AGOS_TIME_PERCENT:-100}))
  echo "--    $label: ${ms} ms (limit ${limit_ms} ms)"
  ((ms <= limit_ms)) || { echo "$label took ${ms} ms (limit ${limit_ms} ms)"; return 1; }
}

setup_nfs_netns() {
  local path
  know "${built[@]}" || return
  path=$(nfs_tool_path)
  remote_bash <<EOF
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
  rpc.nfsd --no-nfs-version 3 --grace-time 10 2
  rpc.mountd --no-nfs-version 3
'
# Verify the server answers before testing agOS mount support.
mount.nfs 192.0.2.2:/ /var/tmp/agos-nfs-probe -o vers=4,soft,timeo=20,retrans=1
got=\$(cat /var/tmp/agos-nfs-probe/token)
umount /var/tmp/agos-nfs-probe
rmdir /var/tmp/agos-nfs-probe
if [[ \$got != nfs-42 ]]; then echo "probe token=\$got want=nfs-42"; exit 1; fi
EOF
}

refuses_inline_passwords() {
  local marker="MountProbe$RANDOM" before opt log=$state/mount-refused
  before=$(in_vm 'readlink /run/current-system; printf "%s\n" /nix/store/*-agos-vm') || return
  for opt in "pass=$marker" "username=office%$marker\\n"; do
    if config_net_mounts "Part { mounts: [Mount { to: \"/srv/docs\", from: \"//server/docs\", kind: \"cifs\", options: \"$opt\" }] }" '["cifs-utils"]' >"$log" 2>&1; then
      echo "inline login accepted"
      return 1
    fi
    grep -qF 'credentials=' "$log" || { echo "missing credentials file hint"; return 1; }
    if in_vm 'agos evaluate --with-source agos/config' >>"$log" 2>&1; then
      echo "evaluator exported an inline login"
      return 1
    fi
    in_vm 'sudo journalctl -b --no-pager && if [[ -f /run/agos-activate.log ]]; then sudo cat /run/agos-activate.log; fi' >>"$log" || return
    if grep -qF "$marker" "$log"; then echo "inline login in output or logs"; return 1; fi
    [[ $(in_vm 'readlink /run/current-system; printf "%s\n" /nix/store/*-agos-vm') == "$before" ]] || return 1
  done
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
  remote_bash <<'EOF'
for _ in $(seq 1 75); do
  if mountpoint -q /srv/nfs; then break; fi
  sleep 0.2
done
if ! mountpoint -q /srv/nfs; then echo "/srv/nfs is not mounted"; exit 1; fi
if [[ ! -L /run/current-system/sw/bin/mount.cifs ]]; then echo "missing /run/current-system/sw/bin/mount.cifs link"; exit 1; fi
got=$(cat /srv/nfs/token)
if [[ $got != nfs-42 ]]; then echo "nfs token=$got want=nfs-42"; exit 1; fi
EOF
}

silent_nfs_does_not_hang_switch_undo_or_check() {
  local pid ms limit_ms
  # A mount below a network mount is refused in the schema.
  if config_net_mounts 'Part { mounts: [
    Mount { to: "/srv/nfs", from: "192.0.2.2:/", kind: "nfs4" },
    Mount { to: "/srv/nfs/child", from: "UUID=00000000-0000-0000-0000-00000000dead", kind: "ext4" },
  ] }' '["nfs-utils"]' >"$state/nested-refused" 2>&1; then
    echo "accepted mount below network mount"
    return 1
  fi
  grep -Fq '/srv/nfs/child' "$state/nested-refused" || { cat "$state/nested-refused"; return 1; }

  # Switch to hard mount options while server still answers, also with an absent child below a
  # manually mounted silent hard NFS parent (actimeo=0 expires cache immediately) and a symlink alias.
  config_net_mounts 'Part { mounts: [
    Mount { to: "/srv/nfs", from: "192.0.2.2:/", kind: "nfs4", options: "hard,timeo=600" },
    Mount { to: "/srv/nfs-parent/absent", from: "UUID=00000000-0000-0000-0000-00000000dead", kind: "ext4" },
  ] }' '["nfs-utils"]' || return
  remote_bash <<'EOF' || return
for _ in $(seq 1 75); do
  if mountpoint -q /srv/nfs; then break; fi
  sleep 0.2
done
if ! mountpoint -q /srv/nfs; then echo "/srv/nfs is not mounted before silencing"; exit 1; fi
opts=$(findmnt -no OPTIONS /srv/nfs)
if [[ ,$opts, != *,hard,* ]]; then echo "/srv/nfs options=$opts want hard"; exit 1; fi
mkdir -p /srv/nfs-parent
mount.nfs 192.0.2.2:/ /srv/nfs-parent -o vers=4,hard,timeo=600,actimeo=0
ln -sfn /srv/nfs /srv/nfs-alias
sleep 300 </srv/nfs/token >/dev/null 2>&1 &
pid=$!
echo "$pid" >/run/agos-nfs-holder.pid
sleep 0.2
if ! kill -0 "$pid" 2>/dev/null; then echo "nfs holder exited"; exit 1; fi
ip netns exec nfs iptables -I INPUT -j DROP
sleep 1
EOF
  pid=$(in_vm cat /run/agos-nfs-holder.pid) || return

  # 1. Service-only change (NFS mount unchanged + absent child below silent hard parent after cache expiry).
  config_net_mounts 'Part {
    mounts: [
      Mount { to: "/srv/nfs", from: "192.0.2.2:/", kind: "nfs4", options: "hard,timeo=600" },
      Mount { to: "/srv/nfs-parent/absent", from: "UUID=00000000-0000-0000-0000-00000000dead", kind: "ext4" },
    ],
    services: [Service { name: "nfs-side", run: "exec sleep infinity" }],
  }' '["nfs-utils"]' >"$state/svc-only" 2>&1 || { cat "$state/svc-only"; return 1; }
  check_apply_ms 3 "$state/svc-only" "service-only switch with silent NFS and absent child" || return

  # 1b. A new mount through a symlink alias into the silent NFS share is refused quickly without hanging.
  if config_net_mounts 'Part { mounts: [
    Mount { to: "/srv/nfs", from: "192.0.2.2:/", kind: "nfs4", options: "hard,timeo=600" },
    Mount { to: "/srv/nfs-parent/absent", from: "UUID=00000000-0000-0000-0000-00000000dead", kind: "ext4" },
    Mount { to: "/srv/nfs-alias/new", from: "UUID=00000000-0000-0000-0000-00000000beef", kind: "ext4" },
  ] }' '["nfs-utils"]' >"$state/alias-refused" 2>&1; then
    echo "accepted mount through symlink alias below silent NFS"
    return 1
  fi
  grep -Fq '/srv/nfs-alias/new' "$state/alias-refused" || { cat "$state/alias-refused"; return 1; }

  # 2. agos-check with silent NFS.
  limit_ms=$((3 * 10 * ${AGOS_TIME_PERCENT:-100}))
  ms=$(in_vm 's=${EPOCHREALTIME/./}; sudo agos-check >/tmp/agos-nfs-check 2>&1 || { cat /tmp/agos-nfs-check >&2; exit 1; }; echo $(((${EPOCHREALTIME/./} - s) / 1000))') || return
  echo "--    agos-check with silent NFS: ${ms} ms (limit ${limit_ms} ms)"
  ((ms <= limit_ms)) || { echo "agos-check hung for ${ms} ms (limit ${limit_ms} ms)"; return 1; }

  # 3. Remove mount while silent AND busy (must use /proc/PID/fd, not fuser -m).
  config_net_mounts "" '["nfs-utils"]' >"$state/rm-silent" 2>&1 || { cat "$state/rm-silent"; return 1; }
  check_apply_ms 5 "$state/rm-silent" "mount removal while silent and busy" || return
  grep -F '/srv/nfs' "$state/rm-silent" | grep -qF 'after a restart' || { echo "removal did not name /srv/nfs with 'after a restart'"; cat "$state/rm-silent"; return 1; }
  if ! grep -qE "(^|[^0-9])${pid}([^0-9]|$)" "$state/rm-silent"; then
    echo "removal did not name holder PID $pid"
    cat "$state/rm-silent"
    return 1
  fi

  # 4. Undo while silent (restores both /srv/nfs and the absent child below the silent hard parent).
  limit_ms=$((3 * 10 * ${AGOS_TIME_PERCENT:-100}))
  ms=$(in_vm 's=${EPOCHREALTIME/./}; sudo agos undo >/tmp/agos-nfs-undo 2>&1 || { cat /tmp/agos-nfs-undo >&2; exit 1; }; echo $(((${EPOCHREALTIME/./} - s) / 1000))') || return
  echo "--    undo with silent NFS: ${ms} ms (limit ${limit_ms} ms)"
  ((ms <= limit_ms)) || { echo "undo hung for ${ms} ms (limit ${limit_ms} ms)"; return 1; }

  remote_bash <<'EOF' || true
ip netns exec nfs iptables -D INPUT -j DROP 2>/dev/null || true
if [[ -f /run/agos-nfs-holder.pid ]]; then
  pid=$(cat /run/agos-nfs-holder.pid)
  kill "$pid" 2>/dev/null || true
  for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
  rm -f /run/agos-nfs-holder.pid
fi
if mountpoint -q /srv/nfs-parent; then umount -l /srv/nfs-parent 2>/dev/null || true; fi
rm -f /srv/nfs-alias
EOF
}

cleanup_nfs() {
  remote_bash <<'EOF' || true
ip netns exec nfs iptables -D INPUT -j DROP 2>/dev/null || true
if [[ -f /run/agos-nfs-holder.pid ]]; then
  pid=$(cat /run/agos-nfs-holder.pid)
  kill "$pid" 2>/dev/null || true
  rm -f /run/agos-nfs-holder.pid
fi
if mountpoint -q /srv/nfs; then umount -l /srv/nfs 2>/dev/null || true; fi
if mountpoint -q /srv/nfs-parent; then umount -l /srv/nfs-parent 2>/dev/null || true; fi
rm -f /srv/nfs-alias
ip netns exec nfs sh -c 'pkill -x rpc.mountd 2>/dev/null || true; umount /proc/fs/nfsd 2>/dev/null || true' 2>/dev/null || true
ip netns del nfs 2>/dev/null || true
ip link del nfs-host 2>/dev/null || true
rm -rf /var/tmp/agos-nfs-export /var/lib/nfs-test
EOF
}

missing_nfs_boots_and_check_names_it() {
  local s missing_ms control_ms delta_ms limit_ms
  if ! in_vm 'test -e /run/current-system/units/srv-nfs.mount' </dev/null; then
    echo "srv-nfs.mount is not in /run/current-system/units before reboot"
    return 1
  fi
  cleanup_nfs
  s=${EPOCHREALTIME/./}
  halt
  up "$(<"$state/vm")" || return
  missing_ms=$(((${EPOCHREALTIME/./} - s) / 1000))
  remote_bash <<'EOF' || return
if mountpoint -q /srv/nfs; then echo "/srv/nfs unexpectedly mounted without server"; exit 1; fi
EOF
  in_vm 'sudo agos-check' </dev/null >"$state/check-missing" 2>&1 || { cat "$state/check-missing"; return 1; }
  if grep -q '^FAIL .*no_failed_service' "$state/check-missing"; then
    echo "agos-check counted missing NFS mount as failed service"
    cat "$state/check-missing"
    return 1
  fi
  grep -qF 'srv-nfs.mount' "$state/check-missing" || {
    echo "agos-check did not name srv-nfs.mount"
    cat "$state/check-missing"
    return 1
  }
  config_net_mounts "" || return
  s=${EPOCHREALTIME/./}
  halt
  up "$(<"$state/vm")" || return
  control_ms=$(((${EPOCHREALTIME/./} - s) / 1000))
  delta_ms=$((missing_ms - control_ms))
  limit_ms=$((150 * ${AGOS_TIME_PERCENT:-100}))
  echo "--    boot to SSH: missing-nfs=${missing_ms} ms, control=${control_ms} ms (delta=${delta_ms} ms, limit ${limit_ms} ms)"
  ((delta_ms <= limit_ms)) || { echo "missing NFS delayed boot to SSH by ${delta_ms} ms (limit ${limit_ms} ms)"; return 1; }
}

tests() {
  expect - "inline SMB passwords never reach the reply, log or imported system" refuses_inline_passwords
  expect - "start NFSv4 server in a second network namespace" setup_nfs_netns
  expect - "nfs4 mount without nfs-utils is refused" refuses_nfs_without_package
  expect - "NFSv4 share from second namespace mounts and serves its token" mounts_nfs_from_netns
  expect - "silent NFS server leaves service switch, check, busy removal and undo fast" silent_nfs_does_not_hang_switch_undo_or_check
  expect - "missing NFS server boots cleanly and agos-check names srv-nfs.mount" missing_nfs_boots_and_check_names_it
  cleanup_nfs
  ((failed != 0)) || expect U20 "network mounts behave as specified" true
  timed "mounts-net"
}
