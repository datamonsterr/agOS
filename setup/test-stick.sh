#!/usr/bin/env bash
# "dev/stick write" writes only on a USB stick that this computer does not use, and only after its name was
# typed. lsblk is replaced by a file that says what the device is, and the device is a file too.
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/dev" "$dir/bin" "$dir/.agos"
cp dev/stick "$dir/dev/"
cd "$dir"
head -c 9000960 /dev/urandom >.agos/agos-stick.iso
# Like lsblk: without --tree, the partitions are beside their disk.
cat >bin/lsblk <<'SH'
#!/usr/bin/env bash
cd "$(dirname "$0")/.."
case "$*" in
  *--json*--tree*) if [[ -n ${AGOS_TEST_SEQ:-} && -e asked ]]; then echo 8 >sys/block/sdx/diskseq; fi
    if [[ -e asked && -e later.json ]]; then cat later.json; else cat disk.json; fi; touch asked ;;
  *--json*) jq '{blockdevices: [.blockdevices[0] | del(.children), .children[]?]}' disk.json ;;
  *) [[ -e unmounted ]] || jq -r '.. | .mountpoints? // empty | .[] // ""' disk.json ;;
esac
SH
printf '#!/bin/sh\nexec "$@"\n' >bin/sudo
printf '#!/bin/sh\n[ ! -e "%s/busy" ] && touch "%s/unmounted"\n' "$dir" "$dir" >bin/umount
chmod +x bin/*
export PATH=$dir/bin:$PATH AGOS_SYS=$dir/sys

failed=0
stick='{"path":"/dev/sdx","type":"disk","tran":"usb","rm":true,"hotplug":true,"size":8000000000,"vendor":"Test   ","model":"Stick","label":null,"mountpoints":[null],"children":[{"path":"/dev/sdx1","type":"part","label":"PHOTOS","mountpoints":["/media/me/PHOTOS"]}]}'
try() { # NAME WANTED CHANGE ANSWER: a part of the message, and what jq changes in a good stick
  local out wrote=no
  head -c 12582912 /dev/zero >sdx
  rm -f asked unmounted
  mkdir -p sys/block/sdx && echo 7 >sys/block/sdx/diskseq
  jq "{blockdevices: [$3]}" <<<"$stick" >disk.json
  out=$(dev/stick write sdx 2>&1 <<<"$4") || true
  if cmp -s -n 9000960 sdx .agos/agos-stick.iso; then wrote=yes; fi
  if [[ $out == *"$2"* && $wrote == "$([[ $2 == Ready* ]] && echo yes || echo no)" ]]; then echo "ok: $1"; else
    echo "wrong: $1. Wanted \"$2\", written: $wrote. It says: $out"
    failed=1
  fi
}
try "a USB stick" "Ready" . sdx
try "it says what is on the stick" "PHOTOS" '.type = "disk"' no
try "another name typed" "nothing was written" . sda
try "no answer" "nothing was written" . ""
try "a disk in the computer" "is not a USB stick" '.tran = "sata"' sdx
try "a disk that stays in" "is not a USB stick" '.rm = false | .hotplug = false' sdx
try "a partition" "is not a whole disk" '.type = "part"' sdx
try "this system runs from it" "this computer uses" '.children[0].mountpoints = ["/"]' sdx
try "swap on it" "this computer uses" '.children[0].mountpoints = ["[SWAP]"]' sdx
try "too small" "smaller than 4 GB" '.size = 2000000000' sdx
try "an array on it" "something uses the partitions" '.children[0].children = [{"path":"/dev/md0","type":"raid1","mountpoints":[null]}]' sdx
try "two disks" "is not one disk" '., .' sdx
touch busy
try "a partition that somebody uses" "is in use. Nothing was written" . sdx
rm busy
jq '{blockdevices: [.serial = "2"]}' <<<"$stick" >later.json
try "another stick after the question" "is another stick now" . sdx
# Cheap ones have no serial. The kernel counts each one that comes.
cp disk.json later.json
AGOS_TEST_SEQ=1 try "a twin of the same model" "is another stick now" . sdx
jq '{blockdevices: [.ptuuid = "2"]}' <<<"$stick" >later.json
try "another table of partitions" "is another stick now" '.ptuuid = "1"' sdx
rm later.json
# A stick that loses what it gets.
printf '#!/bin/sh\nfor a; do case $a in of=*) exit 0;; esac; done\nexec %s "$@"\n' "$(command -v dd)" >bin/dd
chmod +x bin/dd
try "a stick that loses data" "other bytes" . sdx
# dev/stick split produces reassemblable chunks with valid SHA256SUMS.
AGOS_SPLIT_SIZE=4M dev/stick split >/dev/null
(
  cd .agos/stick-parts
  cat agos-stick.iso.part-* >agos-stick.iso
  sha256sum -c --quiet SHA256SUMS
  cmp -s agos-stick.iso ../agos-stick.iso
)
echo "ok: split and reassemble"
exit "$failed"
