# shellcheck shell=bash disable=SC2154
# Ports (U5): what a change does. UDP/range listener checks, a wrong list, undo, open connections, and IPAddressDeny for
# a service and a user slice. ports.sh has the rest. dev/vm runs this.
# shellcheck source=dev/tests/ports.bash
. dev/tests/ports.bash

check_udp_and_range_listener_checks() {
  local out rc=0
  # Unlistening single UDP port must be refused by agos-check.
  out=$(apply_config "" 'Service { name: "udp-dead", run: "exec sleep infinity", ports: [Port { number: 8140, udp: true }] }' 2>&1) || rc=$?
  if ((rc == 0)); then
    echo "FAIL: unlistening single UDP port 8140 passed agos apply"
    return 1
  fi
  if [[ $out == *udp-dead* && $out == *8140* ]]; then
    :
  else
    echo "FAIL: refusal did not name udp-dead and 8140:"
    tail -n 20 <<<"$out"
    return 1
  fi

  # Single UDP port with a real listener passes.
  apply_config "" 'Service { name: "udp-live", run: "exec python3 /run/agos-port-probe.py udp-srv 8140 u8140", packages: ["python3"], ports: [Port { number: 8140, udp: true }] }' || return

  # TCP and UDP ranges without listeners pass.
  apply_config "" 'Service { name: "range-quiet", run: "exec sleep infinity", ports: [Port { number: 8141, to: 8143 }, Port { number: 8144, to: 8146, udp: true }] }' || return

  # Restore main_parts for subsequent checks.
  apply_config "$(main_parts)" "" || return
  echo agos-ports-listener-ok
}

check_bad_ipv4_leaves_both() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
orig=$(readlink -f /run/current-system)
bad=$(mktemp -d -p /run agos-ports4-bad.XXXXXX)
chmod 755 "$bad"
cleanup() {
  if [[ $(readlink -f /run/current-system) != "$orig" ]]; then
    ln -sfn "$orig" /run/current-system.new && mv -Tf /run/current-system.new /run/current-system || true
    systemctl restart firewall.service || true
  fi
  rm -rf "$bad"
}
trap cleanup EXIT

for entry in "$orig"/*; do
  name=${entry##*/}
  [[ $name == agos ]] || ln -s "$entry" "$bad/$name"
done
mkdir -p "$bad/agos"
for entry in "$orig/agos"/*; do
  name=${entry##*/}
  [[ $name == ports || $name == ports4 || $name == ports6 || $name == live ]] || ln -s "$entry" "$bad/agos/$name"
done

cat >"$bad/agos/ports6" <<'R6'
*filter
:agos-ports - [0:0]
:agos-forward - [0:0]
-A agos-ports -p tcp --dport 8130 -j ACCEPT
-A agos-forward -i podman+ -j RETURN
-A agos-forward -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
-A agos-forward -p tcp -m conntrack --ctstate DNAT --ctorigdstport 8130 -j RETURN
-A agos-forward -j DROP
COMMIT
R6

v4_before=$(iptables -S agos-ports)
v6_before=$(ip6tables -S agos-ports)
v4_fwd_before=$(iptables -S agos-forward 2>/dev/null || echo missing)
v6_fwd_before=$(ip6tables -S agos-forward 2>/dev/null || echo missing)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }

for kind in syntax kernel; do
  if [[ $kind == syntax ]]; then
    bad_rule='-A agos-ports -p tcp --dport 8130 --no-such-flag -j ACCEPT'
  else
    bad_rule='-A agos-ports -j agos-missing'
  fi
  cat >"$bad/agos/ports4" <<R4
