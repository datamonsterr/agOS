# Runs in the initrd. Even a mount with "ro" can write a journal unless told not to.
set -eu
for word in $(cat /proc/cmdline); do
  case $word in
    agos.root=*) uuid=${word#*=} ;;
    agos.fs=*) fs=${word#*=} ;;
    agos.image=*) image=${word#*=} ;;
    agos.state=*) state=${word#*=} ;;
  esac
done
case $fs in
  ext4) options=ro,noload ;;
  xfs) options=ro,norecovery ;;
  *) exit 1 ;;
esac
src=/dev/disk/by-uuid/$uuid
for _ in $(seq 30); do
  [ ! -b "$src" ] || break
  vgchange -ay >/dev/null
  sleep 1
done
mkdir /old
mount -t "$fs" -o "$options" "$src" /old
mkdir -m 700 /sysroot/.agos-remote
cd /sysroot/.agos-remote
cp /old/.agos-remote/store.squashfs /old/.agos-remote/state.tar .
umount /old
printf '%s  store.squashfs\n%s  state.tar\n' "$image" "$state" | sha256sum --check -
