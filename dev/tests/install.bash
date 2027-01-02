# shellcheck shell=bash disable=SC2034,SC2154
# A second disk in the development VM becomes the only disk of a new machine, which starts with BIOS or UEFI, the
# "mode". Each mode has two parts, so that a job in CI stays short: "access" is what the installer refuses, and who
# gets in. "update" is a new release. With AGOS_SERVERS=1, the machine gets all that the installer turns on, with the
# real downloads from their makers, and both parts run on that one machine.
if [[ ${AGOS_SERVERS:-} == 1 ]]; then part=all; fi
# shellcheck source=dev/tests/update.sh
. dev/tests/update.sh
builds=(install-tools boot-test)
if [[ $part != access ]]; then builds+=("dev-next-$mode" dev-release-key); fi

fill_disk() {
  in_vm "sudo env PATH=$tools/bin:\$PATH bash -es -- $mode $part" <<'GUEST'
disk=/dev/disk/by-id/virtio-agos-target
[[ -b $disk && $(lsblk -ndo SERIAL "$disk") == agos-target ]]
config=/home/agent/target/config
# Everything that is wrong is found before the disk is touched.
refused() { # WORDS SED-COMMAND
  rm -rf /tmp/wrong
  cp -r /home/agent/target /tmp/wrong
  sed -i "$2" /tmp/wrong/config/machines.blood
  if agos-install-system --check /tmp/wrong/config >/tmp/refused 2>&1; then echo "not refused: $1"; exit 1; fi
  grep -F "$1" /tmp/refused
}
if [[ $2 != update ]]; then
  refused 'no package "git-no-such"' 's/"git"/"git-no-such"/'
  refused 'no such time zone "Asia/Nowhere"' 's|Asia/Ho_Chi_Minh|Asia/Nowhere|'
  refused 'type_mismatch' 's/ssh: true/ssh: 1/'
  refused 'add a key to ssh_keys' 's/ssh_keys: .*/ssh_keys: []/'
  if [[ $1 == bios ]]; then refused 'there is no disk' 's/virtio-agos-target/virtio-other/'; fi
fi
# As a service calls it: without HOME, and here without anything else.
install=$(type -P agos-install-system)
env -i "$install" --check "$config"
cmp -n 1048576 "$disk" /dev/zero
if [[ $1 == bios ]]; then
  sgdisk -n 1:0:+1M -t 1:ef02 -n 2:0:+1G -t 2:8300 -n 3:0:0 -t 3:8300 "$disk"
  udevadm settle
  mkfs.ext4 -q -L agos-boot "$disk-part2"
  root=$disk-part3 boot=$disk-part2
else
  sgdisk -n 1:0:+1G -t 1:ef00 -n 2:0:0 -t 2:8300 "$disk"
  udevadm settle
  mkfs.vfat -n AGOS-BOOT "$disk-part1"
  root=$disk-part2 boot=$disk-part1
fi
mkfs.xfs -q -L agos-root "$root"
udevadm settle
mount --mkdir -t xfs "$root" /mnt
if agos-install-system /mnt "$config" >/tmp/no-boot 2>&1; then exit 1; fi
grep -F "/mnt/boot is not mounted" /tmp/no-boot
test ! -e /mnt/nix
mount --mkdir "$boot" /mnt/boot
env -i "$install" /mnt "$config"
# A retry on the same mounts must leave a bootable machine with the same system.
if [[ $1 == bios && $2 != update ]]; then
  profile() { readlink "/mnt/nix/var/nix/profiles/$(readlink /mnt/nix/var/nix/profiles/system)"; }
  system=$(profile)
  agos-install-system /mnt "$config"
  test "$(profile)" = "$system"
fi
umount /mnt/boot /mnt
GUEST
}

