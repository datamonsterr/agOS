# Pre-built, sealed XFS root filesystem image (Omarchy-style offline fast install).
# Built purely in the Nix sandbox (no root, no mount) with fakeroot + mkfs.xfs -p, containing the
# full union closure of base-uefi, base-bios, and all default open-source tools/agents with a
# pre-populated Nix SQLite DB. At install time agos-image-write streams it in parallel onto the
# target partition, xfs_admin generates a fresh UUID, and xfs_growfs expands it to fill the disk.
{
  pkgs,
  closure,
  imageWriter,
  roots,
}:
let
  rootClosure = closure "agos-root-closure" roots;
in
pkgs.runCommand "agos-root-image"
  {
    nativeBuildInputs = with pkgs; [
      b3sum
      coreutils
      fakeroot
      findutils
      nix
      squashfs-tools
      xfsprogs
      imageWriter
    ];
    __structuredAttrs = true;
    unsafeDiscardReferences.out = true;
  }
  ''
    set -euo pipefail
    mkdir -p "$out"
    work=$(mktemp -d)
    root=$work/root
    mkdir -p "$root/nix/store" "$root/nix/var/nix/db" "$root/nix/var/nix/profiles" "$root/nix/var/nix/gcroots"

    # Populate /nix/store with every path in the closure (excluding forbidden maker downloads).
    while IFS= read -r path; do
      [[ -n $path ]] || continue
      cp -a --reflink=auto "$path" "$root/nix/store/"
    done <"${rootClosure}/store-paths"

    # Pre-register the Nix SQLite DB so the target needs zero nix-store --load-db or nix copy at install time.
    nix-store --store "$root" --load-db <"${rootClosure}/registration"

    # Size the XFS filesystem tightly (unused space is zero and compresses to 0-byte sparse squashfs blocks).
    data_bytes=$(du -sB1 "$root" | cut -f1)
    inodes=$(find "$root" | wc -l)
    raw=$((data_bytes + inodes * 2048 + 256 * 1024 * 1024))
    size_mb=$(((raw + raw / 5 + 67108863) / 67108864 * 64))
    ((size_mb >= 512)) || size_mb=512

    # Build the XFS image with root:root (0:0) ownership inside the unprivileged sandbox.
    fakeroot bash -c '
      set -euo pipefail
      chown -R 0:0 "$1"
      chmod 1775 "$1/nix/store"
      mkfs.xfs -q -f -L agos-root -d "file=1,name=$2,size=''${3}m" -p "$1"
    ' _ "$root" "$work/agos-root.img" "$size_mb"

    # Wrap in single-file zstd squashfs (no fragments so agos-image-write can parallel-decode every 1 MiB frame).
    SOURCE_DATE_EPOCH=0 mksquashfs "$work/agos-root.img" "$out/agos-root.sfs" \
      -no-fragments -all-root -b 1048576 -comp zstd -Xcompression-level 19 -processors "$NIX_BUILD_CORES" -no-progress
    agos-image-write seal "$out/agos-root.sfs"
    (cd "$out" && b3sum agos-root.sfs >agos-root.sfs.b3)
    cp "${rootClosure}/store-paths" "$out/agos-root.paths"
  ''
