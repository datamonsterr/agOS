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
ip link set in0 up
ip -n out addr add 192.0.2.2/24 dev out0
ip -n out link set out0 up

systemd-run --quiet --unit=agos-fw-test --property=User=agent "$(command -v python3)" -m http.server 8090 --directory /etc/agos
curl -fsS --max-time 2 --retry 5 --retry-connrefused --retry-delay 0.2 http://127.0.0.1:8090/version >/dev/null ||
  { echo "control: HTTP listener did not answer on localhost:8090"; exit 1; }

# Control with the real agos/ports: SSH answers and 8090 is closed from outside.
ip netns exec out timeout 3 bash -c 'exec 3<>/dev/tcp/192.0.2.1/22; read -r line <&3; [[ $line == SSH-* ]]' ||
  { echo "control: SSH did not answer from netns out"; exit 1; }
rc=0
ip netns exec out curl -s --max-time 1 http://192.0.2.1:8090 >/dev/null || rc=$?
[[ $rc == 28 ]] || { echo "control: port 8090 curl exit=$rc (expected 28)"; exit 1; }

# Clone the running system links with a broken agos/ports. The valid rule before the broken one
# proves a failed load does not open it either.
for entry in "$orig"/*; do
  name=${entry##*/}
  [[ $name == agos ]] || ln -s "$entry" "$bad/$name"
done
mkdir -p "$bad/agos"
for entry in "$orig/agos"/*; do
  name=${entry##*/}
  [[ $name == ports ]] || ln -s "$entry" "$bad/agos/$name"
done
cat >"$bad/agos/ports" <<'PORTS'
*filter
:agos-ports - [0:0]
-A agos-ports -p tcp --dport 8090 -j ACCEPT
-A agos-ports -m owner --uid-owner no-such-user -j ACCEPT
COMMIT
PORTS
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

failed=0
fw_state=$(systemctl is-active firewall.service || true)
if [[ $start_rc == 0 && $fw_state == active ]]; then
  echo "ok: firewall.service is active"
else
  echo "FAIL: firewall.service start exit=$start_rc state=$fw_state"
  failed=1
fi
if iptables -C INPUT -j nixos-fw 2>/dev/null; then
  echo "ok: iptables INPUT jumps to nixos-fw"
else
  echo "FAIL: iptables INPUT has no jump to nixos-fw (policy $(iptables -S INPUT | head -n 1))"
  failed=1
fi
if ip6tables -C INPUT -j nixos-fw 2>/dev/null; then
  echo "ok: ip6tables INPUT jumps to nixos-fw"
else
  echo "FAIL: ip6tables INPUT has no jump to nixos-fw (policy $(ip6tables -S INPUT | head -n 1))"
  failed=1
fi
if ip netns exec out timeout 3 bash -c 'exec 3<>/dev/tcp/192.0.2.1/22; read -r line <&3; [[ $line == SSH-* ]]'; then
  echo "ok: SSH answered from netns out"
else
  echo "FAIL: SSH did not answer from netns out"
  failed=1
fi
rc=0
ip netns exec out curl -s --max-time 1 http://192.0.2.1:8090 >/dev/null || rc=$?
if [[ $rc == 28 ]]; then
  echo "ok: port 8090 is closed from netns out (curl exit 28)"
else
  echo "FAIL: port 8090 is NOT closed from netns out (curl exit $rc, expected 28)"
  failed=1
fi
((failed == 0)) || exit 1
echo agos-fw-checks-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-fw-checks-ok <<<"$out" || { echo "script did not reach agos-fw-checks-ok"; return 1; }
}

tests() {
  expect - "a broken agos/ports leaves only SSH open when firewall starts" broken_ports_stays_closed
}
