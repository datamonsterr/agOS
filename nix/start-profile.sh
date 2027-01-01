# start-profile SYSTEM ENTRIES...    the boot loader calls it after it wrote its menu
# The default entry then names the profile and not one system, so a change of the config never writes the menu.
# Only when the profile has this system: see "keep" in agos/activate.sh.
system=$(realpath "$1") profile=/nix/var/nix/profiles/system
shift
[[ $(realpath "$profile") == "$system" ]] || exit 0
for entry in "$@"; do
  grep -q "init=$system/init" "$entry" || continue
  # A power cut finds the old entry or the new one, and never half of one.
  sed "0,\|init=$system/init|s||init=$profile/init|" "$entry" >/boot/agos.new
  sync /boot/agos.new
  mv /boot/agos.new "$entry"
done
# Without it, a power cut brings back an entry that names one system, and the machine forgets every change of
# the config after that.
sync -f /boot
