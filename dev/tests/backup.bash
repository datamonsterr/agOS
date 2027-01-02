# shellcheck shell=bash disable=SC2034,SC2154
# Shared helpers for dev/tests/backup.sh.
builds=(restic)
try=$state/try
peer_ns=bkp-peer
peer_ip=192.0.2.2
host_ip=192.0.2.1
peer_dir=/run/agos-bkp-peer
bkp_pass="bkp-pass-7391-alpha"
bkp_wrong_pass="bkp-wrong-9999-omega"

write_backup_config() { # PARTS (Blood list items)
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, parts: my_parts()/' "$try/config/machines.blood"
}

config_backup() { write_backup_config "$1" && apply "$try"; }

require_keys_dir() {
  local owner_mode
  owner_mode=$(in_vm 'sudo test -d /run/agos/keys && sudo stat -c %U:%a /run/agos/keys') || {
    echo "/run/agos/keys does not exist"
    return 1
  }
  [[ $owner_mode == root:700 ]] || { echo "/run/agos/keys is $owner_mode (want root:700)"; return 1; }
}

put_key() { # NAME VALUE
  printf '%s' "$2" | in_vm "sudo bash -c 'set -euo pipefail
    [[ -d /run/agos/keys ]] || { echo \"/run/agos/keys does not exist\"; exit 1; }
    tmp=\$(mktemp -p /run agos-bkp-key-XXXXXX)
    trap \"rm -f \\\$tmp\" EXIT
    cat >\"\$tmp\"
    chmod 0600 \"\$tmp\"
    mv -f \"\$tmp\" \"/run/agos/keys/$1\"'"
}

put_key_file() { # NAME LOCAL_VM_PATH
  in_vm "sudo bash -c 'set -euo pipefail
    [[ -d /run/agos/keys ]] || { echo \"/run/agos/keys does not exist\"; exit 1; }
    tmp=\$(mktemp -p /run agos-bkp-key-XXXXXX)
    trap \"rm -f \\\$tmp\" EXIT
    cp \"$2\" \"\$tmp\"
    chmod 0600 \"\$tmp\"
    mv -f \"\$tmp\" \"/run/agos/keys/$1\"'"
}

drop_key() { # NAME
  in_vm "sudo rm -f '/run/agos/keys/$1'"
}

blood_str() { jq -Rn --arg s "$1" '$s'; }

setup_backup_peer() {
  # Register restic before the test sets a timer. A download during apply can miss it.
  know "${built[@]}" || return
  in_vm "sudo bash -se" <<SH
set -euo pipefail
ip netns del $peer_ns 2>/dev/null || true
ip link del bkp0 2>/dev/null || true
if [[ -f $peer_dir/sshd.pid ]]; then
  kill "\$(cat $peer_dir/sshd.pid)" 2>/dev/null || true
fi
rm -rf $peer_dir
install -d -m 0755 $peer_dir $peer_dir/auth $peer_dir/repo
ip netns add $peer_ns
ip link add bkp0 type veth peer name peer0 netns $peer_ns
ip addr add $host_ip/24 dev bkp0
ip link set bkp0 up
ip -n $peer_ns addr add $peer_ip/24 dev peer0
ip -n $peer_ns link set peer0 up
ip -n $peer_ns link set lo up

ssh-keygen -q -t ed25519 -N '' -f $peer_dir/host_ed25519
ssh-keygen -q -t ed25519 -N '' -f $peer_dir/other_host_ed25519
ssh-keygen -q -t ed25519 -N '' -f $peer_dir/client_ed25519
cp $peer_dir/client_ed25519.pub $peer_dir/auth/authorized_keys
chown -R agent:users $peer_dir/auth $peer_dir/repo
chmod 0600 $peer_dir/auth/authorized_keys $peer_dir/host_ed25519 $peer_dir/other_host_ed25519 $peer_dir/client_ed25519

sshd_bin=\$(readlink -f "\$(command -v sshd)")
sftp_server=\${sshd_bin%/bin/sshd}/libexec/sftp-server
[[ -x \$sftp_server ]] || { echo "missing sftp-server at \$sftp_server"; exit 1; }

cat >$peer_dir/sshd_config <<CFG
ListenAddress $peer_ip:22
HostKey $peer_dir/host_ed25519
PidFile $peer_dir/sshd.pid
AuthorizedKeysFile $peer_dir/auth/authorized_keys
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
PerSourcePenalties no
StrictModes no
AllowUsers agent
Subsystem sftp \$sftp_server
CFG

ip netns exec $peer_ns "\$sshd_bin" -f $peer_dir/sshd_config
for ((i = 0; i < 30; i++)); do
  if ip netns exec $peer_ns ss -Hltn 'sport = :22' | grep -q .; then break; fi
  sleep 0.1
done
ip netns exec $peer_ns ss -Hltn 'sport = :22' | grep -q . || { echo "peer sshd did not listen"; exit 1; }
echo "peer-ready"
SH
}

peer_host_key() {
  in_vm "sudo awk '{print \"$peer_ip \" \$1 \" \" \$2}' $peer_dir/host_ed25519.pub"
}

wrong_peer_host_key() {
  in_vm "sudo awk '{print \"$peer_ip \" \$1 \" \" \$2}' $peer_dir/other_host_ed25519.pub"
}

make_ext4_mount() { # PATH SIZE_MB IMAGE_PATH
  local mnt=$1 mb=$2 img=$3
  in_vm "sudo bash -se" <<SH
set -euo pipefail
umount '$mnt' 2>/dev/null || true
rm -f '$img'
mkdir -p '$mnt'
truncate -s ${mb}M '$img'
mkfs.ext4 -q -F '$img'
mount -o loop '$img' '$mnt'
echo "mounted-$mb"
SH
}

drop_ext4_mount() { # PATH IMAGE_PATH
  in_vm "sudo bash -c 'umount \"$1\" 2>/dev/null || true; rm -f \"$2\"'"
}

clear_on_fail_limit() { # NAME
  in_vm "sudo rm -f '/run/agos-hour-backup-$1'"
}

check_backup_wrapper() { # NAME WANT_TO [FORBIDDEN_SECRET]
  local name=$1 to=$2 secret=${3:-}
  in_vm "sudo bash -se -- '$name' '$to' '$secret'" <<'SH'
set -euo pipefail
name=$1 to=$2 secret=$3
path=/etc/backup/$name
[[ -f $path ]] || { echo "missing wrapper $path"; exit 1; }
[[ ! -L $path ]] || { echo "wrapper $path must be a copied file, not a symlink"; exit 1; }
meta=$(stat -c '%U %G %a' "$path")
[[ $meta == "root root 755" ]] || { echo "wrapper $path meta is '$meta' (want 'root root 755')"; exit 1; }
grep -qF -- "$to" "$path" || { echo "wrapper $path does not mention target $to"; exit 1; }
grep -qF -- "/run/agos/keys/backup-$name" "$path" || { echo "wrapper $path does not reference /run/agos/keys/backup-$name"; exit 1; }
grep -qF -- "/run/current-system/tools/bin/restic" "$path" || { echo "wrapper $path does not use /run/current-system/tools/bin/restic"; exit 1; }
rc=0
grep -qE '^[[:space:]]*(source|\.)[[:space:]]' "$path" || rc=$?
case $rc in
  1) ;;
  0) echo "wrapper $path must read the key file as data, not source it"; exit 1 ;;
  *) echo "grep failed with rc=$rc checking source in $path"; exit 1 ;;