boot_disk() {
  local start=$SECONDS efi=() as=()
  lap=${EPOCHREALTIME/./}
  if [[ $1 == uefi ]]; then
    efi=(-drive "if=pflash,format=raw,readonly=on,file=$boot_test/firmware" -drive "if=pflash,format=raw,file=$state/vars")
    # The boot menu adds this to its entry, so the serial port shows why a start hangs.
    efi+=(-smbios "type=11,value=io.systemd.boot.kernel-cmdline-extra=console=ttyS0 systemd.journald.forward_to_console=1")
  fi
  if [[ $EUID == 0 ]]; then
    as=(setpriv --reuid=1000 --regid="$(stat -c %g /dev/kvm)" --clear-groups env HOME="$state")
  fi
  setsid "${as[@]}" "$boot_test/qemu" -enable-kvm -cpu host -smp 2 -m 3072 -machine q35 -display none \
    -serial "file:$state/serial" -pidfile "$state/pid" "${efi[@]}" \
    -drive "file=$image,format=raw,if=virtio" -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$first_port-:22" \
    8>&- </dev/null >"$state/qemu.log" 2>&1 &
  while ((SECONDS - start < 100)); do
    ssh_wait=2 in_vm true 2>/dev/null && { timed "boot from $1 disk"; return; }
    running || ((SECONDS - start < 5)) || break
    sleep 1
  done
  tail -n 700 "$state/qemu.log" "$state/serial"
  return 1
}

installed() {
  in_vm 'set -e
    test "$(hostname)" = desk
    agos hello | grep -F "on desk"
    git --version
    git-lfs --version
    if grep NixOS /etc/issue; then exit 1; fi
    grep "agOS $(cat /etc/agos/version)" /etc/issue
    menu=$(sudo find /boot \( -path "*/entries/*.conf" -o -name grub.cfg \) -exec grep -hE "^title |menuentry " {} +)
    echo "$menu"
    grep "agOS.* $(cat /etc/agos/version)" <<<"$menu"
    if grep NixOS <<<"$menu" || grep "^PRETTY_NAME=.*NixOS" /etc/os-release; then exit 1; fi
    test "$(date +%Z)" = +07
    test "$(stat -c %a:%u:%g /etc/ssh/authorized_keys.d/agent)" = 444:0:0
    test -w ~/agos/config/machines.blood
    test "$(sudo -n id -u)" = 0
    console() { loginctl list-sessions --no-legend | awk "/agent .*tty1/ { print \$1 }"; }
    # The time does not matter here, and a computer of CI can be slow. A console that stays away says why.
    until_console() {
      for _ in {1..120}; do
        # Ask once for each round: the old session can end between two questions.
        next=$(console)
        [[ -n $next && $next != "${1:-}" ]] && return 0
        sleep 0.5
      done
      loginctl list-sessions; systemctl list-jobs; systemctl status --no-pager getty@tty1
      sudo journalctl --no-pager -b -n 60 -u getty@tty1 -u systemd-logind
      return 1
    }
    until_console
    first=$next
    # After "exit" it logs in again: nobody has a password.
    sudo loginctl terminate-session "$first"
    until_console "$first"
    echo "console session $first, then $next"
    test -z "$(find ~/agos ! -user agent -print -quit)"
    systemctl is-active systemd-timesyncd
    systemctl is-active iwd
    test -e /dev/disk/by-label/agos-root
    systemctl --user is-active default.target
    agos-check
    agos apply ~/agos/config | grep "live already"
    sed -i "s|Asia/Ho_Chi_Minh|Etc/UTC|" ~/agos/config/machines.blood
    agos apply ~/agos/config
    test "$(readlink /etc/localtime)" = /etc/zoneinfo/Etc/UTC
    agos undo
    test "$(readlink /etc/localtime)" = /etc/zoneinfo/Asia/Ho_Chi_Minh
    sed -i "s|Etc/UTC|Asia/Ho_Chi_Minh|;s/open_ports: \[\]/open_ports: [8181]/" ~/agos/config/machines.blood
    agos apply ~/agos/config
    sudo iptables -C agos-ports -p tcp --dport 8181 -j ACCEPT'
}