*filter
:agos-ports - [0:0]
:agos-forward - [0:0]
-A agos-ports -p tcp --dport 8130 -j ACCEPT
$bad_rule
-A agos-forward -i podman+ -j RETURN
-A agos-forward -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
-A agos-forward -j DROP
COMMIT
R4
  hash=$(sha256sum "$bad/agos/ports4" "$bad/agos/ports6" | sha256sum | cut -d' ' -f1)
  printf 'ports %s\n' "$hash" >"$bad/agos/live"

  if [[ $kind == syntax ]]; then
    if iptables-restore --test --noflush <"$bad/agos/ports4" >/dev/null 2>&1; then
      miss "setup: syntax rule passed --test"
    fi
  else
    iptables-restore --test --noflush <"$bad/agos/ports4" >/dev/null 2>&1 || miss "setup: kernel rule failed --test"
  fi

  # A rollback can restore the same target, but replacing the link gives it a new inode.
  before=$(stat -c %i /run/current-system)
  if agos-activate "$bad" >"$bad/log" 2>&1; then
    miss "bad IPv4 ports4 ($kind) switch succeeded instead of failing"
  elif [[ -s $bad/log ]] && grep -q 'iptables-restore' "$bad/log"; then
    :
  else
    miss "bad IPv4 ports4 ($kind) did not report iptables-restore failure"
  fi
  [[ $(readlink -f /run/current-system) == "$orig" ]] || miss "current-system changed after bad $kind ports4"
  if [[ $kind == syntax ]]; then
    [[ $(stat -c %i /run/current-system) == "$before" ]] || miss "the switch began before testing ports4"
  else
    [[ $(stat -c %i /run/current-system) != "$before" ]] || miss "the kernel case did not reach the real switch"
  fi
  [[ $(iptables -S agos-ports) == "$v4_before" ]] || miss "IPv4 agos-ports changed after bad $kind ports4"
  [[ $(ip6tables -S agos-ports) == "$v6_before" ]] || miss "IPv6 agos-ports changed after bad $kind ports4"
  [[ $(iptables -S agos-forward 2>/dev/null || echo missing) == "$v4_fwd_before" ]] || miss "IPv4 agos-forward changed after bad $kind ports4"
  [[ $(ip6tables -S agos-forward 2>/dev/null || echo missing) == "$v6_fwd_before" ]] || miss "IPv6 agos-forward changed after bad $kind ports4"
