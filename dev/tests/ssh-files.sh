# shellcheck shell=bash disable=SC2154
# Stay connected while trying configs that would shut out the next login.
# shellcheck source=dev/tests/files.bash
. dev/tests/files.bash

key_login() {
  # dev/vm connects with its own key. Inside the VM the peer is the gateway.
  in_vm 'bash -se' <<'SH' | grep -Fx connected
read -r peer source local_ip port <<<"$SSH_CONNECTION"
[[ $(id -un) == agent && -n $peer && $peer != 127.* && $peer != ::1 && $local_ip != 127.* && $port == 22 ]]
sudo journalctl -b -u sshd.service --no-pager -o cat | grep -Fq "Accepted publickey for agent from $peer port $source "
echo connected
SH
}

refuse_login_change() {
  local next
  next=$(stage_config "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $(blood_str "$1"$'\n') }$2] }" "") || return
  in_vm "sudo bash -se -- $next" <<'SH' | grep -Fx refused
before=$(realpath /run/current-system)
log=$(mktemp)
trap 'rm -f "$log"' EXIT
if agos-activate "$1" </dev/null >"$log" 2>&1; then
  agos undo </dev/null >&2
  echo "accepted a config that can lock out the agent" >&2
  exit 1
fi
if ! grep -q 'agos-files: sshd:' "$log" || grep -q 'so this machine is back' "$log"; then cat "$log" >&2; exit 1; fi
[[ $(</run/agos-live) == "$before" && /nix/var/nix/profiles/system -ef $before ]]
echo refused
SH
}

login_survives() {
  local config text directive extra failed=0
  config=$(in_vm cat /etc/ssh/sshd_config) || return
  key_login || { echo "no login by key from outside loopback on the base"; return 1; }
  text=$(blood_str "$config"$'\n# Include and Match in a comment\nPort 2228\n') || return
  config_files "Part { files: [File { path: \"/etc/ssh/sshd_config\", text: $text }] }" || return
  key_login && in_vm 'ss -Hlnt "sport = :2228" | grep -q .' || return
  for directive in 'no UsePAM' 'ListenAddress 127.0.0.1' 'ListenAddress 0.0.0.0' 'ListenAddress ::' \
    'AuthenticationMethods publickey' 'ForceCommand /bin/false' 'ChrootDirectory /' '  mAtCh all' 'Match=all' \
    '  iNcLuDe /etc/ssh/extra.conf' 'In"clude" /etc/ssh/extra.conf'; do
    echo "--    refusing $directive"
    extra=
    text="$config"$'\n'"$directive"
    case $directive in
      'no UsePAM') text=$(sed '/^UsePAM /d' <<<"$config") ;;
      *extra.conf) extra=', File { path: "/etc/ssh/extra.conf", text: "AllowUsers root\n" }' ;;
    esac
    refuse_login_change "$text" "$extra" || failed=1
  done
  key_login && in_vm 'ss -Hlnt "sport = :2228" | grep -q . && ! test -e /etc/ssh/extra.conf' && ((failed == 0))
}

tests() {
  expect U2 "SSH accepts a real key from outside loopback and refuses lockouts and conditional config before switching" login_survives
}
