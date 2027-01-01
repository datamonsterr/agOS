# shellcheck shell=bash
# The other half of confirm.sh. Somebody has reached this agOS, but the installer is still on its disk. When nobody can
# get in any more for 5 minutes, this restarts the machine. Then confirm.sh counts: two such starts bring the installer.
# The internet and the tailnet can be away: the local network is a way in. And it takes no machine away from
# somebody: a login that is open, or one in the last 5 minutes, shows that there is a way.
way=/.agos-remote
missing=''
# The kernel ends a connection to a computer that is gone in 3 minutes, see confirm.nix. So each one here is alive.
open_login() { ss -Htn state established 'sport = :22' | grep -v '127\.0\.0\.1:' | grep -q .; }
last_login() { [[ -n $(journalctl --boot --quiet --since=-5min --lines=1 --output=cat --identifier=sshd --identifier=sshd-session --grep='^Accepted ') ]]; }

since=''
while [[ -e $way ]]; do
  read -r up _ </proc/uptime
  up=${up%.*}
  # Until then, confirm.sh decides about this start.
  if [[ -z $since || ! -e /run/agos-reached ]] || reachable || open_login || last_login; then
    since=$up
  elif ((up - since >= 300)); then
    echo "Restarting, because nobody can get in: $missing"
    systemctl reboot
    exit 0
  fi
  sleep 10
done