esac
if [[ -n $secret ]]; then
  rc=0
  grep -qF -- "$secret" "$path" || rc=$?
  case $rc in
    1) ;;
    0) echo "wrapper $path leaked secret"; exit 1 ;;
    *) echo "grep failed with rc=$rc on $path"; exit 1 ;;
  esac
fi
echo "wrapper-ok"
SH
}

run_backup_unit() { # NAME -> exit status of systemctl start backup-NAME.service
  in_vm "sudo systemctl reset-failed 'backup-$1.service' 2>/dev/null || true; sudo systemctl start 'backup-$1.service'"
}

unit_journal() { # NAME [SINCE_EPOCH]
  local since=${2:-}
  if [[ -n $since ]]; then
    in_vm "sudo journalctl -b --since '@$since' -u 'backup-$1.service' -u 'agos-failed@backup-$1.service' -o cat --no-pager"
  else
    in_vm "sudo journalctl -b -u 'backup-$1.service' -u 'agos-failed@backup-$1.service' -o cat --no-pager -n 120"
  fi
}

check_restored_file() { # NAME INCLUDE_PATH EXPECTED_FILE_CONTENT
  local name=$1 include=$2 want=$3 got q_name q_include
  [[ -n $want ]] || { echo "expected content for $name:$include is empty"; return 1; }
  printf -v q_name '%q' "$name"
  printf -v q_include '%q' "$include"
  got=$(in_vm "bash -se -- $q_name $q_include" <<'SH'
set -euo pipefail
name=$1 include=$2
out=$(mktemp -d)
trap 'sudo rm -rf "$out"' EXIT
sudo /etc/backup/"$name" restore latest --include "$include" --target "$out" >/dev/null
sudo cat "$out$include"
SH
  ) || { echo "restore failed for $name:$include"; return 1; }
  [[ $got == "$want" ]] || { echo "restored $include mismatch: got '$got' (want '$want')"; return 1; }
}

