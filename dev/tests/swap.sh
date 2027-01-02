# shellcheck shell=bash disable=SC2034,SC2154
# Swap: file, resize, disk, missing disk and zram, 1.5 GB swap for agent and box, agos-check --all, undo and restart.
builds=()

try=$state/try
swap_work=/var/tmp/agos-swap-test

write_swap() { # Blood list items for Machine.swap
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  sed -i "0,/open_ports: .*/s//&, swap: [$1]/" "$try/config/machines.blood"
}

config_swap() { write_swap "$1" && apply "$try"; }

remote_bash() {
  in_vm 'f=$(mktemp /tmp/agos-swap.XXXXXX) && cat >"$f" && sudo bash -euo pipefail "$f" </dev/null; r=$?; rm -f "$f"; exit "$r"'
}

allocate_1_5g() { # MODE(agent|box) WANT(ok|fail)
  local mode=$1 want=$2 rc=0 out
  if [[ $mode == agent ]]; then
    out="$state/swap-agent"
    in_vm 'systemd-run --user --wait --pipe --collect -p MemoryMax=256M python3 -c "import sys; n=1900*1024*1024; b=bytearray(n); b[::4096]=bytes([1])*(n//4096); s=next(int(l.split()[1]) for l in open(\"/proc/self/status\") if l.startswith(\"VmSwap:\")); print(f\"swap_kb={s} tag={sys.argv[1]}-{6*7}\")" agent-swap' </dev/null >"$out" 2>&1 || rc=$?
  else
    out="$state/swap-box"
    in_vm 'if [[ ! -d ~/dev/swaptest/.git ]]; then mkdir -p ~/dev/swaptest && git -C ~/dev/swaptest init -q && git -C ~/dev/swaptest config user.name Agent && git -C ~/dev/swaptest config user.email agent@example.org && git -C ~/dev/swaptest commit -q --allow-empty -m start; fi && cd ~/dev/swaptest && agos box run --memory 256M -- python3 -c "import sys; n=1900*1024*1024; b=bytearray(n); b[::4096]=bytes([1])*(n//4096); s=next(int(l.split()[1]) for l in open(\"/proc/self/status\") if l.startswith(\"VmSwap:\")); print(f\"swap_kb={s} tag={sys.argv[1]}-{6*7}\")" box-swap' </dev/null >"$out" 2>&1 || rc=$?
  fi
  cat "$out"
  if [[ $want == ok ]]; then
    ((rc == 0)) && grep -q "tag=${mode}-swap-42" "$out" &&
      awk -F'[ =]' '/swap_kb=/{exit !($2 >= 1500000)}' "$out"
  else
    ((rc != 0)) || { echo "$mode unexpectedly succeeded without extra swap"; return 1; }
    if grep -q 'swap_kb=' "$out"; then
      echo "$mode printed swap_kb= instead of hitting OOM"
      return 1
    fi
    if [[ $mode == agent ]]; then
      grep -qi 'oom' "$out" || { echo "agent failed without reporting oom"; return 1; }
    else
      grep -qF 'because the box has only 256 MB of memory' "$out" || { echo "box failed without reporting memory limit"; return 1; }
    fi
  fi
}

check_swap_limits() { # EXPECTED_BYTES
  local want=$1
  remote_bash <<EOF
for unit in user.slice machine.slice agos.slice nix-daemon.service; do
  got=\$(systemctl show -P MemorySwapMax "\$unit")
  if [[ \$got != "$want" ]]; then
    echo "\$unit MemorySwapMax=\$got want=$want"
    exit 1
  fi
done
EOF
}

check_box_swap_limit() { # EXPECTED_BYTES
  local want=$1 got
  got=$(in_vm 'if [[ ! -d ~/dev/swaptest/.git ]]; then mkdir -p ~/dev/swaptest && git -C ~/dev/swaptest init -q && git -C ~/dev/swaptest config user.name Agent && git -C ~/dev/swaptest config user.email agent@example.org && git -C ~/dev/swaptest commit -q --allow-empty -m start; fi && cd ~/dev/swaptest && { agos box rm >/dev/null 2>&1 || true; } && agos box run --memory 256M -- true >/dev/null && unit=$(systemctl --user list-units --type=service --state=active --plain --no-legend "agos-box-swaptest-*.service" | awk "{print \$1; exit}") && test -n "$unit" && systemctl --user show -P MemorySwapMax "$unit"' </dev/null 2>&1) || {
    printf '%s\n' "$got"
    return 1
  }
  got=$(tail -n 1 <<<"$got")
  if [[ $got != "$want" ]]; then
    echo "box MemorySwapMax=$got want=$want"
    return 1
  fi
}