# Leaves 8 MB in /boot. No system needs the file, so what writes the menu has to remove it.
fill='fill() {
  local size=$(($(df -B1 --output=avail /boot | tail -n 1) - 8000000))
  if [[ -d /boot/kernels ]]; then fallocate -l "$size" /boot/kernels/junk.efi; else head -c "$size" /dev/zero >/boot/EFI/nixos/junk.efi; fi
  df -h /boot
}
'
# With BIOS, the first menu of an update has the new system already, so it finds the partition full. With UEFI,
# the first one only names the old system by its own path, needs no space, and removes the file. So here the next
# try after an update that stopped finds it full: the new initrd is not there. The restart at the end needs it.
made_space() { # MODE
  in_vm 'sudo bash -es' <<<"mode=$1
$fill"'set -o pipefail
    find /boot -type f -size +100k -exec ls -l {} +
    [[ -z $(find /boot -name junk.efi) ]]
    if [[ $mode == bios ]]; then grep "/boot is full" /run/agos-activate.log; exit; fi
    profile=/nix/var/nix/profiles/system
    initrd=/boot$(sed -n "s/^initrd //p" "$(grep -l "init=$profile/init" /boot/loader/entries/nixos-*.conf)")
    hash=$(sha256sum "$initrd")
    rm "$initrd"
    fill
    "$(realpath "$profile")/bin/switch-to-configuration" boot </dev/null 2>&1 | tee /dev/stderr | grep "/boot is full"
    sha256sum --check <<<"$hash"
    [[ -z $(find /boot -name junk.efi) ]]'
}
# Two minutes after the start of the machine the timer fires at once, or up to a minute later. A real update must
# not start here. systemd finds no "true" without its path.
updates_alone() {
  in_vm 'set -e
    cd ~/agos/config
    sudo mkdir -p /run/systemd/system/agos-update.service.d
    printf "[Service]\nExecStart=\nExecStart=/run/current-system/sw/bin/true\n" | sudo tee /run/systemd/system/agos-update.service.d/test.conf
    sudo systemctl daemon-reload
    # Installer enables auto_update by default.
    systemctl is-active agos-update.timer
    agos-check
    systemctl list-timers agos-update.timer --no-pager | tee /dev/stderr | grep "agos-update.service"
    sed -i "s/auto_update: true/auto_update: false/" machines.blood
    agos apply
    if systemctl is-active agos-update.timer; then exit 1; fi
    sed -i "s/auto_update: false/auto_update: true/" machines.blood
    agos apply
    systemctl is-active agos-update.timer
    sudo rm -r /run/systemd/system/agos-update.service.d
    sudo systemctl daemon-reload'
}
# The next release has a base for each way to start. This machine takes its own, and keeps its edited config.
# With BIOS it has the firmware already, and works without that file. With UEFI the next firmware is another one.
updates() { # MODE NEXT_BASE PUBLIC_KEY PID_OF_PACK
  local web=$state/web/download/v$next firmware news
  in_vm 'systemctl is-active agos-update.timer && sudo systemctl stop agos-update.timer' || return
  wait "$4" || { cat "$work/packed"; return 1; }
  firmware=$(nix-store --query --requisites "$2" | grep -e -linux-firmware-for-pcs) || return
  firmware=${firmware#/nix/store/}
  if zstd -dqc "$web/agos.tar.zst" | tar -t | grep -F "${firmware%%-*}"; then echo "the large file has the firmware too"; return 1; fi
  if [[ $1 == bios ]]; then rm "$web/firmware.tar.zst" || return; fi
  send || return
  # The update has no space in /boot until it removes this file, which no system needs.
  in_vm 'sudo bash -es' <<<"$fill"fill || return
  # The machine knows only the real key, which no test has.
  in_vm 'cat >key && sudo mount --bind key /etc/agos/release.pub && sudo AGOS_RELEASES="file://$HOME/web" agos-update' <"$3" >"$state/updated" || { cat "$state/updated"; return 1; }
  cat "$state/updated"
  news=$(grep -c "has new firmware" "$state/updated")
  [[ $1 == bios && $news == 0 || $1 == uefi && $news == 1 ]] &&
    [[ $(in_vm readlink /run/current-system/base) == "$2" ]] &&
    made_space "$1" &&
    in_vm "test \$(cat /etc/agos/version) = $next && test \$(hostname) = desk && agos-check &&
      sudo iptables -C agos-ports -p tcp --dport 8181 -j ACCEPT && agos apply ~/agos/config | grep 'live already'"
}

# Until an agOS that came over SSH has confirmed itself, its boot menu has the way back to the installer. So nothing
# changes the base: no update, no "agos apply --base" and no undo.
keeps_way_back() {
  in_vm 'bash -s' <<'GUEST'
    menu() { sudo find /boot \( -name grub.cfg -o -path "*/entries/*" \) -exec sha256sum {} + | sort; }
    now=$(readlink /run/current-system) entries=$(menu) failed=0 other=
    for system in /nix/var/nix/profiles/system-*-link; do
      [[ $system/base -ef $now/base ]] || other=$(readlink "$system/base")
    done
    [[ -n $other ]] || { echo "there is no other base here"; exit 1; }
    sudo mkdir /.agos-remote && sudo touch /.agos-remote/confirm || exit 1
    for try in "agos apply --base $other $HOME/agos/config" "agos undo"; do
      said=$($try 2>&1) && status=0 || status=$?
      echo "$try: $status: $said"
      [[ $status == 3 && $said == *"journalctl -u agos-confirm"* ]] || failed=1
      [[ $(readlink /run/current-system) == "$now" && $(menu) == "$entries" ]] || { echo "it changed something"; failed=1; }
    done
    sudo rm -r /.agos-remote
    exit "$failed"
GUEST
}
# What decides about the way back finds its programs also when the config has none.
way_back_has_its_programs() {
  in_vm 'bash -s' <<'GUEST'
    failed=0
    for unit in agos-confirm agos-way-in; do
      path=$(systemctl show -P Environment "$unit" | tr ' ' '\n' | sed -n 's/^PATH=//p')
      script=$(systemctl show -P ExecStart "$unit" | sed -n 's/.* path=\([^ ;]*\).*/\1/p')
      path+=:$(sed -n 's/^export PATH=$PATH://p' "$script")
      [[ $path != *current-system/tools* ]] || { echo "$unit uses the tools of the config"; failed=1; }
      for program in agos-check bash cat curl date grep grub-editenv head ip journalctl jq mv rm sed sleep ss sync systemctl timeout touch; do
        # Words of the script, so that this list stays the one of the script.
        grep -qw -e "$program" "$script" || continue
        PATH=$path type -P "$program" >/dev/null || { echo "$unit has no $program"; failed=1; }
      done
      echo "$unit: $path"
      # It decides whether agOS confirms itself, and here it gets no more than there.
      [[ $unit != agos-confirm ]] || sudo env -i PATH="$path" agos-check || failed=1
    done
    exit "$failed"
GUEST
}

# Tailscale lets everything of its network in, with a rule before ours. This is another computer behind such a rule.
# What refuses it at once has no program behind it, because our firewall gives no answer.
peer='peer() { sudo ip netns exec peer timeout 5 bash -c "</dev/tcp/192.0.2.1/$1 && echo open" 2>&1; }'
add_peer() {
  in_vm 'set -e
    sudo ip netns add peer
    sudo ip link add ve-peer type veth peer name eth0 netns peer
    sudo ip addr add 192.0.2.1/30 dev ve-peer
    sudo ip link set ve-peer up
    sudo ip -n peer addr add 192.0.2.2/30 dev eth0
    sudo ip -n peer link set eth0 up
    sudo iptables -I INPUT -i ve-peer -j ACCEPT
    '"$peer"'
    for _ in {1..20}; do [[ $(peer 22) != open ]] || break; sleep 0.5; done
    [[ $(peer 22) == open ]]'
}

# An established session survives closing the port. Verify both firewall families before reopening.
rotate_key() {
  ssh-keygen -q -t ed25519 -C install-test -N '' -f "$work/other" || return
  in_vm 'set -e
    read -r key
    cd ~/agos/config
    before=$(readlink /run/current-system/base)
    sed -i "s/ssh: true/ssh: false/" machines.blood
    agos apply
    test ! -s /etc/ssh/authorized_keys.d/agent
    # Also not at the next start.
    sudo systemctl start multi-user.target
    if systemctl is-active sshd; then exit 1; fi
    '"$peer"'
    # With AGOS_SERVERS=1, also the ports of the servers.
    for port in 22 $(ss -Hltn | grep -E "127\.0\.0\.1:|\[::1\]:" | awk "{ print \$4 }" | sed "s/.*://" | sort -u); do
      answer=$(peer "$port") || true
      echo "port $port from the tailnet: $answer"
      grep -q "Connection refused" <<<"$answer"
    done
    if sudo ss -Hltnp | grep -vE "127\.[0-9.]+(%lo)?:|\[::1\]:|tailscaled"; then echo "this listens to the network"; exit 1; fi
    for fw in iptables ip6tables; do
      if sudo "$fw" -C agos-ports -p tcp --dport 22 -j ACCEPT; then exit 1; fi
    done
    agos-check
    sed -i "s/ssh: false/ssh: true/" machines.blood
    agos apply
    keys=/etc/ssh/authorized_keys.d/agent
    old=$(cat "$keys")
    test -n "$old"
    sed -i "s|ssh_keys: .*|ssh_keys: [\"$key\"]|" machines.blood
    agos apply
    test "$(cat "$keys")" = "$key"
    agos undo
    test "$(cat "$keys")" = "$old"
    agos apply
    test "$(readlink /run/current-system/base)" = "$before"' <"$work/other.pub" || return
  if in_vm true; then echo "the old key still works"; return 1; fi
  install -m 600 "$work/other" "$state/key" && in_vm true
}

# With AGOS_SERVERS=1 only: these are the real downloads, from their makers.
downloads_go_on() {
  in_vm 'set -eo pipefail
    file=/var/lib/t3code/download/t3-0.1.18-linux-x64.tar.gz
    for _ in {1..240}; do (($(stat -c %s "$file" 2>/dev/null || echo 0) < 20000000)) || break; sleep 0.5; done
    agos hello | tee /dev/stderr | grep "^t3code  *downloading, [0-9]* of 198 MB"
    agos hello | grep "^This was at .* Run agos hello to see how the servers are now"
    agos-check | tee /dev/stderr | grep "t3code: downloading"
    before=$(stat -c %s "$file")
    sudo systemctl restart t3code
    sleep 2
    after=$(stat -c %s "$file")
    echo "$before bytes before a restart, and $after after it"
    ((after >= before))'
}
servers_answer() {
  in_vm 'set -eo pipefail
    states() { sort -u /var/lib/{goat2,t3code,orca}/agos-state; }
    for _ in {1..400}; do
      if [[ $(states) == running ]]; then
        read -r uptime _ </proc/uptime
        echo "--    GOAT 2, T3 Code and Orca answered after $uptime s of uptime"
        break
      fi
      sleep 2
    done
    states
    sleep 15
    for service in goat2 t3code orca tailscale; do
      systemctl show -p ActiveState -p NRestarts -p MainPID "$service"
      group=$(systemctl show -P ControlGroup "$service")
      anon=$(grep "^anon " "/sys/fs/cgroup$group/memory.stat" | cut -d" " -f2)
      echo "--    $service memory in bytes: $(systemctl show -P MemoryCurrent "$service") total, $anon anonymous"
    done
    echo "--    disk bytes used on / and /boot: $(df -B1 --output=used / /boot | tail -n+2 | xargs)"
    test -n "${uptime:-}"
    timeout 5 goat2-host status | jq -e ".running"
    curl -fsS --max-time 5 http://127.0.0.1:3773/ >/dev/null
    timeout 5 orca-ide status --json >/dev/null
    test "$(agos hello | grep -cE "^(goat2|t3code|orca)  *running$")" = 3
    # Not its answer: that has the code.
    agos hello | grep -F "run t3 pair"
    timeout 20 t3 pair </dev/null >/dev/null
    test "$(agos-check | grep -cE "^ *(goat2|t3code|orca): running$")" = 3
    for port in 3773 6768; do ss -Hltn "sport = :$port" | grep "127.0.0.1:$port"; done
    for service in goat2 t3code orca; do
      # The server is the only child of the script that starts it.
      main=$(systemctl show -P MainPID "$service")
      # This file ends without a new line, and then "read" says no.
      read -r pid _ <"/proc/$main/task/$main/children" || [[ -n $pid ]]
      if ss -Hltn --cgroup | grep -F "/$service.service" | grep -vE "127\.0\.0\.1:|\[::1\]:"; then exit 1; fi
      # Check the three values that a child of the server gets. Do not log the environment. As root: a program can
      # hide it from its own user.
      (
        mapfile -d "" -t values < <(sudo cat "/proc/$pid/environ")
        unset PATH XDG_RUNTIME_DIR DBUS_SESSION_BUS_ADDRESS
        for value in "${values[@]}"; do
          case $value in PATH=*|XDG_RUNTIME_DIR=*|DBUS_SESSION_BUS_ADDRESS=*) export "$value" ;; esac
        done
        test "$XDG_RUNTIME_DIR" = /run/user/1000
        for program in claude codex git; do type -P "$program" >/dev/null; done
        systemctl --user is-active default.target
      )
    done
    tailscale status --json | jq -e ".BackendState == \"NeedsLogin\" and (.AuthURL | startswith(\"https://login.tailscale.com/\"))"
    tailscale debug prefs | jq -e ".OperatorUser == \"agent\""
    agos-check'
}

