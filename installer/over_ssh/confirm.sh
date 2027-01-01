# shellcheck shell=bash
# After an install over SSH, the installer stays on the disk until this machine has shown that it works: SSH
# answers, it has a way out, its tailnet is up when the old Linux was in one, and agos-check passes. If nobody
# can reach it, it restarts. The boot loader counts the starts, and takes the installer after two of them.
# Once somebody can reach it, there can be work on this disk. Then the boot loader counts no more, and a short
# start does no harm: only two starts in a row that were long enough, and that nobody could reach, bring the installer.
way=/.agos-remote
grub=/boot/grub/grub.cfg
starts=/boot/grub/agos-starts
entries=/boot/loader/entries
# See FIRST_STARTS in live.py. From the next start on, only the config says what the kernel gets.
first_starts=' panic=10 boot.panic_on_fail systemd.watchdog_sec=60'

# What "tailscale status" says, from the service itself: that program is only there when the config has the package.
tailnet_state() {
  curl -s --max-time 10 --unix-socket /run/tailscale/tailscaled.sock 'http://local-tailscaled.sock/localapi/v0/status?peers=false' | jq -r .BackendState
}
complete() {
  if reachable; then
    [[ -e $way/tailnet && $(tailnet_state) != Running ]] || return 0
    missing="Tailscale is not signed in"
  fi
  if [[ $missing != "$said" ]]; then echo "Not all is well: $missing"; fi
  said=$missing
  return 1
}
# The mark first. live.py erases no disk that has it.
stay() {
  date >"$way/reached"
  rm -f "$way/unreached"
  # From here on, way-in.sh looks whether that stays so.
  touch /run/agos-reached
  sync -f "$way"
  if [[ -e $starts ]]; then grub-editenv "$starts" set agos_starts=ok; fi
  local entry
  for entry in "$entries"/nixos-*+*.conf; do
    if [[ -e $entry ]]; then mv "$entry" "${entry%+*}.conf"; fi
  done
  sync -f /boot
}
give_way() {
  if [[ -e $starts ]]; then grub-editenv "$starts" set agos_starts=0; fi
  local entry
  for entry in "$entries"/nixos-*.conf; do
    if [[ -e $entry && $entry != */nixos-agos-installer.conf && $entry != *+* ]]; then mv "$entry" "${entry%.conf}+0-2.conf"; fi
  done
  sync -f /boot
}
finish() {
  # The menu first. Until the end of it, the installer is still there to start.
  if [[ -e $grub ]]; then
    sed "/^# agOS installer: begin$/,/^# agOS installer: end$/d; s/$first_starts$//" "$grub" >"$grub.new"
    sync "$grub.new"
    mv "$grub.new" "$grub"
  fi
  rm -f "$entries/nixos-agos-installer.conf"
  local entry
  for entry in "$entries"/nixos-*.conf; do
    if [[ -e $entry ]]; then sed -i "s/$first_starts$//" "$entry"; fi
  done
  sync -f /boot
  rm -rf /boot/agos-remote "$starts" "$way"
  sync -f /
}

seen='' said='' missing=''
while true; do
  read -r up _ </proc/uptime
  all=''
  if complete; then all=1; fi
  # Somebody who has logged in is the best sign. The internet and the tailnet can be away at that moment.
  if [[ -z $seen ]] && { [[ -n $all ]] || logged_in; }; then
    seen=1
    stay
  fi
  if [[ -n $all ]] && agos-check >/run/agos-confirm.log; then
    finish
    echo "This machine works. The installer is off its disk"
    exit 0
  fi
  if ((${up%.*} >= 300)); then break; fi
  sleep 3
done
if [[ -n $seen ]]; then
  # Somebody can log in and look.
  if [[ -n $all ]]; then cat /run/agos-confirm.log; missing="agos-check fails"; fi
  echo "$missing. This machine stays, and the installer stays on its disk until all is well. To look again: sudo systemctl restart agos-confirm"
  exit 0
fi
if [[ -e $way/unreached ]]; then
  echo "Nobody could reach this machine for the second time. The next start is the installer"
  rm "$way/unreached"
  give_way
elif [[ -e $way/reached ]]; then
  date >"$way/unreached"
  sync -f "$way"
fi
echo "Restarting, because $missing"
systemctl reboot
# Not a good start: with UEFI, systemd would say so to the boot loader.
exit 1
