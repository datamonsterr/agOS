# shellcheck shell=bash
# On the old Linux, as root, with mounts that nobody else sees: gets the programs of the config now, while the
# machine still does its work. It runs the installer's own program, in a folder that looks like the installer.
#   bash -s -- TOPLEVEL <early.sh       Exit code 3: this Linux cannot do it, so the installer gets them later
set -euo pipefail
export PATH=$PATH:/usr/sbin:/sbin LC_ALL=C
work=/.agos-remote
early=$work/early root=$work/early/root
make_folder() {
  set -e
  mkdir -p "$early"/{image,new,overlay} "$root"/{nix/store,nix/var,.agos-remote,proc,dev/pts,run,tmp,etc,bin,lib64,home/agent}
  chmod 1777 "$root/tmp"
  chown -R 1000:100 "$root/home/agent"
  mount -t squashfs -o loop,ro "$work/store.squashfs" "$early/image"
  mount -t overlay -o "lowerdir=$early/image,upperdir=$early/new,workdir=$early/overlay" agos "$root/nix/store"
  mount -t proc -o ro proc "$root/proc"
  # Not all of /dev: what cleans up behind us must never reach it.
  local name
  for name in null zero full random urandom; do
    touch "$root/dev/$name"
    mount --bind "/dev/$name" "$root/dev/$name"
  done
  mount -t devpts -o newinstance,ptmxmode=0666 devpts "$root/dev/pts"
  ln -s pts/ptmx "$root/dev/ptmx"
  ln -s "$1" "$root/run/current-system"
  ln -s "$1/sw/bin/bash" "$root/bin/sh"
  ln -s /etc/agos-loader "$root/lib64/ld-linux-x86-64.so.2"
  chroot "$root" "$1/sw/bin/bash" -c 'PATH=$0/sw/bin; ln -s "$0"/etc/* /etc/; rm -f /etc/{passwd,group,nsswitch.conf,resolv.conf}' "$1"
  cat /etc/resolv.conf >"$root/etc/resolv.conf"
  echo "hosts: files dns" >"$root/etc/nsswitch.conf"
  printf '%s\n' root:x:0:0::/root:/bin/sh agent:x:1000:100::/home/agent:/bin/sh >"$root/etc/passwd"
  printf '%s\n' root:x:0: users:x:100: >"$root/etc/group"
  tar -xf "$work/state.tar" -C "$root/.agos-remote"
}
inside() {
  chroot "$root" "$1/sw/bin/env" -i HOME=/root "PATH=$1/sw/bin" SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt \
    NIX_CONFIG=$'sandbox = false\nbuild-users-group =' "${@:2}" </dev/null
}
main() {
  rm -rf --one-file-system "$early" "$work"/early.*
  # In a shell of its own, because "set -e" does not work left of "||".
  bash -c "set -euo pipefail; work=$work early=$early root=$root; $(declare -f make_folder); make_folder $1" ||
    { rm -rf --one-file-system "$early"; exit 3; }
  inside "$1" sh -c 'exec nix-store --load-db </nix/store/nix-path-registration' || exit 3
  inside "$1" python3 -B /.agos-remote/program/live.py early
  mv "$root/.agos-remote"/early.{nar,tar} "$work/"
  (cd "$work" && sha256sum early.nar early.tar >early.new && mv early.new early.sha256)
}
main "$1"
