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
  downloadScript = ../boxes/ubuntu/download.sh;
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
      bash ${downloadScript} ${debsLock} ${lock.snapshot} "$out"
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

      # Clamp mtimes of files created during this build to the snapshot timestamp
      # for repeatability while preserving package mtimes (so Python .pyc headers match).
      snap=${lock.snapshot}
      snapshot_epoch=$(date -u -d "''${snap:0:4}-''${snap:4:2}-''${snap:6:2} ''${snap:9:2}:''${snap:11:2}:''${snap:13:2}" +%s)
      find /mnt/root -xdev -newermt "@$snapshot_epoch" -exec touch -hcd "@$snapshot_epoch" {} +

      # Pack into a compressed, deterministic EROFS image: keep per-file mtimes and
      # fix only the filesystem build time and UUID.
      mkdir -p "$out"
      mkfs.erofs \
        -zzstd,level=9 \
        -T "$snapshot_epoch" \
        --mkfs-time \
        --preserve-mtime \
        -U 00000000-0000-4000-8000-000000002604 \
        --mount-point=/ \
        "$out/ubuntu.erofs" \
        /mnt/root

      umount /mnt/root
      umount /mnt/repo/pool
    '';
  }
)
