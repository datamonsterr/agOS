# ROOT is a mounted, newly formatted target. The caller owns partitioning and mounts.
die() { echo "agos-install-system: $*" >&2; exit 1; }
[[ $EUID == 0 && $# == 2 ]] || die "run as root: agos-install-system ROOT CONFIG_FOLDER"
root=$(realpath -e "$1")
folder=$(realpath -e "$2")
[[ $root != / && $root != *[[:space:]]* ]] || die "use a separate mount point without spaces"
partition() {
  local part
  part=$(findmnt -nro SOURCE --mountpoint "$1") || die "$1 is not mounted"
  [[ $(lsblk -ndo TYPE "$part") == part && $(lsblk -ndo LABEL "$part") == "$2" ]] ||
    die "$1 must be a partition labelled $2"
  lsblk -ndpo PKNAME "$part"
}

echo "step config"
fleet=$(agos-evaluate --with-source "$folder")
name=$(jq -er '.machines | if length == 1 then .[0].name else error("expected one machine") end' <<<"$fleet")
if jq -e '.machines[0].boot == "Uefi"' <<<"$fleet" >/dev/null; then
  base=$UEFI label=AGOS-BOOT
else
  base=$BIOS label=agos-boot
fi
disk=$(partition "$root" agos-root)
boot=$(partition "$root/boot" "$label")
[[ -b $disk && $disk == "$boot" ]] || die "root and boot must be on the same disk"
if [[ $base == "$BIOS" ]]; then
  chosen=$(jq -er '.machines[0].boot.Bios.disk' <<<"$fleet")
  [[ $chosen -ef $disk ]] || die "the selected BIOS disk does not match the mounts"
fi
work=$(mktemp -d "$root/.install.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR=$work
"$base/agos/compose" "$base" "$name" <<<"$fleet" >"$work/packages"

echo "step base"
echo "progress 10 Copying agOS"
nix copy --quiet --no-check-sigs --to "$root" "$base"
echo "step packages"
echo "progress 45 Installing tools"
# As in nixos-install, the live store is a trusted source for paths it already has.
# Downloads from the maker, such as Claude Code, use the fixed hash in the base's recipe.
while read -r path; do
  readlink -e "$base/agos/downloads/${path##*/}" || echo "$path"
done <"$work/packages" | xargs -r nix-store --store "$root" --extra-substituters 'auto?trusted=1' --realise >/dev/null

echo "step system"
echo "progress 80 Making the system"
# compose reads the package trees, so run it where the packages are.
system=$(chroot "$root" "$base/agos/compose" "$base" "$name" "/${work##*/}/system" <<<"$fleet")
nix-store --store "$root" --import <"$work/system" >/dev/null
echo "step boot"
echo "progress 90 Installing the boot loader"
nixos-install --root "$root" --system "$system" --no-root-password --no-channel-copy >&2
if [[ $base == "$BIOS" ]]; then
  # The generic base writes the menu (nodev). Only the installer knows which disk holds it.
  grub-install --target=i386-pc --recheck --boot-directory="$root/boot" "$disk" >&2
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