# Format a Blood call to backup(...).
backup_part() { # NAME FOLDERS_BLOOD TO [AT] [BEFORE] [HOST_KEY] [KEEP] [ON_FAIL]
  local name=$1 folders=$2 to=$3 at=${4:-daily} before=${5:-} hk=${6:-} keep=${7:---keep-daily 7 --keep-weekly 5 --keep-monthly 12} on_fail=${8:-}
  printf 'backup("%s", %s, %s, %s, %s, %s, %s, %s)' \
    "$name" "$folders" "$(blood_str "$to")" "$(blood_str "$at")" "$(blood_str "$before")" "$(blood_str "$hk")" "$(blood_str "$keep")" "$(blood_str "$on_fail")"
}

check_restored_dir() { # NAME SRC_DIR
  local name=$1 src=$2
  in_vm "bash -se -- '$name' '$src'" <<'SH'
set -euo pipefail
name=$1 src=$2
out=$(mktemp -d)
trap 'sudo rm -rf "$out"' EXIT
sudo /etc/backup/"$name" restore latest --include "$src" --target "$out" >/dev/null
sudo diff -ru "$src" "$out$src"
echo "dir-diff-ok"
SH
}

check_restored_sqlite_dump() { # NAME DUMP_PATH EXPECTED_ROW
  local name=$1 dump=$2 want=$3 got
  [[ -n $want ]] || { echo "expected row for $name:$dump is empty"; return 1; }
  got=$(in_vm "bash -se -- '$name' '$dump'" <<'SH'
set -euo pipefail
name=$1 dump=$2
out=$(mktemp -d)
trap 'sudo rm -rf "$out"' EXIT
sudo /etc/backup/"$name" restore latest --include "$dump" --target "$out" >/dev/null
sudo python3 - "$out$dump" "$out/restored.db" <<'PY'
import sqlite3, sys
sql = open(sys.argv[1]).read()
c = sqlite3.connect(sys.argv[2])
c.executescript(sql)
rows = [r[0] for r in c.execute("SELECT v FROM items").fetchall()]
print("\n".join(rows))
PY
SH
  ) || { echo "sqlite restore failed for $name:$dump"; return 1; }
  [[ $got == "$want" ]] || { echo "restored sqlite row mismatch: got '$got' (want '$want')"; return 1; }
}

check_repo_snapshots_count() { # NAME WANT_AT_LEAST
  local name=$1 want=$2 count
  count=$(in_vm "sudo /etc/backup/'$name' snapshots --json | jq 'length'") || {
    echo "could not list snapshots for $name"
    return 1
  }
  if [[ -z $count ]] || ((count < want)); then
    echo "expected at least $want snapshots for $name, got '${count:-empty}'"
    return 1
  fi
}

