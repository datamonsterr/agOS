# shellcheck shell=bash
# On the old Linux, as root: the next start, and only that one, is the installer. The disk keeps everything.
#   bash -s -- IMAGE_SHA STATE_SHA KERNEL_SHA INITRD_SHA ROOT_UUID ROOT_FS OPTIONS <start.sh
set -euo pipefail
export PATH=$PATH:/usr/sbin:/sbin LC_ALL=C
die() { echo "$*" >&2; exit 1; }
printf '%s  %s\n' "$1" /.agos-remote/store.squashfs "$2" /.agos-remote/state.tar "$3" /boot/agos-remote/kernel \
  "$4" /boot/agos-remote/initrd | sha256sum --check --quiet || die "a file of the installer arrived broken"
[[ $(findmnt -no UUID /) == "$5" ]] || die "this is not the machine of the plan"
cfg=/boot/grub/custom.cfg
[[ ! -e $cfg || $(head -n 1 "$cfg") == "# agOS" ]] || die "$cfg has entries that are not ours"
where=$(grub-mkrelpath /boot/agos-remote)
cat >"$cfg" <<GRUB
# agOS
menuentry "agOS installer" --id agos-remote {
  search --no-floppy --set=root --fs-uuid $(findmnt -no UUID -T /boot)
  linux $where/kernel $7 agos.root=$5 agos.fs=$6 agos.image=$1 agos.state=$2
  initrd $where/initrd
}
GRUB
grub-script-check "$cfg"
grub-reboot agos-remote
grub-editenv /boot/grub/grubenv list | grep -qx 'next_entry=agos-remote' || die "GRUB did not take the one-shot entry"
sync
systemd-run --quiet --on-active=2 systemctl reboot
