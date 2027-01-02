# ROOT is a mounted, newly formatted target. The caller owns partitioning and mounts.
#   agos-install-system --check CONFIG_FOLDER    says all that is wrong with the config, and touches no disk
#   agos-install-system ROOT CONFIG_FOLDER       installs it. Can run again on the same ROOT
#   agos-install-system --menu ROOT              its boot menu, after an install with AGOS_BOOT=later
#   agos-install-system --start ROOT             after that menu: with BIOS, the disk starts it only from here on.
#                                                Until then, it starts what the caller has put there
die() { echo "agos-install-system: $*" >&2; exit 1; }
[[ $# == 2 ]] || die "usage: agos-install-system ROOT|--check CONFIG_FOLDER"
boot_menu() { nixos-install --root "$1" --system "$2" --no-root-password --no-channel-copy >&2; } # ROOT SYSTEM
# The generic base writes the menu (nodev). Only the installer knows which disk holds it.
start_from() { grub-install --target=i386-pc --recheck --boot-directory="$1/boot" "$2" >&2; } # ROOT BIOS_DISK
if [[ $1 == --menu || $1 == --start ]]; then
  root=$(realpath -e "$2") profiles=nix/var/nix/profiles
  if [[ $1 == --menu ]]; then
    boot_menu "$root" "$(readlink -e "$root/$profiles/system" || readlink "$root/$profiles/$(readlink "$root/$profiles/system")")"
  elif [[ $(findmnt -nro FSTYPE --mountpoint "$root/boot") != vfat ]]; then
    start_from "$root" "$(lsblk -ndpo PKNAME "$(findmnt -nro SOURCE --mountpoint "$root")")"
  fi
  sync -f "$root/boot"
  exit
fi
folder=$(realpath -e "$2")

echo "step config"
fleet=$(agos-evaluate --with-source "$folder")
name=$(jq -er '.machines | if length == 1 then .[0].name else error("expected one machine") end' <<<"$fleet")
if jq -e '.machines[0].boot == "Uefi"' <<<"$fleet" >/dev/null; then
  base=$UEFI label=AGOS-BOOT chosen=
else
  base=$BIOS label=agos-boot chosen=$(jq -er '.machines[0].boot.Bios.disk' <<<"$fleet")
fi
# Refuses what this base cannot have, such as an unknown package or time zone.
packages=$("$base/agos/compose" "$base" "$name" <<<"$fleet")
[[ -z $chosen || -b $chosen ]] || die "there is no disk $chosen"
[[ $1 != --check ]] || exit 0

[[ $EUID == 0 ]] || die "run as root"
root=$(realpath -e "$1")
[[ $root != / && $root != *[[:space:]]* ]] || die "use a separate mount point without spaces"
partition() {
  local part
  part=$(findmnt -nro SOURCE --mountpoint "$1") || die "$1 is not mounted"
  [[ $(lsblk -ndo TYPE "$part") == part && $(lsblk -ndo LABEL "$part") == "$2" ]] ||
    die "$1 must be a partition labelled $2"
  lsblk -ndpo PKNAME "$part"
}

disk=$(partition "$root" agos-root)
boot=$(partition "$root/boot" "$label")
[[ -b $disk && $disk == "$boot" ]] || die "root and boot must be on the same disk"
[[ -z $chosen || $chosen -ef $disk ]] || die "the selected BIOS disk does not match the mounts"
work=$(mktemp -d "$root/.install.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR=$work

echo "step base"
echo "progress 10 Copying agOS"
# On a pre-built root image (Omarchy-style stick), base and default packages are already in $root's
# store and registered in $root/nix/var/nix/db/db.sqlite. Check once in a batch to skip all copies.
declare -A on_root=()
if [[ -f $root/nix/var/nix/db/db.sqlite ]]; then
  mapfile -t all_wanted < <(printf '%s\n' "$base"; printf '%s\n' "$packages" | grep . || true)
  declare -A missing_root=()
  while IFS= read -r inv; do
    [[ -n $inv ]] || continue
    missing_root["$inv"]=1
  done < <(nix-store --store "$root" --check-validity --print-invalid "${all_wanted[@]}" 2>/dev/null || printf '%s\n' "${all_wanted[@]}")
  for p in "${all_wanted[@]}"; do
    [[ -z ${missing_root[$p]:-} && -e $root$p ]] && on_root["$p"]=1
  done
fi
if [[ -z ${on_root[$base]:-} ]]; then
  nix copy --quiet --no-check-sigs --to "$root" "$base"
fi
echo "step packages"
echo "progress 45 Installing tools"
declare -p on_root >/dev/null 2>&1 || declare -A on_root=()
# Downloads from the maker, such as Claude Code, use the fixed hash in the base's recipe.
mapfile -t paths <<<"$packages"
local_copies=() copies=() recipes=()
for path in "${paths[@]}"; do
  [[ -n $path ]] || continue
  [[ -z ${on_root[$path]:-} ]] || continue
  if recipe=$(readlink -e "$base/agos/downloads/${path##*/}"); then
    recipes+=("$recipe")
  elif [[ -e $path ]]; then
    local_copies+=("$path")
  else
    copies+=("$path")
  fi
done
# Paths already on the stick copy directly without any network lookup.
if ((${#local_copies[@]} > 0)); then
  nix copy --quiet --no-check-sigs --to "$root" "${local_copies[@]}"
fi
# As in nixos-install, the live store is a trusted source for paths it already has.
realise() { [[ $# == 0 ]] || nix-store --store "$root" --extra-substituters 'auto?trusted=1' --realise "$@" >/dev/null; }
# Not in one process: Nix runs a recipe in a fork of itself. What another thread has locked at that moment, for
# example to copy from the cache, stays locked in the fork, and it waits forever, with the disk erased.
realise "${copies[@]}"
realise "${recipes[@]}"

echo "step system"
echo "progress 80 Making the system"
# compose reads the package trees, so run it where the packages are.
system=$(chroot "$root" "$base/agos/compose" "$base" "$name" "/${work##*/}/system" <<<"$fleet")
nix-store --store "$root" --import <"$work/system" >/dev/null
echo "step boot"
echo "progress 90 Installing the boot loader"
if [[ ${AGOS_BOOT:-} == later ]]; then
  nixos-install --root "$root" --system "$system" --no-root-password --no-channel-copy --no-bootloader >&2
  # Makes the users and their home folders.
  nixos-enter --root "$root" -- true >&2
else
  boot_menu "$root" "$system"
  if [[ $base == "$BIOS" ]]; then start_from "$root" "$disk"; fi
fi

echo "step home"
home=$root/home/agent/agos
install -d "$home/config" "$home/schema"
install -m 644 "$folder/../workspace.blood" "$home/"
install -m 644 "$folder"/*.blood "$home/config/"
install -m 644 "$folder"/../schema/*.blood "$home/schema/"
chown -R --reference="$root/home/agent" "$home"
sync -f "$root"
sync -f "$root/boot"
echo "progress 100 Installed $name"
