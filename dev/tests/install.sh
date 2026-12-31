# shellcheck shell=bash disable=SC2034,SC2154
# A second disk in the development VM becomes the only disk of a new machine.
builds=(install-tools boot-test)

fill_disk() {
  local mode=$1
  in_vm "sudo env PATH=$tools/bin:\$PATH bash -es -- $mode" <<'GUEST'
disk=/dev/disk/by-id/virtio-agos-target
[[ -b $disk && $(lsblk -ndo SERIAL "$disk") == agos-target ]]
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
mkfs.xfs -L agos-root "$root"
udevadm settle
mount -t xfs "$root" /mnt || { dmesg | tail -30; exit 1; }
mount --mkdir "$boot" /mnt/boot
agos-install-system /mnt /home/agent/target/config
umount /mnt/boot /mnt
GUEST
}

boot_disk() {
  local start=$SECONDS efi=() as=()
  if [[ $1 == uefi ]]; then
    efi=(-drive "if=pflash,format=raw,readonly=on,file=$boot_test/firmware" -drive "if=pflash,format=raw,file=$state/vars")
  fi
  if [[ $EUID == 0 ]]; then
    as=(setpriv --reuid=1000 --regid="$(stat -c %g /dev/kvm)" --clear-groups env HOME="$state")
  fi
  setsid "${as[@]}" "$boot_test/qemu" -enable-kvm -cpu host -smp 2 -m 3072 -machine q35 -display none \
    -serial "file:$state/serial" -pidfile "$state/pid" "${efi[@]}" \
    -drive "file=$image,format=raw,if=virtio" -nic "user,model=virtio,hostfwd=tcp:127.0.0.1:$port-:22" \
    8>&- </dev/null >"$state/qemu.log" 2>&1 &
  while ((SECONDS - start < 100)); do
    in_vm true 2>/dev/null && { timed "boot from $1 disk"; return; }
    running || ((SECONDS - start < 5)) || break
    sleep 1
  done
  tail -n 30 "$state/qemu.log" "$state/serial"
  return 1
}

installed() {
  in_vm 'set -e
    test "$(hostname)" = desk
    agos hello | grep -F "on desk"
    git --version
    git-lfs --version
    test "$(date +%Z)" = +07
    test "$(stat -c %a:%u:%g /etc/ssh/authorized_keys.d/agent)" = 444:0:0
    test -w ~/agos/config/machines.blood
    test "$(sudo -n id -u)" = 0
    test -z "$(find ~/agos ! -user agent -print -quit)"
    systemctl is-active systemd-timesyncd iwd
    test -e /dev/disk/by-label/agos-root
    systemctl --user is-active default.target
    agos-check
    agos apply ~/agos/config | grep "live already"
    sed -i "s/open_ports: \[\]/open_ports: [8181]/" ~/agos/config/machines.blood
    agos apply ~/agos/config
    sudo iptables -C agos-ports -p tcp --dport 8181 -j ACCEPT'
}

# An established session survives closing the port. Verify both firewall families before reopening.
rotate_key() {
  ssh-keygen -q -t ed25519 -N '' -f "$work/other" || return
  in_vm 'set -e
    read -r key
    cd ~/agos/config
    before=$(readlink /run/current-system/base)
    sed -i "s/ssh: true/ssh: false/" machines.blood
    agos apply
    test ! -s /etc/ssh/authorized_keys.d/agent
    for fw in iptables ip6tables; do
      if sudo "$fw" -C agos-ports -p tcp --dport 22 -j ACCEPT; then exit 1; fi
    done
    agos-check
    sed -i "s/ssh: false/ssh: true/;s|ssh_keys: .*|ssh_keys: [\"$key\"]|" machines.blood
    agos apply
    test "$(readlink /run/current-system/base)" = "$before"' <"$work/other.pub" || return
  if in_vm true; then echo "the old key still works"; return 1; fi
  install -m 600 "$work/other" "$state/key" && in_vm true
}