check_small_delta() { # NAME DATA_DIR CHANGED_FILE REPO_DIR
  local name=$1 data_dir=$2 changed=$3 repo_dir=$4 s1 s2 total delta marker
  marker="delta-ok-$((6 * 7))"
  s1=$(in_vm "sudo du -sb '$repo_dir' | cut -f1") || return
  in_vm "printf '%s' '$marker' | sudo tee '$changed' >/dev/null" || return
  run_backup_unit "$name" || { echo "second backup failed for small delta"; unit_journal "$name"; return 1; }
  s2=$(in_vm "sudo du -sb '$repo_dir' | cut -f1") || return
  total=$(in_vm "sudo du -sb '$data_dir' | cut -f1") || return
  delta=$((s2 - s1))
  echo "--    small delta: total=${total}B s1=${s1}B s2=${s2}B delta=${delta}B"
  if [[ -z $s1 || -z $s2 || -z $total ]] || ((delta <= 0 || delta * 10 >= total)); then
    echo "small change must grow repo by >0 and <10% of ${total}B, got delta=${delta}B"
    return 1
  fi
  check_repo_snapshots_count "$name" 2 || return
  check_restored_file "$name" "$changed" "$marker" || return
}

check_failed_and_agos_check() { # NAME
  local name=$1 out rc=0
  out=$(in_vm "sudo agos-check" 2>&1) || rc=$?
  if ((rc == 0)); then
    echo "agos-check passed after backup-$name.service failed"
    return 1
  fi
  if ! grep -qF -- "backup-$name.service" <<<"$out"; then
    echo "agos-check did not name backup-$name.service:"
    echo "$out"
    return 1
  fi
}

check_unmounted_disk_refused() { # NAME MNT_DIR
  local name=$1 mnt=$2 log jlog since
  in_vm "systemctl cat 'backup-$name.service' >/dev/null" || { echo "backup-$name.service does not exist"; return 1; }
  in_vm "sudo bash -c 'mountpoint -q \"$mnt\" && { echo \"$mnt is mounted\"; exit 1; } || true; rm -rf \"$mnt\" && mkdir -p \"$mnt\"'" || return
  since=$(in_vm date +%s) || return
  if run_backup_unit "$name" >/dev/null 2>&1; then
    echo "backup-$name succeeded even though $mnt is not mounted"
    return 1
  fi
  log=$(in_vm "sudo find '$mnt' -mindepth 1 -print") || return
  [[ -z $log ]] || { echo "backup-$name wrote to unmounted $mnt: $log"; return 1; }
  in_vm "sudo test ! -e '/var/lib/backup-$name/made'" || { echo "made marker created when $mnt was not mounted"; return 1; }
  jlog=$(unit_journal "$name" "$since") || return
  if ! grep -qiF -- "is not mounted" <<<"$jlog"; then
    echo "unmounted disk journal did not say 'is not mounted':"
    echo "$jlog"
    return 1
  fi
  check_failed_and_agos_check "$name" || return
}

check_wrong_password_fails() { # NAME WRONG_PASS FAIL_FILE
  local name=$1 wrong=$2 fail_file=$3 jlog since
  in_vm "systemctl cat 'backup-$name.service' >/dev/null" || { echo "backup-$name.service does not exist"; return 1; }
  in_vm "sudo rm -f '$fail_file'" || return
  clear_on_fail_limit "$name" || return
  put_key "backup-$name" "RESTIC_PASSWORD=$wrong"$'\n' || return
  since=$(in_vm date +%s) || return
  if run_backup_unit "$name" >/dev/null 2>&1; then
    echo "backup-$name succeeded with wrong password"
    return 1
  fi
  jlog=$(unit_journal "$name" "$since") || return
  if ! grep -qiE 'wrong password|incorrect password|exit.*12' <<<"$jlog"; then
    echo "wrong password journal did not report password failure:"
    echo "$jlog"
    return 1
  fi
  in_vm "for ((i = 0; i < 50; i++)); do sudo test -e '$fail_file' && exit 0; sleep 0.1; done; echo 'on_fail did not write $fail_file'; exit 1" || return
  check_failed_and_agos_check "$name" || return
}

check_no_marker_keeps_repo() { # NAME EXPECTED_OLD_ID
  local name=$1 old_id=$2 found
  found=$(in_vm "sudo /etc/backup/'$name' snapshots --json | jq -r '.[].id'") || return
  if ! grep -qxF -- "$old_id" <<<"$found"; then
    echo "old snapshot $old_id missing after restart without marker; got:"
    echo "$found"
    return 1
  fi
  echo "--    kept old snapshot $old_id after restart without marker"
}