without_swap_cannot_use_1_5g() {
  remote_bash <<'EOF' || return
df -h /
free -m
cat /proc/swaps
[[ $(systemctl show -P ExecMainStartTimestampMonotonic agos-swap-clean.service) == 0 ]]
mkdir -p /var/lib/agos
echo keep >/var/lib/agos/swap-notes
EOF
  config_swap "" || return
  check_swap_limits 1073741824 || return
  check_box_swap_limit 1073741824 || return
  allocate_1_5g agent fail || return
  allocate_1_5g box fail
}

file_swap_allows_1_5g_for_agent_and_box() {
  config_swap '.File { gb: 2 }' || return
  check_swap_limits 3221225472 || return
  check_box_swap_limit 3221225472 || return
  remote_bash <<'EOF' || return
file=$(awk 'NR>1 && $2=="file"{print $1; exit}' /proc/swaps)
if [[ -z $file ]]; then echo "no swap file active in /proc/swaps"; cat /proc/swaps; exit 1; fi
[[ $file == /var/lib/agos/swap/swap-2g && $(stat -c %u:%a "$file") == 0:600 ]]
[[ $(stat -c %u:%a /var/lib/agos/swap) == 0:700 ]]
echo keep >"$file.new"
echo "$file" >/run/agos-test-swapfile
echo "--    active swap file: $file"
EOF
  allocate_1_5g agent ok || return
  allocate_1_5g box ok
}