# Optional live run, since the publishers distribute these only to the end machine.
servers_answer() {
  in_vm 'set -e
    for _ in {1..150}; do
      if goat2-host status --json 2>/dev/null | jq -e ".running" >/dev/null &&
         curl -fsS --max-time 2 http://127.0.0.1:3773/ >/dev/null 2>&1 &&
         orca-ide status --json >/dev/null 2>&1 &&
         ss -Hln "sport = :6768" | grep -q "127.0.0.1:6768"; then
        echo "--    GOAT 2, T3 Code and Orca answered"
        break
      fi
      sleep 4
    done
    goat2-host status --json | jq -e ".running"
    curl -fsS --max-time 5 http://127.0.0.1:3773/ >/dev/null
    orca-ide status --json >/dev/null
    for port in 3773 6768; do ss -Hltn "sport = :$port" | grep "127.0.0.1:$port"; done
    for service in goat2 t3code orca; do
      pid=$(systemctl show -P MainPID "$service")
      test "$pid" -gt 1
      grep -zq "^XDG_RUNTIME_DIR=/run/user/1000$" "/proc/$pid/environ"
      grep -zq "^PATH=.*/run/current-system/tools/bin" "/proc/$pid/environ"
    done
    tailscale status --json | jq -e ".BackendState == \"NeedsLogin\""
    tailscale debug prefs | jq -e ".OperatorUser == \"agent\""
    agos-check'
}

disk_tests() (
  local vm=$1 key=$2 tools=$4 boot_test=$5 mode extra_qemu image work
  timed "download and build"
  work=$(mktemp -d "$PWD/.agos/disk.XXXXXXXX")
  image=$work/target.raw
  trap 'halt; rm -rf "$work"' EXIT
  case ${AGOS_FIRMWARE:-} in bios|uefi|"") ;; *) echo "Unknown firmware"; exit 2 ;; esac
  for mode in bios uefi; do
    [[ -z ${AGOS_FIRMWARE:-} || $mode == "$AGOS_FIRMWARE" ]] || continue
    truncate -s 16G "$image"
    if [[ $EUID == 0 ]]; then chown -R 1000 "$work"; fi
    extra_qemu="-drive file=$image,format=raw,if=none,id=target -device virtio-blk-pci,drive=target,serial=agos-target"
    up "$vm" "$key"
    know "$tools"
    ssh-keygen -q -t ed25519 -N '' -f "$work/test"
    jq -n --slurpfile groups installer/bundle.json --arg full "${AGOS_SERVERS:-}" --rawfile key "$work/test.pub" '{name:"desk", version:1, disk:"/dev/disk/by-id/virtio-agos-target",
      timezone:"Asia/Ho_Chi_Minh", ssh_keys:[$key|rtrimstr("\n")], bundle:(if $full == "1" then [$groups[0][].items[] | select(.default).id] else ["ssh","git"] end)}' >"$work/answers"
    python3 installer/config.py "$work/answers" "$mode" "$work/target"
    tar -C "$work" -c target | in_vm 'tar -xm'
    if ! fill_disk "$mode"; then echo "FAIL -     install $mode"; exit 1; fi
    timed "install $mode"
    halt
    install -m 600 "$work/test" "$state/key"
    cp -L "$boot_test/variables" "$state/vars"
    if [[ $EUID == 0 ]]; then chown 1000 "$state/vars"; fi
    chmod u+w "$state/vars"
    if ! boot_disk "$mode"; then echo "FAIL -     boot $mode"; exit 1; fi
    if [[ ${AGOS_SERVERS:-} == 1 ]]; then expect - "the downloaded servers answer" servers_answer; fi
    expect - "the $mode installation has its config and takes an edit" installed
    expect - "change SSH keys and access without a new base" rotate_key
    halt
    if ! boot_disk "$mode"; then echo "FAIL -     restart $mode"; exit 1; fi
    expect - "the $mode installation keeps an edit across a restart" in_vm 'sudo iptables -C agos-ports -p tcp --dport 8181 -j ACCEPT && agos-check'
    halt
    rm "$image" "$work/test" "$work/test.pub" "$work/other" "$work/other.pub"
  done
  exit "$failed"
)
