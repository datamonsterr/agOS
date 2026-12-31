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
printf '#!/bin/sh\n[ "$1" = --json ] && cat "%s/disk.json" || true\n' "$dir" >bin/lsblk
printf '#!/bin/sh\nexec "$@"\n' >bin/sudo
printf '#!/bin/sh\necho umount >>"%s/umounts"\n' "$dir" >bin/umount
chmod +x bin/*
export PATH=$dir/bin:$PATH

failed=0
stick='{"path":"/dev/sdx","type":"disk","tran":"usb","rm":true,"hotplug":true,"size":8000000000,"vendor":"Test   ","model":"Stick","label":null,"mountpoints":[null],"children":[{"path":"/dev/sdx1","type":"part","label":"PHOTOS","mountpoints":["/media/me/PHOTOS"]}]}'
try() { # NAME WANTED CHANGE ANSWER: a part of the message, and what jq changes in a good stick
  local out wrote=no
  head -c 12582912 /dev/zero >sdx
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
# A stick that loses what it gets.
printf '#!/bin/sh\nfor a; do case $a in of=*) exit 0;; esac; done\nexec %s "$@"\n' "$(command -v dd)" >bin/dd
chmod +x bin/dd
try "a stick that loses data" "other bytes" . sdx
exit "$failed"