done
((${#errs[@]} == 0)) || exit 1
echo agos-ports-bad-v4-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-bad-v4-ok <<<"$out"
}

check_undo_closes() {
  local out
  apply_config "$(main_parts), Part { ports: [Port { number: 8130 }] }" "" || return
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
[[ -f /run/current-system/agos/ports4 && -f /run/current-system/agos/ports6 ]] || miss "missing agos/ports4 or agos/ports6"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8130 "" WHO 0.8 >/dev/null 2>&1 || miss "8130 v4 did not open"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::1 8130 "" WHO 0.8 >/dev/null 2>&1 || miss "8130 v6 did not open"
((${#errs[@]} == 0)) || exit 1
echo agos-ports-open-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-open-ok <<<"$out" || return 1

  undo_within 1 || return
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8130 "" WHO 0.6 >/dev/null 2>&1; then
  miss "8130 v4 stayed open after undo"
fi
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::1 8130 "" WHO 0.6 >/dev/null 2>&1; then
  miss "8130 v6 stayed open after undo"
fi
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8090 "" WHO 0.8 >/dev/null 2>&1 || miss "8090 v4 did not stay open after undo"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::1 8090 "" WHO 0.8 >/dev/null 2>&1 || miss "8090 v6 did not stay open after undo"
((${#errs[@]} == 0)) || exit 1
echo agos-ports-undo-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-undo-ok <<<"$out"
}

check_open_conn_stays() {
  local out
  # Base generation has only 8090; next generation adds host port 8130 and root Podman port 8110.
  apply_config "Part { ports: [Port { number: 8090 }] }" "" || return
  apply_config "Part { ports: [Port { number: 8090 }, Port { number: 8110 }, Port { number: 8130 }] }" "" || return

  # Require ports4/ports6 and agos-forward before opening connections.
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
[[ -f /run/current-system/agos/ports4 && -f /run/current-system/agos/ports6 ]] || miss "missing agos/ports4 or agos/ports6"
if iptables -S agos-forward >/dev/null 2>&1; then
  :
else
  miss "iptables is missing chain agos-forward"
fi
rm -f /run/agos-conn-host.log /run/agos-conn-ctr.log /run/agos-conn.go
cat >/run/agos-conn-client.py <<'PY'
import os, socket, sys, time
port = int(sys.argv[1])
s = socket.create_connection(("192.0.2.1", port), timeout=2)
s.settimeout(5)
s.sendall(b"WHO\n")
print("before=" + s.recv(1024).decode().strip(), flush=True)
deadline = time.monotonic() + 30
while not os.path.exists("/run/agos-conn.go"):
    if time.monotonic() > deadline:
        raise TimeoutError("go flag never appeared")
    time.sleep(0.05)
s.sendall(b"WHO\n")
print("after=" + s.recv(1024).decode().strip(), flush=True)
s.close()
PY
setsid ip netns exec ns2 "$py" /run/agos-conn-client.py 8130 >/run/agos-conn-host.log 2>&1 </dev/null &
echo $! >/run/agos-conn-host.pid
setsid ip netns exec ns2 "$py" /run/agos-conn-client.py 8110 >/run/agos-conn-ctr.log 2>&1 </dev/null &
echo $! >/run/agos-conn-ctr.pid
timeout 5 bash -c 'until grep -q "^before=" /run/agos-conn-host.log && grep -q "^before=" /run/agos-conn-ctr.log; do sleep 0.05; done' || {
  miss "persistent connections did not establish: host=$(cat /run/agos-conn-host.log) ctr=$(cat /run/agos-conn-ctr.log)"
}
((${#errs[@]} == 0)) || {
  touch /run/agos-conn.go
  kill "$(</run/agos-conn-host.pid)" "$(</run/agos-conn-ctr.pid)" 2>/dev/null || true
  exit 1
}
echo agos-ports-conn-started
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-conn-started <<<"$out" || return 1

  # Close both 8130 (agos-ports) and 8110 (agos-forward) via agos undo.
  in_vm agos undo || {
    in_vm 'sudo touch /run/agos-conn.go' >/dev/null 2>&1 || true
    return 1
  }

  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
for port in 8130 8110; do
  if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 "$port" "" WHO 0.6 >/dev/null 2>&1; then
    miss "new connection to $port succeeded after agos undo"
  fi
done
touch /run/agos-conn.go
for pidfile in /run/agos-conn-host.pid /run/agos-conn-ctr.pid; do
  pid=$(<"$pidfile")
  timeout 5 bash -c "while kill -0 $pid 2>/dev/null; do sleep 0.05; done" || {
    miss "client pid $pid did not exit"
    kill "$pid" 2>/dev/null || true
  }
done
host_log=$(</run/agos-conn-host.log)
ctr_log=$(</run/agos-conn-ctr.log)
echo "host: $(tr '\n' ' ' <<<"$host_log")"
echo "ctr:  $(tr '\n' ' ' <<<"$ctr_log")"
grep -qx 'before=t8130:192.0.2.2' <<<"$host_log" || miss "host conn missing before=t8130:192.0.2.2"
grep -qx 'after=t8130:192.0.2.2' <<<"$host_log" || miss "host conn dropped after undo"
grep -qE '^before=t8110:' <<<"$ctr_log" || miss "root Podman conn missing before=t8110:*"
grep -qE '^after=t8110:' <<<"$ctr_log" || miss "root Podman conn dropped after undo"
rm -f /run/agos-conn.go /run/agos-conn-host.pid /run/agos-conn-ctr.pid /run/agos-conn-host.log /run/agos-conn-ctr.log /run/agos-conn-client.py
((${#errs[@]} == 0)) || exit 1
echo agos-ports-conn-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-conn-ok <<<"$out"
}

check_service_network_deny() {
  local svcs='
Service { name: "net-no", run: "exec sleep infinity", more: "[Service]\nIPAddressDeny=any\n" },
Service { name: "net-sub", run: "exec sleep infinity", more: "[Service]\nIPAddressDeny=192.0.2.0/24\n" },
Service { name: "net-yes", run: "exec sleep infinity" }
'
  apply_config "" "$svcs" || return
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
try_conn() { # UNIT HOST PORT
  local pid cg
  pid=$(systemctl show -P MainPID "$1")
  [[ -n $pid && $pid -gt 0 ]] || { echo "$1 not running"; return 2; }
  cg=$(<"/proc/$pid/cgroup")
  [[ $cg == *"/$1.service"* ]] || { echo "$1 pid $pid in unexpected cgroup: $cg"; return 2; }
  nsenter -t "$pid" -c -n -- "$py" /run/agos-port-probe.py tcp-cli "$2" "$3" "" WHO 1.0
}
# Opposite first: net-yes reaches ns2 (v4, v6) and ns3 (v4).
try_conn net-yes 192.0.2.2 443 | grep -q '^t443:' || miss "net-yes could not reach 192.0.2.2:443"
try_conn net-yes 2001:db8:1::2 443 | grep -q '^t443:' || miss "net-yes could not reach [2001:db8:1::2]:443"
try_conn net-yes 198.51.100.2 443 | grep -q '^t443:' || miss "net-yes could not reach 198.51.100.2:443"
# IPAddressDeny=any blocks v4, v6, and ns3.
if try_conn net-no 192.0.2.2 443 >/dev/null 2>&1; then miss "net-no reached 192.0.2.2:443"; fi
if try_conn net-no 2001:db8:1::2 443 >/dev/null 2>&1; then miss "net-no reached [2001:db8:1::2]:443"; fi
if try_conn net-no 198.51.100.2 443 >/dev/null 2>&1; then miss "net-no reached 198.51.100.2:443"; fi
# IPAddressDeny=192.0.2.0/24 blocks ns2 but allows ns3.
if try_conn net-sub 192.0.2.2 443 >/dev/null 2>&1; then miss "net-sub reached denied 192.0.2.2:443"; fi
try_conn net-sub 198.51.100.2 443 | grep -q '^t443:' || miss "net-sub could not reach allowed 198.51.100.2:443"
((${#errs[@]} == 0)) || exit 1
echo agos-ports-svc-deny-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-svc-deny-ok <<<"$out"
}

check_person_network_deny() {
  local out before_pid before_out status=0 restore_rc=0
  in_vm 'sudo systemctl stop agos-agent-sess >/dev/null 2>&1 || true; sudo systemctl reset-failed agos-agent-sess >/dev/null 2>&1 || true; systemd-run --quiet --user --unit=agos-agent-sess sleep infinity </dev/null' || return
  before_pid=$(in_vm 'systemctl --user show -P MainPID agos-agent-sess') || return
  [[ -n $before_pid && $before_pid -gt 0 ]] || { echo "agent session PID=$before_pid"; return 1; }

  before_out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
cg=\$(<"/proc/$before_pid/cgroup")
[[ \$cg == *"/user-1000.slice/"* ]] || { echo "agent session pid $before_pid not in user-1000.slice: \$cg"; exit 1; }
nsenter -t $before_pid -c -n -- "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 1.0 | grep -q '^t443:'
nsenter -t $before_pid -c -n -- "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::2 443 "" WHO 1.0 | grep -q '^t443:'
runuser -u agent -- "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 1.0 | grep -q '^t443:'
echo before-ok
EOF
) || { echo "$before_out"; return 1; }
  grep -qx before-ok <<<"$before_out" || { echo "$before_out"; return 1; }

  if apply_config "" 'Service { name: "user-1000.slice", run: "", more: "[Slice]\nIPAddressDeny=any\n" }'; then
    out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
errs=()
miss() { errs+=("\$1"); echo "MISS: \$1"; }
runtime=/run/user/\$(id -u agent)
after_pid=\$(runuser -u agent -- env XDG_RUNTIME_DIR="\$runtime" systemctl --user show -P MainPID agos-agent-sess) || after_pid=""
[[ \$after_pid == $before_pid ]] || miss "agent session PID changed: before=$before_pid after=\$after_pid"
if nsenter -t $before_pid -c -n -- "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 0.8 >/dev/null 2>&1; then
  miss "open agent session still reached 192.0.2.2:443"
fi
if nsenter -t $before_pid -c -n -- "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::2 443 "" WHO 0.8 >/dev/null 2>&1; then
  miss "open agent session still reached [2001:db8:1::2]:443"
fi
if runuser -u agent -- "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 0.8 >/dev/null 2>&1; then
  miss "new agent command still reached 192.0.2.2:443"
fi
if runuser -u agent -- "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::2 443 "" WHO 0.8 >/dev/null 2>&1; then
  miss "new agent command still reached [2001:db8:1::2]:443"
fi
# Opposite: root outside user-1000.slice still reaches both IPv4 and IPv6.
systemd-run --quiet --pipe --wait -- "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 1.0 | grep -q '^t443:' ||
  miss "root outside user-1000.slice could not reach 192.0.2.2:443"
systemd-run --quiet --pipe --wait -- "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::2 443 "" WHO 1.0 | grep -q '^t443:' ||
  miss "root outside user-1000.slice could not reach [2001:db8:1::2]:443"
((\${#errs[@]} == 0)) || exit 1
echo agos-ports-person-deny-ok
EOF
) || status=1
    echo "$out"
    ((status != 0)) || grep -qx agos-ports-person-deny-ok <<<"$out" || status=1
  else
    status=1
  fi

  # Restore user-1000.slice and verify agent network returns.
  apply_config "" "" || restore_rc=1
  if ((restore_rc == 0)); then
    remote_bash <<'EOF' | grep -q '^t443:' || restore_rc=1
py=$(</run/agos-python3)
runuser -u agent -- "$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 443 "" WHO 1.0
EOF
  fi
  in_vm 'systemctl --user stop agos-agent-sess >/dev/null 2>&1 || true' || true
  ((status == 0 && restore_rc == 0))
}

check_undo_to_legacy_ports() {
  local out
  apply_config 'Part { ports: [Port { number: 8130 }] }' "" || return
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
current=$(realpath /run/current-system)
[[ -f $current/agos/ports4 && -f $current/agos/ports6 ]] || miss "current system lacks agos/ports4 and agos/ports6"

old=$(mktemp -d)
cleanup() { chmod -R u+w "$old" 2>/dev/null || true; rm -rf "$old"; }
trap cleanup EXIT
tar -C /run/current-system --exclude=./agos/live --exclude=./agos/ports4 --exclude=./agos/ports6 -c . | tar -C "$old" -x
chmod -R u+w "$old/agos"
rm -f "$old/agos/ports"
cat >"$old/agos/ports" <<'R'
*filter
:agos-ports - [0:0]
-A agos-ports -p tcp --dport 22 -j ACCEPT
-A agos-ports -p tcp --dport 8090 -j ACCEPT
COMMIT
R
legacy=$(nix store add "$old")
agos-activate "$legacy"
agos-activate "$current"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8130 "" WHO 0.8 | grep -q '^t8130:'
agos undo
[[ /run/current-system -ef $legacy ]] || miss "undo did not restore the legacy system"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8090 "" WHO 0.8 >/dev/null 2>&1 || miss "legacy agos/ports did not open 8090 v4"
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::1 8090 "" WHO 0.8 >/dev/null 2>&1 || miss "legacy agos/ports did not open 8090 v6"
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8130 "" WHO 0.6 >/dev/null 2>&1; then
  miss "8130 stayed open on legacy system"
fi
for tbl in iptables ip6tables; do
  fwd=$("$tbl" -S agos-forward 2>/dev/null || echo missing)
  [[ $fwd == "-N agos-forward" ]] || miss "legacy agos/ports left $tbl agos-forward as: $fwd"
done
((${#errs[@]} == 0)) || exit 1
echo agos-ports-legacy-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-legacy-ok <<<"$out"
}

tests() {
  setup_env
  setup_containers
  expect - "agos-check refuses an unlistening single UDP port and allows ranges" check_udp_and_range_listener_checks
  expect - "wrong IPv4-only ports4 leaves both IPv4 and IPv6 lists unchanged" check_bad_ipv4_leaves_both
  expect - "undo closes a newly opened port for IPv4 and IPv6" check_undo_closes
  expect - "an open connection stays when its port closes via undo (host and root Podman)" check_open_conn_stays
  expect - "service with IPAddressDeny loses network next to one with network" check_service_network_deny
  expect - "user-1000.slice IPAddressDeny=any cuts open agent session and new commands" check_person_network_deny
  expect - "undo to a system that has only agos/ports loads it and empties agos-forward" check_undo_to_legacy_ports
  expect U5 "all checks of listeners, wrong lists, undo and isolation passed" expect_u5
}
