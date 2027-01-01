# shellcheck shell=bash
# For confirm.sh and way-in.sh.

# Reads addresses, and is true when one is another computer. agos-guard tries logins from a network of its own on this
# machine, and an agent can log in on its own machine. Nobody has come in with those.
outside() {
  local own
  own=$(ip -o addr show | sed -nE 's|.* inet6? ([^/ ]+).*|\1|p')
  sed -E 's/^::ffff://; s/%.*//' | grep -vxF -e 127.0.0.1 -e ::1 -e 2001:db8:a905::2 -e "$own" | grep -qv '^198\.51\.100\.'
}
logged_in() { # OPTIONS OF JOURNALCTL
  journalctl --boot --quiet --output=cat --identifier=sshd --identifier=sshd-session --grep='^Accepted ' "$@" |
    sed -nE 's/^.* from ([^ ]+) port .*/\1/p' | outside
}
# Whether somebody in the local network can get in. If not, `missing` says why.
# shellcheck disable=SC2034 # the other two show it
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
  else
    return 0
  fi
  return 1
}
