{
  lib,
  stdenv,
  fetchurl,
  cacert,
  coreutils,
  curl,
  dpkg,
  e2fsprogs,
  erofs-utils,
  gnutar,
  gzip,
  qemu_kvm,
  util-linux,
  vmTools,
  xz,
}:
let
  lock = lib.importJSON ../boxes/ubuntu/lock.json;
  debsLock = ../boxes/ubuntu/debs.lock;
  packagesFile = ../boxes/ubuntu/packages;
  setupScript = ../boxes/ubuntu/setup.sh;

  ubuntuBase = fetchurl {
    url = lock.base.url;
    sha256 = lock.base.sha256;
  };

  nodeTarball = fetchurl {
    url = lock.node.url;
    sha256 = lock.node.sha256;
  };

  # One fixed-output derivation downloads all .deb files in parallel
  # (archive.ubuntu.com first, snapshot.ubuntu.com fallback) and verifies every
  # SHA-256 and file size against debs.lock.
  ubuntuDebs = stdenv.mkDerivation {
    name = "ubuntu-box-debs-${lock.snapshot}";
    nativeBuildInputs = [
      cacert
      coreutils
      curl
    ];
    SSL_CERT_FILE = "${cacert}/etc/ssl/certs/ca-bundle.crt";
    outputHashMode = "recursive";
    outputHashAlgo = "sha256";
    outputHash = lock.debs.outputHash;

    buildCommand = ''
      mkdir -p "$out"
      snap_base="https://snapshot.ubuntu.com/ubuntu/${lock.snapshot}"

      : > curl-archive.cfg
      while read -r sha size path; do
        mkdir -p "$out/$(dirname "$path")"
        printf 'url = "https://archive.ubuntu.com/ubuntu/%s"\noutput = "%s/%s"\n' "$path" "$out" "$path" >> curl-archive.cfg
      done < ${debsLock}

      curl --parallel --parallel-max 16 --fail --location --retry 3 --silent --show-error --config curl-archive.cfg || true

      : > curl-snapshot.cfg
      missing=0
      while read -r sha size path; do
        f="$out/$path"
        if [[ ! -s $f ]] || ! echo "$sha  $f" | sha256sum --check --quiet >/dev/null 2>&1; then
          printf 'url = "%s/%s"\noutput = "%s/%s"\n' "$snap_base" "$path" "$out" "$path" >> curl-snapshot.cfg
          missing=$((missing + 1))
        fi
      done < ${debsLock}

      if ((missing > 0)); then
        echo "Falling back to snapshot.ubuntu.com for $missing .deb file(s)"
        curl --parallel --parallel-max 16 --fail --location --retry 3 --silent --show-error --config curl-snapshot.cfg
      fi

      while read -r sha size path; do
        f="$out/$path"
        actual_size=$(stat -c %s "$f")
        if [[ $actual_size != "$size" ]]; then
          echo "Size mismatch for $path: expected $size, got $actual_size" >&2
          exit 1
        fi
        printf '%s  %s\n' "$sha" "$f"
      done < ${debsLock} | sha256sum --check --quiet
    '';
  };
in
vmTools.runInLinuxVM (
  stdenv.mkDerivation {
    name = "ubuntu-box-image-${lock.snapshot}";
    memSize = 2048;
    allowedReferences = [ ];

    nativeBuildInputs = [
      coreutils
      dpkg
      e2fsprogs
      erofs-utils
      gnutar
      gzip
      util-linux
      xz
    ];

    preVM = ''
      diskImage=$PWD/disk.img
      ${qemu_kvm}/bin/qemu-img create -f qcow2 "$diskImage" 4G
    '';

    buildCommand = ''
      mkfs.ext4 -q /dev/vda
      mkdir -p /mnt/root /mnt/repo/pool
      mount /dev/vda /mnt/root

      # Unpack Ubuntu base preserving numeric ownership and permissions.
      tar --numeric-owner -xpf ${ubuntuBase} -C /mnt/root

      # Expose pinned .debs as a local offline apt repository without copying into tmpfs.
      mount --bind -o ro ${ubuntuDebs}/pool /mnt/repo/pool
      (cd /mnt/repo && dpkg-scanpackages --multiversion pool /dev/null > Packages)

      # Stage setup inputs and bind-mount repo inside the chroot.
      mkdir -p /mnt/root/debs
      mount --bind /mnt/repo /mnt/root/debs
      mount --bind -o ro ${ubuntuDebs}/pool /mnt/root/debs/pool
      cp ${packagesFile} /mnt/root/tmp/agos-packages
      cp ${setupScript} /mnt/root/tmp/agos-setup.sh
      chmod 0755 /mnt/root/tmp/agos-setup.sh

      # Mount minimal pseudo-filesystems for maintainer scripts.
      mount -t proc proc /mnt/root/proc
      mount -t sysfs sysfs /mnt/root/sys
      mount -t devtmpfs devtmpfs /mnt/root/dev
      mkdir -p /mnt/root/dev/pts
      mount -t devpts devpts /mnt/root/dev/pts

      # Unpack Node.js into /usr/local.
      tar --no-same-owner --strip-components=1 -xJf ${nodeTarball} -C /mnt/root/usr/local

      # Run offline package installation and image configuration inside the rootfs.
      chroot /mnt/root /bin/bash /tmp/agos-setup.sh

      # Unmount pseudo-filesystems and local repo before packing.
      umount /mnt/root/dev/pts
      umount /mnt/root/dev
      umount /mnt/root/sys
      umount /mnt/root/proc
      umount /mnt/root/debs/pool
      umount /mnt/root/debs
      rmdir /mnt/root/debs

      # Ensure no staged files remain.
      rm -f /mnt/root/tmp/agos-packages /mnt/root/tmp/agos-setup.sh

      # Pack into a compressed, deterministic EROFS image (fixed timestamp and UUID).
      mkdir -p "$out"
      mkfs.erofs \
        -zzstd,level=9 \
        -T 0 \
        -U 00000000-0000-4000-8000-000000002604 \
        --mount-point=/ \
        "$out/ubuntu.erofs" \
        /mnt/root

      umount /mnt/root
      umount /mnt/repo/pool
    '';
  }
)