refuses_swap_file_leaving_under_25_percent() {
  local before gb
  before=$(in_vm readlink /run/current-system) || return
  remote_bash <<'EOF' || return
read -r size avail < <(df -B1 --output=size,avail / | tail -n 1)
python3 - "$size" "$avail" <<'PY' >/run/agos-test-refuse-gb
import sys
size, avail = int(sys.argv[1]), int(sys.argv[2])
gib = 1024 ** 3
gb = int((avail - 0.10 * size) // gib)
assert gb >= 1, f"disk too small: size={size} avail={avail}"
left = avail - gb * gib
assert 0 < left < 0.25 * size, f"computed gb={gb} leaves {left}/{size}"
print(gb)
PY
EOF
  gb=$(in_vm cat /run/agos-test-refuse-gb) || return
  echo "--    testing refusal with .File { gb: $gb } (~10% free left)"
  if config_swap ".File { gb: $gb }" >"$state/refused" 2>&1; then
    echo "accepted ${gb} GB swap file leaving less than 25% free"
    return 1
  fi
  grep -qF '25%' "$state/refused" || { cat "$state/refused"; return 1; }
  [[ $(in_vm readlink /run/current-system) == "$before" ]]
}

login_under_pressure() {
  local monitor start duration worst=0 count=0 rc=0 log=$state/pressure
  # An independent observer can still report the kill time if the SSH session stalls.
  in_vm 'sudo systemd-run --quiet --collect --wait --pipe bash -euo pipefail' >"$log" <<'EOF' &
export PATH=/run/current-system/sw/bin
file=$(cat /run/agos-test-swapfile)
awk -v f="$file" '$1==f && $2=="file" && $3>2000000 {ok=1} END {exit !ok}' /proc/swaps
unit=agos-login-runaway.service
trap 'systemctl stop "$unit" 2>/dev/null || true; systemctl reset-failed "$unit" 2>/dev/null || true' EXIT
systemd-run --quiet --unit="$unit" --slice=user.slice -p RuntimeMaxSec=60 -- tail /dev/zero
echo started
# A deactivating unit may not have an exit timestamp yet.
while [[ $(systemctl show -P ActiveState "$unit") =~ ^(activating|active|deactivating)$ ]]; do sleep 0.05; done
result=$(systemctl show -P Result "$unit")
start=$(systemctl show -P ExecMainStartTimestampMonotonic "$unit")
end=$(systemctl show -P ExecMainExitTimestampMonotonic "$unit")
echo "--    user.slice runaway: $result in $(((end-start)/1000)) ms"
[[ $result == oom-kill ]] && ((end > start && end-start <= 60000000))
EOF
  monitor=$!
  while [[ ! -s $log ]] && kill -0 "$monitor" 2>/dev/null; do sleep 0.02; done
  while kill -0 "$monitor" 2>/dev/null; do
    start=${EPOCHREALTIME/./}
    in_vm true </dev/null || rc=1
    duration=$((${EPOCHREALTIME/./} - start))
    ((duration <= worst)) || worst=$duration
    count=$((count + 1))
  done
  wait "$monitor" || rc=1
  cat "$log"
  echo "--    $count new SSH logins as agent, slowest $((worst / 1000)) ms"
  ((rc == 0 && count > 0 && worst <= 10000000))
}

agos_check_all_with_swap_on() {
  remote_bash <<'EOF' || return
if [[ ! -s /run/agos-test-swapfile ]]; then echo "no swap file recorded"; exit 1; fi
file=$(cat /run/agos-test-swapfile)
if ! grep -qF "$file" /proc/swaps; then echo "swap file not active: $file"; cat /proc/swaps; exit 1; fi
EOF
  in_vm 'sudo agos-check --all' </dev/null
}

resize_disk_zram_restart_and_undo() {
  local swapfile1 swapfile2 disk_uuid missing_swap
  swapfile1=$(in_vm 'cat /run/agos-test-swapfile') || return
  in_vm 'sudo agos undo' </dev/null >"$state/undo" 2>&1 || { cat "$state/undo"; return 1; }
  grep -F -- "$swapfile1" "$state/undo" | grep -qF 'after a restart' || { echo "undo did not name $swapfile1 with 'after a restart'"; cat "$state/undo"; return 1; }
  check_swap_limits 1073741824 || return
  # Old swap file must remain active until reboot.
  in_vm "awk -v f='$swapfile1' 'NR>1 && \$1==f{ok=1} END{exit !ok}' /proc/swaps" || { echo "old swap file $swapfile1 left /proc/swaps before reboot"; return 1; }

  # Prepare a swap disk image (with real UUID) both on a loop device now and as a persistent virtio disk across reboot.
  remote_bash <<EOF || return
rm -rf "$swap_work"
mkdir -p "$swap_work"
truncate -s 256M "$swap_work/swap.raw"
loop=\$(losetup --find --show "$swap_work/swap.raw")
mkswap -q "\$loop" >/dev/null
sync "$swap_work/swap.raw"
udevadm settle --timeout=5
uuid=\$(blkid -s UUID -o value "\$loop")
for _ in \$(seq 1 25); do
  if [[ -e /dev/disk/by-uuid/\$uuid ]]; then break; fi
  sleep 0.2
done
if [[ ! -e /dev/disk/by-uuid/\$uuid ]]; then echo "missing /dev/disk/by-uuid/\$uuid"; exit 1; fi
echo "\$uuid" >"$swap_work/swap.uuid"
echo "\$loop" >"$swap_work/swap.loop"
EOF
  disk_uuid=$(in_vm "cat $swap_work/swap.uuid") || return
  in_vm "head -c 65536 $swap_work/swap.raw" >"$state/swapdisk.raw" || return
  truncate -s 256M "$state/swapdisk.raw" || return

  config_swap ".File { gb: 1 }, .Disk { from: \"UUID=$disk_uuid\", gb: 1 }, .Memory { gb: 2 }" || return
  check_swap_limits 5368709120 || return
  remote_bash <<EOF || return
disk_dev=\$(readlink -f "/dev/disk/by-uuid/$disk_uuid")
if ! awk -v d="\$disk_dev" 'NR>1 && \$1==d{found=1} END{exit !found}' /proc/swaps; then
  echo "swap disk \$disk_dev is not active in /proc/swaps:"
  cat /proc/swaps
  exit 1
fi
if ! awk -v f="$swapfile1" 'NR>1 && \$1==f{found=1} END{exit !found}' /proc/swaps; then
  echo "old swap file $swapfile1 left /proc/swaps before reboot:"
  cat /proc/swaps
  exit 1
fi
if [[ ! -e /etc/systemd/zram-generator.conf ]]; then echo "missing /etc/systemd/zram-generator.conf"; exit 1; fi
if ! grep -Fxq 'zram-size=2048' /etc/systemd/zram-generator.conf; then
  echo "expected zram-size=2048 in /etc/systemd/zram-generator.conf:"
  cat /etc/systemd/zram-generator.conf
  exit 1
fi
newfile=\$(awk -v old="$swapfile1" 'NR>1 && \$2=="file" && \$1!=old{print \$1; exit}' /proc/swaps)
if [[ -z \$newfile ]]; then
  echo "no new swap file distinct from $swapfile1 active in /proc/swaps:"
  cat /proc/swaps
  exit 1
fi
# zram must outrank both file and disk swap.
awk -v f="\$newfile" -v d="\$disk_dev" '
  NR>1 && \$1 ~ /zram/ { zp=\$5 }
  NR>1 && \$1 == f { fp=\$5 }
  NR>1 && \$1 == d { dp=\$5 }
  END { exit !(zp != "" && fp != "" && dp != "" && zp > fp && zp > dp) }
' /proc/swaps || { echo "unexpected swap priorities before reboot:"; cat /proc/swaps; exit 1; }
echo "\$newfile" >/run/agos-test-swapfile2
echo "\$disk_dev" >/run/agos-test-swapdisk
EOF
  swapfile2=$(in_vm cat /run/agos-test-swapfile2) || return
  [[ $swapfile2 == *1* && $swapfile2 != "$swapfile1" ]] || {
    echo "expected resized swap file name to include size 1 and differ from $swapfile1, got $swapfile2"
    return 1
  }

  # Undo before reboot: limits drop immediately while old file and disk stay active under pressure until reboot.
  in_vm 'sudo agos undo' </dev/null >"$state/undo-disk" 2>&1 || { cat "$state/undo-disk"; return 1; }
  check_swap_limits 1073741824 || return
  remote_bash <<EOF || return
disk_dev=\$(cat /run/agos-test-swapdisk)
for entry in "$swapfile1" "$swapfile2" "\$disk_dev"; do
  awk -v e="\$entry" 'NR>1 && \$1==e{ok=1} END{exit !ok}' /proc/swaps || {
    echo "\$entry disappeared from /proc/swaps before reboot:"
    cat /proc/swaps
    exit 1
  }
done
EOF
  in_vm 'systemd-run --user --wait --pipe --collect -p MemoryMax=128M python3 -c "n=384*1024*1024; b=bytearray(n); b[::4096]=bytes([1])*(n//4096)"' </dev/null || return

  # Re-apply .File { gb: 1 }, persistent .Disk (UUID=$disk_uuid), and .Memory { gb: 2 }, then reboot with the real virtio disk.
  config_swap ".File { gb: 1 }, .Disk { from: \"UUID=$disk_uuid\", gb: 1 }, .Memory { gb: 2 }" || return
  extra_qemu="-drive file=$state/swapdisk.raw,format=raw,if=none,id=swapdisk -device virtio-blk-pci,drive=swapdisk,serial=agos-swap"
  halt
  up "$(<"$state/vm")" || return
  remote_bash <<EOF || return
if [[ -e "$swapfile1" ]]; then echo "old swap file $swapfile1 still exists after restart"; exit 1; fi
if ! awk -v f="$swapfile2" 'NR>1 && \$1==f{found=1} END{exit !found}' /proc/swaps; then
  echo "swap file $swapfile2 is not active after restart:"
  cat /proc/swaps
  exit 1
fi
disk_dev=\$(readlink -f "/dev/disk/by-uuid/$disk_uuid")
if ! awk -v d="\$disk_dev" 'NR>1 && \$1==d{found=1} END{exit !found}' /proc/swaps; then
  echo "persistent swap disk \$disk_dev is not active after restart:"
  cat /proc/swaps
  exit 1
fi
zram_size=\$(cat /sys/block/zram0/disksize)
if [[ \$zram_size != 2147483648 ]]; then
  echo "/sys/block/zram0/disksize=\$zram_size want=2147483648"
  exit 1
fi
awk -v f="$swapfile2" -v d="\$disk_dev" '
  NR>1 && \$1 ~ /zram/ { zp=\$5 }
  NR>1 && \$1 == f { fp=\$5 }
  NR>1 && \$1 == d { dp=\$5 }
  END { exit !(zp != "" && fp != "" && dp != "" && zp > fp && zp > dp) }
' /proc/swaps || { echo "unexpected swap priorities after restart:"; cat /proc/swaps; exit 1; }
echo "\$disk_dev" >/run/agos-test-swapdisk
EOF

  # Remove file and real disk (replacing with a missing disk) and verify both stay active until reboot.
  config_swap '.Disk { from: "UUID=00000000-0000-0000-0000-00000000dead", gb: 1 }' >"$state/swap-off" 2>&1 || { cat "$state/swap-off"; return 1; }
  grep -F -- "$swapfile2" "$state/swap-off" | grep -qF 'after a restart' || { echo "removing swap did not name $swapfile2 with 'after a restart'"; cat "$state/swap-off"; return 1; }
  grep -F -- "$disk_uuid" "$state/swap-off" | grep -qF 'after a restart' || { echo "removing swap did not name $disk_uuid with 'after a restart'"; cat "$state/swap-off"; return 1; }
  check_swap_limits 2147483648 || return
  remote_bash <<EOF || return
disk_dev=\$(cat /run/agos-test-swapdisk)
for entry in "$swapfile2" "\$disk_dev"; do
  awk -v e="\$entry" 'NR>1 && \$1==e{ok=1} END{exit !ok}' /proc/swaps || {
    echo "\$entry disappeared before reboot:"
    cat /proc/swaps
    exit 1
  }
done
EOF
  missing_swap=$(in_vm 'for u in /run/current-system/units/*.swap; do if grep -q "00000000-0000-0000-0000-00000000dead" "$u"; then basename "$u"; break; fi; done') || return
  [[ -n $missing_swap ]] || { echo "could not find missing .swap unit in /run/current-system/units"; return 1; }
  extra_qemu=""
  halt
  up "$(<"$state/vm")" || return
  remote_bash <<EOF || return
if [[ -e "$swapfile2" ]]; then echo "swap file still exists after restart: $swapfile2"; exit 1; fi
if grep -qF "$swapfile2" /proc/swaps; then echo "swap file still active after restart"; cat /proc/swaps; exit 1; fi
[[ \$(</var/lib/agos/swap-notes) == keep && \$(<"$swapfile1.new") == keep ]]
rm -rf "$swap_work"
EOF
  in_vm 'sudo agos-check' </dev/null >"$state/check-missing-swap" 2>&1 || { cat "$state/check-missing-swap"; return 1; }
  if grep -q '^FAIL .*no_failed_service' "$state/check-missing-swap"; then
    echo "agos-check counted missing swap disk as failed service"
    cat "$state/check-missing-swap"
    return 1
  fi
  grep -qF "$missing_swap" "$state/check-missing-swap" || {
    echo "agos-check did not name missing swap unit $missing_swap"
    cat "$state/check-missing-swap"
    return 1
  }
  config_swap "" || return
  check_swap_limits 1073741824
}

tests() {
  expect - "without extra swap, agent and box cannot use 1.5 GB of swap" without_swap_cannot_use_1_5g
  expect - "with a 2 GB swap file, agent and box both use 1.5 GB of swap" file_swap_allows_1_5g_for_agent_and_box
  expect - "a fresh agent login takes at most 10 s while user.slice kills a runaway within 60 s" login_under_pressure
  expect - "swap file leaving less than 25% free disk is refused" refuses_swap_file_leaving_under_25_percent
  expect - "agos-check --all passes with swap on" agos_check_all_with_swap_on
  expect - "resize, disk and zram swap work across restart, missing swap disk is named, and removal deletes file" resize_disk_zram_restart_and_undo
  ((failed != 0)) || expect U28 "swap behaves as specified" true
  timed "swap"
}
