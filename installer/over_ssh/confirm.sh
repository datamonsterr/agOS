# shellcheck shell=bash
# After an install over SSH, the installer stays on the disk until this machine has shown that it works: SSH
# answers, it has a way out, its tailnet is up when the old Linux was in one, and agos-check passes. If nobody
# can reach it, it restarts. The boot loader counts the starts, and takes the installer after two of them.
way=/.agos-remote
grub=/boot/grub/grub.cfg
entries=/boot/loader/entries

reachable() {
  local banner
  # shellcheck disable=SC2016 # the other shell reads it
  banner=$(timeout 5 bash -c 'exec 3<>/dev/tcp/127.0.0.1/22 && head -c 4 <&3' 2>/dev/null) || true
  if [[ $banner != SSH- ]]; then
    missing="SSH does not answer"
  elif [[ ! -s /etc/ssh/authorized_keys.d/agent ]]; then
    missing="agent has no SSH key"
  elif ! ip route show default | grep -q .; then
    missing="there is no network"
  elif [[ -e $way/tailnet && $(timeout 10 tailscale status --json --peers=false | jq -r .BackendState) != Running ]]; then
    missing="Tailscale is not signed in"
  else
    return 0
  fi
  if [[ $missing != "$said" ]]; then echo "Nobody can reach this machine: $missing"; fi
  said=$missing
  return 1
}
count_again() {
  if [[ -e /boot/grub/agos-starts ]]; then grub-editenv /boot/grub/agos-starts set agos_starts=2; fi
  local entry
  for entry in "$entries"/nixos-*+*.conf; do
    if [[ -e $entry ]]; then mv "$entry" "${entry%+*}+2.conf"; fi
  done
}
finish() {
  # The menu first. Until the end of it, the installer is still there to start.
  if [[ -e $grub ]]; then
    sed '/^# agOS installer: begin$/,/^# agOS installer: end$/d' "$grub" >"$grub.new"
    sync "$grub.new"
    mv "$grub.new" "$grub"
  fi
  rm -f "$entries/nixos-agos-installer.conf"
  sync -f /boot
  rm -rf /boot/agos-remote /boot/grub/agos-starts "$way"
  sync -f /
}

seen='' said=''
while read -r up _ </proc/uptime && ((${up%.*} < 300)); do
  if reachable; then
    seen=1
    if agos-check >/run/agos-confirm.log; then
      finish
      echo "This machine works. The installer is off its disk"
      exit 0
    fi
  fi
  sleep 3
done
if [[ -n $seen ]]; then
  # Somebody can log in and look, so it stays.
  count_again
  cat /run/agos-confirm.log
  echo "agos-check fails. The installer stays on the disk until it passes"
  exit 1
fi
echo "Restarting, because $said"
systemctl reboot
