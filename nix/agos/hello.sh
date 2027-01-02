# The local console after the first boot, or again with "agos hello".
system=/run/current-system
selected() { [[ -f $system/units/$1.service ]]; }
echo "agOS $(cat /etc/agos/version) on $(</proc/sys/kernel/hostname)"
ports=$system/agos/ports4
[[ -f $ports ]] || ports=$system/agos/ports
if grep -qxF -- '-A agos-ports -p tcp --dport 22 -j ACCEPT' "$ports"; then
  echo "Connect with your SSH key"
  prefix="  ssh agent@"
else
  echo "SSH is off. Network addresses"
  prefix="  "
fi
addresses() { ip -o address show up scope global | awk '{split($4, a, "/"); print a[1]}'; }
if [[ -t 1 ]]; then
  for _ in {1..8}; do [[ -z $(addresses) ]] || break; sleep 1; done
fi
ips=$(addresses)
if [[ -n $ips ]]; then
  while read -r ip; do echo "$prefix$ip"; done <<<"$ips"
else
  echo "  No address yet. Use iwctl for Wi-Fi, then run agos hello again."
fi

if selected tailscale; then
  # On the first boot the daemon can still be starting when the console opens.
  deadline=$((SECONDS + 12))
  while :; do
    state=$(timeout 3 tailscale status --json 2>/dev/null || true)
    connected=$(jq -r '.BackendState // empty' <<<"$state")
    link=$(jq -r '.AuthURL // empty' <<<"$state")
    [[ ! -t 1 || $connected == Running || -n $link || $SECONDS -ge $deadline ]] && break
    sleep 1
  done
  if [[ $connected == Running ]]; then
    echo "Tailscale is connected."
  else
    if [[ -e /run/tailscale/agos-key-refused ]]; then
      echo "Tailscale refused the installer key. The machine deleted it."
    fi
    # Never put a sign-in link in redirected output.
    if [[ -t 1 && $link == https://login.tailscale.com/* ]]; then
      echo "Sign in to Tailscale at $link"
    else
      echo "Sign in with tailscale up --operator=agent"
    fi
  fi
fi
# These say themselves how they are, see nix/server.sh and nix/maker-agents.sh.
waits=
for server in goat2 maker-agents t3code orca; do
  selected "$server" || continue
  case $(systemctl is-active "$server" || true) in
    active | activating) state=$(cat "/var/lib/$server/agos-state" 2>/dev/null || echo starting) ;;
    *) state="stopped. Start it with sudo systemctl start $server" ;;
  esac
  printf '%-13s %s\n' "$server" "$state"
  [[ $state == running || $state == ready ]] || waits=1
  [[ $server != t3code || $state != running ]] || echo "              For the code that its web page asks for, run t3 pair"
done
login() {
  local command=$1
  shift
  if type -P "$1" >/dev/null && ! timeout 4 "$@" </dev/null >/dev/null 2>&1; then
    echo "Check sign-in with $command"
  fi
}
login "gh auth login" gh auth status
login "claude auth login" claude auth status
login "codex login --device-auth" codex login status
# The console shows this once, and a download takes minutes.
if [[ -n $waits ]]; then
  echo "This was at $(date +%T). Run agos hello to see how the servers are now."
else
  echo "Run agos hello to see this again."
fi