check_missing_repo_with_marker() { # NAME REPO_DIR
  local name=$1 repo=$2 jlog since left
  in_vm "systemctl cat 'backup-$name.service' >/dev/null" || { echo "backup-$name.service does not exist"; return 1; }
  in_vm "sudo test -e '/var/lib/backup-$name/made'" || {
    echo "missing marker /var/lib/backup-$name/made"
    return 1
  }
  in_vm "sudo find '$repo' -mindepth 1 -delete" || return
  since=$(in_vm date +%s) || return
  if run_backup_unit "$name" >/dev/null 2>&1; then
    echo "backup-$name recreated a gone repository even though marker exists"
    return 1
  fi
  jlog=$(unit_journal "$name" "$since") || return
  if ! grep -qF -- "the repository is gone" <<<"$jlog"; then
    echo "missing repo with marker did not say 'the repository is gone':"
    echo "$jlog"
    return 1
  fi
  left=$(in_vm "sudo find '$repo' -mindepth 1 -print") || return
  [[ -z $left ]] || { echo "gone repo was modified after error: $left"; return 1; }
}

check_silent_after_login() { # NAME
  local name=$1
  in_vm "sudo bash -se -- '$name'" <<SH
set -euo pipefail
name=\$1
[[ -f /etc/backup/\$name ]] || { echo "missing wrapper /etc/backup/\$name"; exit 1; }
sed -i 's/ServerAliveInterval=30/ServerAliveInterval=2/g' "/etc/backup/\$name"
systemctl reset-failed "backup-\$name.service" 2>/dev/null || true
resume_all() {
  local p
  for p in \$(ip netns pids $peer_ns 2>/dev/null || true); do
    kill -CONT "\$p" 2>/dev/null || true
  done
}
trap resume_all EXIT
(
  for ((i = 0; i < 200; i++)); do
    found=0
    for p in \$(ip netns pids $peer_ns 2>/dev/null || true); do
      cmd=\$(tr '\0' ' ' <"/proc/\$p/cmdline" 2>/dev/null || true)
      if [[ \$cmd == *sftp-server* ]]; then found=1; break; fi
    done
    if ((found == 1)); then
      for p in \$(ip netns pids $peer_ns 2>/dev/null || true); do
        kill -STOP "\$p" 2>/dev/null || true
      done
      exit 0
    fi
    sleep 0.02
  done
  echo "never saw sftp-server in $peer_ns" >&2
  exit 2
) &
freezer=\$!
start_s=\$(date +%s)
rc=0
timeout 35 systemctl start "backup-\$name.service" || rc=\$?
end_s=\$(date +%s)
wait "\$freezer" || exit 2
elapsed=\$((end_s - start_s))
echo "--    silent after login ended in \${elapsed}s (rc=\$rc)"
((rc != 0 && rc != 124 && elapsed >= 5)) || {
  echo "expected silent-after-login failure via keepalive (elapsed=\${elapsed}s rc=\$rc)"
  exit 1
}
SH
}

check_silent_before_connect() { # NAME
  local name=$1
  in_vm "sudo bash -se -- '$name'" <<SH
set -euo pipefail
name=\$1
[[ -f /etc/backup/\$name ]] || { echo "missing wrapper /etc/backup/\$name"; exit 1; }
sed -i 's/ConnectTimeout=30/ConnectTimeout=2/g' "/etc/backup/\$name"
systemctl reset-failed "backup-\$name.service" 2>/dev/null || true
ip netns exec $peer_ns iptables -I INPUT -p tcp --dport 22 -j DROP
trap 'ip netns exec $peer_ns iptables -D INPUT -p tcp --dport 22 -j DROP 2>/dev/null || true' EXIT
start_s=\$(date +%s)
rc=0
timeout 20 systemctl start "backup-\$name.service" || rc=\$?
end_s=\$(date +%s)
elapsed=\$((end_s - start_s))
echo "--    silent before connect ended in \${elapsed}s (rc=\$rc)"
((rc != 0 && rc != 124 && elapsed >= 1)) || {
  echo "expected silent-before-connect failure via ConnectTimeout (elapsed=\${elapsed}s rc=\$rc)"
  exit 1
}
SH
}

