# The local console after the first boot, or again with "agos hello".
system=/run/current-system
selected() { [[ -f $system/units/$1.service ]]; }
echo "agOS $(cat /etc/agos/version) on $(</proc/sys/kernel/hostname)"
if grep -q -- '--dport 22 ' "$system/agos/ports"; then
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
server() {
  selected "$1" || return 0
  if [[ ! -x $HOME/.local/bin/$2 ]]; then
    echo "$1  waiting for the download"
  else
    echo "$1  $(systemctl is-active "$1" || true)"
  fi
}
server goat2 goat2-host
server t3code t3
server orca orca-ide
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
echo "Run agos hello to see this again."
