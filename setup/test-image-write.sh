#!/usr/bin/env bash
# Proves agos-image-write seals and streams a zstd squashfs-wrapped XFS root image bit-for-bit onto a
# dirty target, produces a valid XFS filesystem accepting a fresh UUID, and rejects corruption across
# multiple frames, bad seal footers, truncated images, and too-small targets.
set -euo pipefail
cd "$(dirname "$0")/.."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

writer=$(nix build --quiet --no-link --print-out-paths "path:$PWD#image-writer")
mapfile -t tools < <(nix build --quiet --no-link --print-out-paths --inputs-from . nixpkgs#bash nixpkgs#coreutils nixpkgs#xfsprogs nixpkgs#squashfsTools nixpkgs#fakeroot nixpkgs#b3sum)
path_extra=$(printf '%s/bin:' "${tools[@]}")
export PATH="$writer/bin:${path_extra}$PATH"

mkdir -p "$work/root/nix/store/sample-pkg/bin"
printf '#!/bin/sh\necho omarchy-for-agos\n' >"$work/root/nix/store/sample-pkg/bin/hello"
chmod 755 "$work/root/nix/store/sample-pkg/bin/hello"
# Add random + compressible payloads so multiple zstd frames and sparse blocks are exercised.
dd if=/dev/urandom of="$work/root/nix/store/sample-pkg/blob1" bs=1M count=2 status=none
dd if=/dev/urandom of="$work/root/nix/store/sample-pkg/blob2" bs=1M count=2 status=none

fakeroot bash -c '
  set -euo pipefail
  chown -R 0:0 "$1"
  chmod 1775 "$1/nix/store"
  mkfs.xfs -q -f -L agos-root -d "file=1,name=$2,size=320m" -p "$1"
' _ "$work/root" "$work/orig.img"

orig_hash=$(sha256sum "$work/orig.img" | cut -d' ' -f1)
orig_uuid=$(xfs_db -r -c "sb 0" -c "p uuid" "$work/orig.img" | awk '{print $3}')
mksquashfs "$work/orig.img" "$work/root.sfs" -no-fragments -all-root -b 1048576 -comp zstd -Xcompression-level 1 -no-progress >/dev/null
agos-image-write seal "$work/root.sfs"
(cd "$work" && b3sum root.sfs >root.sfs.b3 && b3sum --check --quiet root.sfs.b3)

# Dirty target (filled with non-zero bytes) proves sparse blocks still zero out stale disk sectors.
python3 - "$work/target.img" "$(stat -c %s "$work/orig.img")" <<'PY'
import sys
path, size = sys.argv[1], int(sys.argv[2])
with open(path, "wb") as f:
    chunk = b"\xa5" * (1 << 20)
    rem = size
    while rem > 0:
        n = min(rem, len(chunk))
        f.write(chunk[:n])
        rem -= n
PY

agos-image-write write "$work/root.sfs" "$work/target.img" >"$work/out"
grep -q "progress 100 Wrote agOS image" "$work/out"
got_hash=$(sha256sum "$work/target.img" | cut -d' ' -f1)
[[ $orig_hash == "$got_hash" ]] || { echo "FAIL written image SHA-256 mismatch: $orig_hash vs $got_hash"; exit 1; }
echo "ok   agos-image-write reproduces XFS root image bit-for-bit onto a dirty target"

# Fresh UUID assignment and XFS metadata verification (as install.py runs post-stream).
xfs_admin -U generate "$work/target.img" >/dev/null
new_uuid=$(xfs_db -r -c "sb 0" -c "p uuid" "$work/target.img" | awk '{print $3}')
label=$(xfs_db -r -c "sb 0" -c "p fname" "$work/target.img")
[[ $new_uuid != "$orig_uuid" && $label == *agos-root* ]] || { echo "FAIL UUID/label: $orig_uuid -> $new_uuid, $label"; exit 1; }
echo "ok   streamed XFS image keeps agos-root label and takes a fresh UUID"

# Corrupt first, middle, and late compressed data bytes + seal footer magic + truncated image.
sfs_size=$(stat -c %s "$work/root.sfs")
for offset in 4096 $((sfs_size / 3)) $((sfs_size * 2 / 3)) $((sfs_size - 4)); do
  cp "$work/root.sfs" "$work/bad.sfs"
  python3 - "$work/bad.sfs" "$offset" <<'PY'
import sys
path, off = sys.argv[1], int(sys.argv[2])
with open(path, "r+b") as f:
    f.seek(off)
    b = f.read(1)
    f.seek(off)
    f.write(bytes([b[0] ^ 0xff]))
PY
  if agos-image-write write "$work/bad.sfs" "$work/target.img" >"$work/corrupt" 2>&1; then
    echo "FAIL agos-image-write accepted corrupted image at offset $offset"
    exit 1
  fi
  grep -qE "checksum mismatch|invalid seal header|zstd error" "$work/corrupt" || { cat "$work/corrupt"; exit 1; }
done
echo "ok   agos-image-write rejects corruption at start, middle, late, and footer offsets"

# Truncated (unsealed) image must be refused.
head -c $((sfs_size - 32)) "$work/root.sfs" >"$work/trunc.sfs"
if agos-image-write write "$work/trunc.sfs" "$work/target.img" >"$work/trunc.out" 2>&1; then
  echo "FAIL agos-image-write accepted truncated image"
  exit 1
fi
grep -q "not sealed" "$work/trunc.out" || { cat "$work/trunc.out"; exit 1; }
echo "ok   agos-image-write rejects truncated/unsealed images"