check_sigkill_and_recover() { # NAME PHASE(backup|prune) REPO_DIR CHECK_FILE CHECK_HASH
  local name=$1 phase=$2 repo=$3 file=$4 want_sha=$5
  in_vm "sudo bash -se -- '$name' '$phase' '$repo' '$file' '$want_sha'" <<'SH'
set -euo pipefail
name=$1 phase=$2 repo=$3 file=$4 want_sha=$5
systemctl reset-failed "backup-$name.service" 2>/dev/null || true
if [[ $phase == backup ]]; then
  pat='backup '
else
  pat='forget .*--prune'
fi
systemctl start --no-block "backup-$name.service"
killed=0
shopt -s nullglob
for ((i = 0; i < 400; i++)); do
  # flock and timeout also have the whole script in their arguments.
  pid=$(pgrep -f "^([^ ]*/)?[.]?restic(-wrapped)?( [^ ]+)* $pat" | head -n 1 || true)
  if [[ -n $pid ]]; then
    for ((j = 0; j < 200; j++)); do
      real_locks=0
      for lf in "$repo"/locks/*; do
        [[ $lf == *-tmp-* ]] || real_locks=1
      done
      if ((real_locks == 1)); then
        kill -KILL "$pid" || exit 1
        killed=1
        break 2
      fi
    done
  fi
  sleep 0.01
done
((killed == 1)) || { echo "did not catch restic in phase $phase with a non-tmp lock"; exit 1; }
for ((i = 0; i < 50; i++)); do
  state=$(systemctl show -P ActiveState "backup-$name.service")
  [[ $state != activating && $state != deactivating ]] && break
  sleep 0.1
done
locks=0
for lf in "$repo"/locks/*; do
  [[ $lf == *-tmp-* ]] || locks=$((locks + 1))
done
((locks >= 1)) || { echo "expected stale non-tmp lock left after SIGKILL in $phase"; exit 1; }
systemctl reset-failed "backup-$name.service" 2>/dev/null || true
systemctl start "backup-$name.service"
left=0
for lf in "$repo"/locks/*; do
  [[ $lf == *-tmp-* ]] || left=$((left + 1))
done
((left == 0)) || { echo "stale non-tmp lock still present after recovery run: $left"; exit 1; }
/etc/backup/"$name" check >/dev/null
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
/etc/backup/"$name" restore latest --include "$file" --target "$out" >/dev/null
got_sha=$(sha256sum "$out$file" | awk '{print $1}')
[[ $got_sha == "$want_sha" ]] || { echo "restored $file sha mismatch after SIGKILL($phase): $got_sha != $want_sha"; exit 1; }
echo "sigkill-recovered-$phase"
SH
}

check_full_disk_recovers() { # NAME MNT_DIR DATA_FILE WANT_SHA
  local name=$1 mnt=$2 data_file=$3 want_sha=$4 since jlog
  since=$(in_vm date +%s) || return
  in_vm "sudo bash -se -- '$name' '$mnt'" <<'SH'
set -euo pipefail
name=$1 mnt=$2
avail=$(df -BM --output=avail "$mnt" | tail -n 1 | tr -dc '0-9')
((avail <= 4)) || { echo "disk at $mnt not full before recovery test (avail=${avail}M)"; exit 1; }
systemctl reset-failed "backup-$name.service" 2>/dev/null || true
systemctl start "backup-$name.service"
echo "full-disk-recovered"
SH
  jlog=$(unit_journal "$name" "$since") || return
  if ! grep -qiF -- "no space left" <<<"$jlog"; then
    echo "full-disk recovery journal did not mention 'no space left':"
    echo "$jlog"
    return 1
  fi
  in_vm "bash -se -- '$name' '$data_file' '$want_sha'" <<'SH'
set -euo pipefail
name=$1 file=$2 want=$3
out=$(mktemp -d)
trap 'sudo rm -rf "$out"' EXIT
sudo /etc/backup/"$name" restore latest --include "$file" --target "$out" >/dev/null
got=$(sudo sha256sum "$out$file" | awk '{print $1}')
[[ $got == "$want" ]] || { echo "latest after full-disk recovery does not match new 3 MiB file"; exit 1; }
SH
}
