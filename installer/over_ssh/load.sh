# shellcheck shell=dash
# In the initrd: copies the installer from the disk into memory. The disk is only read, and is free after it.
# Any failure restarts at once. The boot loader has forgotten this entry by then, so the old Linux starts.
set -eu
say() { echo "<3>agOS installer: $*" >/dev/kmsg; }
trap 'say "failed, restarting"; sleep 2; echo b >/proc/sysrq-trigger' EXIT
options=ro
read -r line </proc/cmdline
for word in $line; do
  case $word in
    agos.root=*) uuid=${word#*=} ;;
    agos.fs=*) fs=${word#*=} ;;
    agos.image=*) image=${word#*=} ;;
    agos.state=*) state=${word#*=} ;;
    agos.recovery) recovery=1 ;;
  esac
done
# "ro" alone still writes the journal back. Only our own disk may need that.
if [ -z "${recovery:-}" ]; then
  case $fs in
    ext4) options=ro,noload ;;
    xfs) options=ro,norecovery ;;
  esac
fi
disk=/dev/disk/by-uuid/$uuid
tries=0
until [ -b "$disk" ]; do
  tries=$((tries + 1))
  [ "$tries" -le 60 ]
  vgchange -ay >/dev/null 2>&1 || true
  sleep 1
done
mkdir -p /old
mount -t "$fs" -o "$options" "$disk" /old
mkdir -m 700 /sysroot/.agos-remote
cd /sysroot/.agos-remote
say "copying into memory"
cp /old/.agos-remote/store.squashfs /old/.agos-remote/state.tar .
if [ -e /old/.agos-remote/early.sha256 ]; then
  cp /old/.agos-remote/early.* .
fi
# A disk with a half install has them nowhere else.
[ ! -d /old/.agos-remote/identity ] || cp -a /old/.agos-remote/identity adopted
# The DHCP server knows the machine by this.
mkdir -p /sysroot/etc
[ ! -s /old/etc/machine-id ] || cp /old/etc/machine-id /sysroot/etc/machine-id
umount /old
vgchange -an >/dev/null 2>&1 || true
say "checking"
printf '%s  store.squashfs\n%s  state.tar\n' "$image" "$state" | sha256sum -c - >/dev/null
# What the old Linux has downloaded already. Without it, the installer downloads it.
if [ -e early.sha256 ]; then
  sha256sum -c early.sha256 >/dev/null 2>&1 || rm -f early.*
fi
trap - EXIT
say "in memory"
