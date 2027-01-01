# shellcheck shell=bash disable=SC2034,SC2154
# A broken agos/ports leaves the firewall closed with SSH still open. dev/vm runs this.
builds=()

remote_bash() { # SCRIPT on stdin; runs from a temp file so commands cannot eat it
  in_vm 'f=$(mktemp /tmp/agos-test.XXXXXX) && cat >"$f" && sudo bash -euo pipefail "$f" </dev/null; r=$?; rm -f "$f"; exit "$r"'
}

broken_ports_stays_closed() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
orig=$(readlink -f /run/current-system)
bad=$(mktemp -d -p /run agos-fw-bad.XXXXXX)
chmod 755 "$bad" # agos-check also runs programs as agent
cleanup() {
  ln -sfn "$orig" /run/current-system.new && mv -Tf /run/current-system.new /run/current-system || true
  systemctl restart firewall.service || true
  systemctl stop agos-fw-test >/dev/null 2>&1 || true
  systemctl reset-failed agos-fw-test >/dev/null 2>&1 || true
  ip netns del out >/dev/null 2>&1 || true
  ip link del in0 >/dev/null 2>&1 || true
  rm -rf "$bad"
}
trap cleanup EXIT

ip netns add out
ip link add in0 type veth peer name out0 netns out
ip addr add 192.0.2.1/24 dev in0
ip addr add 2001:db8::1/64 dev in0 nodad
ip link set in0 up
ip -n out addr add 192.0.2.2/24 dev out0
ip -n out addr add 2001:db8::2/64 dev out0 nodad
ip -n out link set out0 up

systemd-run --quiet --unit=agos-fw-test --property=User=agent "$(command -v python3)" -m http.server 8090 --bind :: --directory /etc/agos
for host in 127.0.0.1 '[::1]'; do
  curl -fsS --max-time 2 --retry 5 --retry-connrefused --retry-delay 0.2 "http://$host:8090/version" >/dev/null ||
    { echo "control: HTTP listener did not answer on $host:8090"; exit 1; }
done
check_access() { # Only SSH, or SSH and HTTP on 8090 when the blocked port is 8091.
  local host rc
  for host in 192.0.2.1 2001:db8::1; do
    ip netns exec out timeout 3 bash -c 'exec 3<>/dev/tcp/$1/22; read -r line <&3; [[ $line == SSH-* ]]' bash "$host" ||
      { echo "SSH did not answer on $host"; return 1; }
    [[ $host != *:* ]] || host="[$host]"
    rc=0
    ip netns exec out curl -s --max-time 1 "http://$host:${1:-8090}" >/dev/null || rc=$?
    [[ $rc == 28 ]] || { echo "$host:${1:-8090} curl exit=$rc (expected 28)"; return 1; }
    [[ $# == 0 ]] || ip netns exec out curl -fsS --max-time 2 "http://$host:8090/version" >/dev/null || return 1
  done
}
check_access

# The broken rules need their own entry in agos/live as well.
for entry in "$orig"/*; do
  name=${entry##*/}
  [[ $name == agos ]] || ln -s "$entry" "$bad/$name"
done
mkdir -p "$bad/agos"
for entry in "$orig/agos"/*; do
  name=${entry##*/}
  [[ $name == ports || $name == live ]] || ln -s "$entry" "$bad/agos/$name"
done
# As in a real list, SSH comes first.
ssh='-A agos-ports -p tcp -m tcp --dport 22 -j ACCEPT'
write_ports() {
  printf '%s\n' '*filter' ':agos-ports - [0:0]' "$ssh" "$@" COMMIT >"$bad/agos/ports"
  printf 'ports %s\n' "$(sha256sum <"$bad/agos/ports" | cut -d' ' -f1)" >"$bad/agos/live"
}
open='-A agos-ports -p tcp --dport 8090 -j ACCEPT'
# The first restore succeeds. The second refuses the IPv4 address, so the first must be undone.
write_ports "$open" '-A agos-ports -s 192.0.2.2 -p tcp --dport 8090 -j ACCEPT'
iptables-restore --test --noflush <"$bad/agos/ports"
if agos-activate "$bad" >"$bad/log" 2>&1; then echo "broken switch succeeded"; exit 1; fi
grep ip6tables-restore "$bad/log" || { cat "$bad/log"; exit 1; }
[[ $(realpath /run/current-system) == "$orig" ]]
for table in iptables ip6tables; do
  "$table" -C agos-ports -p tcp --dport 8091 -j ACCEPT
done
check_access

failed=0
write_ports ':nixos-fw - [0:0]'
if agos-activate "$bad" >"$bad/log" 2>&1 || ! grep -q 'Cannot load .*agos/ports' "$bad/log"; then
  echo "FAIL: activation did not reject a change to nixos-fw"
  failed=1
fi
check_access || failed=1

# The valid rule before the broken one must not open a port either.
write_ports "$open" '-A agos-ports -m owner --uid-owner no-such-user -j ACCEPT'
# For agos-guard, this would be a switch that was cut off.
agos-guard accept
ln -sfn "$bad" /run/current-system.new && mv -Tf /run/current-system.new /run/current-system
grep -q no-such-user /run/current-system/agos/ports || { echo "setup: broken rule missing from agos/ports"; exit 1; }