# GOAT 2 can listen on the address that Tailscale gives. This is such an address without a tailnet behind it.
goat_on_the_tailnet() {
  in_vm 'set -e
    address=100.$((64 + RANDOM % 64)).$((RANDOM % 256)).$((1 + RANDOM % 254))
    listens() { ss -Hltn "sport = :47021" | grep -F "$address:47021"; }
    sudo ip link add tailscale0 type dummy 2>/dev/null || true
    sudo ip addr add "$address/32" dev tailscale0
    sudo ip link set tailscale0 up
    sudo systemctl restart goat2
    for _ in {1..60}; do [[ $(</var/lib/goat2/agos-state) != running ]] || break; sleep 1; done
    sleep 8
    if listens; then echo "a new installation listens on the tailnet"; exit 1; fi
    # It does when somebody asks for it, so this test would see it.
    goat2 settings set directMode tailnet
    for _ in {1..20}; do ! listens || break; sleep 0.5; done
    listens
    goat2 settings set directMode off
    sleep 4
    if listens; then exit 1; fi
    sudo ip addr del "$address/32" dev tailscale0'
}

# Use a synthetic key in the disposable guest. Never expose a key or a login URL in test output.
refused_key() {
  in_vm 'sudo bash -es' <<'GUEST'
key=/var/lib/tailscale/authkey
test ! -e "$key"
umask 077
probe=$(mktemp /run/key.XXXXXXXX)
printf 'tskey-auth-%s\n' "$(cat /proc/sys/kernel/random/uuid)" >"$probe"
trap 'rm -f "$probe"' EXIT
systemctl stop tailscale
install -m 600 "$probe" "$key"
systemctl set-property --runtime tailscale.service IPAddressDeny=any
systemctl start tailscale
for _ in {1..80}; do
  journalctl -b -u tailscale -o cat | grep -q 'could not check the key' && break
  sleep 1
done
journalctl -b -u tailscale -o cat | grep -q 'could not check the key'
cmp "$probe" "$key"
systemctl set-property --runtime tailscale.service IPAddressDeny=
systemctl restart tailscale
for _ in {1..60}; do
  [[ -e /run/tailscale/agos-key-refused ]] && break
  sleep 1
done
test ! -e "$key"
test -e /run/tailscale/agos-key-refused
if journalctl -b -u tailscale -o cat | grep -Fq -f "$probe"; then exit 1; fi
GUEST
  local status=$?
  ((status == 0)) || return "$status"
  in_vm 'set -e
    hello=$(agos hello)
    grep -F "Tailscale refused" <<<"$hello"
    if grep -Fq "https://login.tailscale.com/" <<<"$hello"; then exit 1; fi
    script --quiet --return --command "agos hello" /dev/null | grep -Fq "Sign in to Tailscale at https://login.tailscale.com/"'
}

