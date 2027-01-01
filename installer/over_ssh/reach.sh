# shellcheck shell=bash
# For confirm.sh and way-in.sh: whether somebody in the local network can get in. If not, `missing` says why.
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
