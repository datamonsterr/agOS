# shellcheck shell=bash disable=SC2034,SC2154
# Swap: file, disk and zram, 1.5 GB swap for agent and box, agos-check --all, undo and restart.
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
    ((rc != 0))
  fi
}

check_swap_limits() { # EXPECTED_BYTES
  local want=$1
  remote_bash <<EOF | grep -Fx limits-ok || return
for unit in user.slice machine.slice agos.slice nix-daemon.service; do
  got=\$(systemctl show -P MemorySwapMax "\$unit")
  if [[ \$got != "$want" ]]; then
    echo "\$unit MemorySwapMax=\$got want=$want"
    exit 1
  fi
done
echo limits-ok
EOF
}

without_swap_cannot_use_1_5g() {
  remote_bash <<'EOF' || return
df -h /
free -m
cat /proc/swaps
EOF
  config_swap "" || return
  check_swap_limits 1073741824 || return
  allocate_1_5g agent fail || return
  allocate_1_5g box fail
}

file_swap_allows_1_5g_for_agent_and_box() {
  config_swap '.File { gb: 2 }' || return
  check_swap_limits 3221225472 || return
  remote_bash <<'EOF' | grep -Fx swapfile-active || return
file=$(awk 'NR>1 && $2=="file"{print $1; exit}' /proc/swaps)
if [[ -z $file ]]; then echo "no swap file active in /proc/swaps"; cat /proc/swaps; exit 1; fi
echo "$file" >/run/agos-test-swapfile
echo "--    active swap file: $file"
echo swapfile-active
EOF
  allocate_1_5g agent ok || return
  allocate_1_5g box ok
}

refuses_swap_file_leaving_under_25_percent() {
  local before
  before=$(in_vm readlink /run/current-system) || return
  if config_swap '.File { gb: 100 }' >"$state/refused" 2>&1; then
    echo "accepted 100 GB swap file on 8 GB disk"
    return 1
  fi
  grep -qiE '25%|free|space' "$state/refused" || { cat "$state/refused"; return 1; }
  [[ $(in_vm readlink /run/current-system) == "$before" ]]
}

agos_check_all_with_swap_on() {
  remote_bash <<'EOF' | grep -Fx swap-on || return
if [[ ! -s /run/agos-test-swapfile ]]; then echo "no swap file recorded"; exit 1; fi
file=$(cat /run/agos-test-swapfile)
if ! grep -qF "$file" /proc/swaps; then echo "swap file not active: $file"; exit 1; fi
echo swap-on
EOF
  in_vm 'sudo agos-check --all' </dev/null
}

undo_disk_memory_and_restart_removes_file() {
  local swapfile disk_uuid
  swapfile=$(in_vm 'cat /run/agos-test-swapfile') || return
  in_vm 'sudo agos undo' </dev/null >"$state/undo" 2>&1 || { cat "$state/undo"; return 1; }
  grep -q 'restart' "$state/undo" || { echo "undo did not say swap leaves after restart"; cat "$state/undo"; return 1; }
  check_swap_limits 1073741824 || return

  # Prepare a swap disk (loop file with UUID) and test .Disk + .Memory.
  remote_bash <<EOF | grep -Fx swapdisk-ready || return
rm -rf "$swap_work"
mkdir -p "$swap_work"
truncate -s 256M "$swap_work/swap.raw"
loop=\$(losetup --find --show "$swap_work/swap.raw")
mkswap -q "\$loop" >/dev/null
uuid=\$(blkid -s UUID -o value "\$loop")
echo "\$uuid" >"$swap_work/swap.uuid"
echo "\$loop" >"$swap_work/swap.loop"
echo swapdisk-ready
EOF
  disk_uuid=$(in_vm "cat $swap_work/swap.uuid") || return
  config_swap ".Disk { from: \"UUID=$disk_uuid\", gb: 1 }, .Memory { gb: 1 }" || return
  check_swap_limits 3221225472 || return
  remote_bash <<'EOF' | grep -Fx zram-conf-ok || return
if [[ ! -e /etc/systemd/zram-generator.conf ]]; then echo "missing /etc/systemd/zram-generator.conf"; exit 1; fi
grep -q 'zram-size' /etc/systemd/zram-generator.conf
echo zram-conf-ok
EOF
  config_swap "" >"$state/swap-off" 2>&1 || { cat "$state/swap-off"; return 1; }
  grep -q 'restart' "$state/swap-off" || { echo "removing swap did not say after restart"; cat "$state/swap-off"; return 1; }
  check_swap_limits 1073741824 || return

  # After restart, the swap file must be gone and inactive.
  halt
  up "$(<"$state/vm")" || return
  remote_bash <<EOF | grep -Fx swapfile-gone || return
if [[ -e "$swapfile" ]]; then echo "swap file still exists after restart: $swapfile"; exit 1; fi
if grep -qF "$swapfile" /proc/swaps; then echo "swap file still active after restart"; cat /proc/swaps; exit 1; fi
rm -rf "$swap_work"
echo swapfile-gone
EOF
}

tests() {
  expect - "without extra swap, agent and box cannot use 1.5 GB of swap" without_swap_cannot_use_1_5g
  expect - "with a 2 GB swap file, agent and box both use 1.5 GB of swap" file_swap_allows_1_5g_for_agent_and_box
  expect - "swap file leaving less than 25% free disk is refused" refuses_swap_file_leaving_under_25_percent
  expect - "agos-check --all passes with swap on" agos_check_all_with_swap_on
  expect - "undo restores limits, disk and memory swap work, and restart deletes swap file" undo_disk_memory_and_restart_removes_file
  timed "swap"
}