# Start firewall.service from the same state as boot: no jump to nixos-fw and ACCEPT policy.
systemctl stop firewall.service || true
iptables -D INPUT -j nixos-fw 2>/dev/null || true
iptables -P INPUT ACCEPT
ip6tables -D INPUT -j nixos-fw 2>/dev/null || true
ip6tables -P INPUT ACCEPT
start_rc=0
systemctl start firewall.service || start_rc=$?

fw_state=$(systemctl is-active firewall.service || true)
if [[ $start_rc == 0 && $fw_state == active ]]; then
  echo "ok: firewall.service is active"
else
  echo "FAIL: firewall.service start exit=$start_rc state=$fw_state"
  failed=1
fi
check_closed() {
  local table log
  check_access || failed=1
  log=$(journalctl -b -u firewall.service -o cat --no-pager)
  if agos-check >"$bad/check" 2>&1; then echo "FAIL: agos-check passed"; failed=1; fi
  for table in iptables ip6tables; do
    "$table" -C INPUT -j nixos-fw || { echo "FAIL: $table INPUT has no jump to nixos-fw"; failed=1; }
    "$table" -C nixos-fw -j agos-ports || { echo "FAIL: $table has no jump to agos-ports"; failed=1; }
    [[ $("$table" -S agos-ports) == $'-N agos-ports\n'"$ssh"$'\n-A agos-ports -j RETURN' ]] || { echo "FAIL: $table kept open ports"; failed=1; }
    [[ $# == 0 ]] || grep -q "$table-restore.*$1" <<<"$log" || { echo "FAIL: no $table-restore error for $1 in the journal"; failed=1; }
    grep -q "$table-restore" "$bad/check" || { echo "FAIL: agos-check missed $table-restore"; failed=1; }
  done
  grep -q '^FAIL .*firewall' "$bad/check" && grep -q 'agos/ports.*agos apply' "$bad/check" || { cat "$bad/check"; failed=1; }
}
check_closed no-such-user

# When only one restore fails, the other family must still load its rules.
one_family() { # SOURCE HOST FAILED-TABLE
  write_ports "$open" "-A agos-ports -s $1 -p tcp --dport 8090 -j ACCEPT"
  systemctl reload firewall.service
  ip netns exec out curl -fsS --max-time 2 "http://$2:8090/version" >/dev/null
  [[ $("$3" -S agos-ports) == $'-N agos-ports\n'"$ssh"$'\n-A agos-ports -j RETURN' ]]
  if agos-check >"$bad/check" 2>&1; then echo "FAIL: agos-check passed for $3"; exit 1; fi
  grep -q "$3-restore" "$bad/check" || { cat "$bad/check"; exit 1; }
}
one_family 2001:db8::2 '[2001:db8::1]' iptables
one_family 192.0.2.2 192.0.2.1 ip6tables

# --test accepts this list. Only a real load finds the missing chain.
write_ports "$open" '-A agos-ports -j agos-missing'
systemctl reload firewall.service
check_closed agos-missing

# This rule loads in an unattached chain but prevents the jump from INPUT.
write_ports "$open" '-A agos-ports -m owner --uid-owner 0 -j ACCEPT'
systemctl reload firewall.service
check_closed

# The list may neither flush a different chain nor bypass it.
for rule in ':nixos-fw - [0:0]' '-I INPUT -j ACCEPT'; do
  write_ports "$rule"
  systemctl reload firewall.service
  check_closed
done

# The next reload and the next start must be able to replace nixos-fw-accept.
write_ports '-A agos-ports -p tcp --dport 8090 -j nixos-fw-accept'
for action in reload reload restart; do
  systemctl "$action" firewall.service
  check_access 8091
  agos-check
done
((failed == 0)) || exit 1
echo agos-fw-checks-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-fw-checks-ok <<<"$out" || { echo "script did not reach agos-fw-checks-ok"; return 1; }
}

check_cost() {
  remote_bash <<'EOF'
calls=$(BASH_XTRACEFD=7 bash -x "$(command -v agos-check)" 7>&1 >/dev/null | grep -E '^\++ ip6?tables ')
echo "$calls"
[[ $(grep -c ' iptables ' <<<"$calls") == 1 && $(grep -c ' ip6tables ' <<<"$calls") == 1 ]]
EOF
}

already_broken() {
  # Give the old system a port to keep on rollback and to close on a failed start.
  in_vm 'trap "sudo systemctl restart firewall.service" EXIT
    missing() { echo "$1"; [[ $1 == *"iptables is missing a firewall rule"* && $1 == *"ip6tables is missing a firewall rule"* ]]; }
    sed -i "s/open_ports: .*/open_ports: [8091]/" agos/config/machines.blood &&
    sudo iptables -D INPUT -j nixos-fw && sudo ip6tables -D nixos-fw -j agos-ports &&
    ! out=$(agos-check) && missing "$out" &&
    out=$(agos apply agos/config 2>&1) && missing "$out" &&
    ! out=$(agos-check) && missing "$out"'
}

tests() {
  expect - "agos-check reads each firewall table once" check_cost
  expect - "a missing firewall rule is reported but does not block the next change" already_broken
  expect - "a broken agos/ports leaves only SSH open when firewall starts" broken_ports_stays_closed
  expect - "an undo closes the old port for both families" in_vm 'agos undo && agos-check &&
    only_ssh="-N agos-ports
-A agos-ports -p tcp -m tcp --dport 22 -j ACCEPT" &&
    [[ $(sudo iptables -S agos-ports) == "$only_ssh" && $(sudo ip6tables -S agos-ports) == "$only_ssh" ]]'
}