disk_tests() (
  local vm=$1 key=$2 tools=$4 boot_test=$5 next_base=${6:-} release_key=${7:-} extra_qemu image work version packing=
  timed "download and build"
  version=$(<version.txt)
  # From a test that somebody stopped. No other test runs now: dev/vm has a lock for that.
  rm -rf "$PWD"/.agos/disk.*
  work=$(mktemp -d "$PWD/.agos/disk.XXXXXXXX")
  image=$work/target.raw
  trap 'halt; [[ -z $packing ]] || kill "$packing" 2>/dev/null || true; rm -rf "$work"' EXIT
  # The next release gets ready while the first machine starts. This computer only waits then.
  if [[ $part != access ]]; then
    pack "$release_key/secret" "base-$mode=$next_base" >"$work/packed" 2>&1 &
    packing=$!
  fi
  truncate -s 24G "$image"
  if [[ $EUID == 0 ]]; then chown -R 1000 "$work"; fi
  extra_qemu="-drive file=$image,format=raw,if=none,id=target -device virtio-blk-pci,drive=target,serial=agos-target"
  up "$vm" "$key"
  # The installed disk boots its own kernel. It has only QEMU's pid file, so login uses first_port.
  local first_port=$port
  know "$tools"
  ssh-keygen -q -t ed25519 -C install-test -N '' -f "$work/test"
  jq -n --slurpfile groups installer/bundle.json --arg full "${AGOS_SERVERS:-}" --rawfile key "$work/test.pub" '{name:"desk", version:1, disk:"/dev/disk/by-id/virtio-agos-target",
    timezone:"Asia/Ho_Chi_Minh", ssh_keys:[$key|rtrimstr("\n")], bundle:(if $full == "1" then [$groups[0][].items[] | select(.default).id] else ["ssh","git"] end)}' >"$work/answers"
  python3 installer/config.py "$work/answers" "$mode" "$work/target"
  tar -C "$work" -c target | in_vm 'tar -xm'
  if ! fill_disk; then echo "FAIL -     install $mode"; exit 1; fi
  timed "install $mode"
  halt
  install -m 600 "$work/test" "$state/key"
  cp -L "$boot_test/variables" "$state/vars"
  if [[ $EUID == 0 ]]; then chown 1000 "$state/vars"; fi
  chmod u+w "$state/vars"
  if ! boot_disk "$mode"; then echo "FAIL -     boot $mode"; exit 1; fi
  if [[ ${AGOS_SERVERS:-} == 1 ]]; then
    expect - "a download says how far it is, and goes on after a restart" downloads_go_on
    expect - "the downloaded servers answer" servers_answer
    expect - "GOAT 2 listens on the tailnet only when its owner wants it" goat_on_the_tailnet
  fi
  expect - "the $mode installation has its config and takes an edit" installed
  if [[ $part != update ]]; then expect - "the way back to the installer needs no tool of the config" way_back_has_its_programs; fi
  if [[ $part != access ]]; then
    version=$next
    expect - "a new release brings its $mode base, and the config stays" updates "$mode" "$next_base" "$release_key/public" "$packing"
    packing=
    expect - "an agOS that has not confirmed itself keeps its base" keeps_way_back
  fi
  if [[ $part != update ]]; then
    expect - "auto_update turns the timer on and off" updates_alone
    expect - "another computer in the tailnet gets past the firewall" add_peer
    expect - "change SSH keys and access without a new base" rotate_key
  fi
  halt
  if ! boot_disk "$mode"; then echo "FAIL -     restart $mode"; exit 1; fi
  expect - "the $mode installation keeps an edit across a restart" in_vm 'sudo iptables -C agos-ports -p tcp --dport 8181 -j ACCEPT && agos-check &&
    test "$(cat /etc/agos/version)" = '"$version"
  if [[ ${AGOS_SERVERS:-} == 1 ]]; then expect - "keep an offline key and offer login after refusal" refused_key; fi
  halt
  exit "$failed"
)
