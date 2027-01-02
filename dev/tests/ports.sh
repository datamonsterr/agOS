# shellcheck shell=bash
# Ports (U5): what the rules let in. TCP/UDP, ranges, interface/address rules, Podman forwarding, OnConnect forwards,
# reload and restart. ports-changes.sh has the rest. dev/vm runs this.
# shellcheck source=dev/tests/ports.bash
. dev/tests/ports.bash

check_podman_closed_before_open() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
ctr_ip=$(</run/agos-ctr-root-ip)
failed=0
for port in 8110 8111 8114 8115; do
  if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 "$port" "" WHO 0.6 >/dev/null 2>&1; then
    echo "FAIL: published podman port $port was open before config opened it"
    failed=1
  fi
done
podman exec agos-ctr-root "$py" /probe.py tcp-cli 192.0.2.2 443 "" WHO 2.0 </dev/null >/dev/null 2>&1 || {
  echo "FAIL: root container could not reach 192.0.2.2:443 before opening ports"
  failed=1
}
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli "$ctr_ip" 8112 "" WHO 0.6 >/dev/null 2>&1; then
  echo "FAIL: unpublished root container port $ctr_ip:8112 is reachable without agos-forward"
  failed=1
fi
((failed == 0)) || exit 1
echo agos-ports-podman-closed-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-podman-closed-ok <<<"$out"
}

check_rule_matrix() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }

for f in /run/current-system/agos/ports4 /run/current-system/agos/ports6; do
  if [[ -f $f ]]; then
    grep -qx ':agos-ports - \[0:0\]' "$f" || miss "$f missing :agos-ports chain"
    grep -qx ':agos-forward - \[0:0\]' "$f" || miss "$f missing :agos-forward chain"
  else
    miss "missing $f"
  fi
done
if [[ -f /run/current-system/agos/ports4 ]]; then
  if grep -q '2001:db8:' /run/current-system/agos/ports4; then
    miss "agos/ports4 contains IPv6 address rule"
  fi
fi
if [[ -f /run/current-system/agos/ports6 ]]; then
  if grep -qE '192\.0\.2\.|198\.51\.100\.' /run/current-system/agos/ports6; then
    miss "agos/ports6 contains IPv4 address rule"
  fi
fi
if [[ -f /run/current-system/agos/live ]]; then
  ports_lines=$(grep -c '^ports ' /run/current-system/agos/live || true)
  [[ $ports_lines == 1 ]] || miss "agos/live has $ports_lines 'ports' lines (want 1)"
else
  miss "missing /run/current-system/agos/live"
fi

# Wait for independent drops together. A broken probe must not count as a closed port.
probes=()
wait_probes() {
  local pid
  for pid in "${probes[@]}"; do wait "$pid" || errs+=("$pid"); done
  probes=()
}
probe() { # PROTOCOL EXPECT(open|closed) NS HOST PORT SRC LABEL
  local proto=$1 want=$2 ns=$3 host=$4 port=$5 src=$6 label=$7 out rc=0
  (
    out=$(ip netns exec "$ns" "$py" /run/agos-port-probe.py "$proto-cli" "$host" "$port" "$src" WHO 0.8 2>&1 | tail -n 1) || rc=$?
    if [[ $want == open && $rc == 0 && $out == "${proto:0:1}$port:"* ]]; then exit 0; fi
    if [[ $want == closed && $rc != 0 && $out == TimeoutError:* ]]; then exit 0; fi
    echo "MISS: $label: want $want, got rc=$rc out=$out"
    exit 1
  ) &
  probes+=("$!")
  if ((${#probes[@]} == 6)); then wait_probes; fi
}
probe_tcp() { probe tcp "$@"; }
probe_udp() { probe udp "$@"; }

# Closed controls.
probe_tcp closed ns2 192.0.2.1 8091 "" "control closed v4 8091 ns2"
probe_tcp closed ns3 198.51.100.1 8091 "" "control closed v4 8091 ns3"
probe_tcp closed ns2 2001:db8:1::1 8091 "" "control closed v6 8091 ns2"
probe_tcp closed ns3 2001:db8:2::1 8091 "" "control closed v6 8091 ns3"
probe_udp closed ns2 192.0.2.1 8096 "" "control closed udp v4 8096 ns2"
probe_udp closed ns2 2001:db8:1::1 8096 "" "control closed udp v6 8096 ns2"

# Open to all (v4 + v6, ns2 + ns3).
probe_tcp open ns2 192.0.2.1 8090 "" "open-all v4 8090 ns2"
probe_tcp open ns3 198.51.100.1 8090 "" "open-all v4 8090 ns3"
probe_tcp open ns2 2001:db8:1::1 8090 "" "open-all v6 8090 ns2"
probe_tcp open ns3 2001:db8:2::1 8090 "" "open-all v6 8090 ns3"

# Only from one address (v4 + v6).
probe_tcp open ns2 192.0.2.1 8092 192.0.2.2 "from-addr v4 8092 allowed 192.0.2.2"
probe_tcp closed ns2 192.0.2.1 8092 192.0.2.3 "from-addr v4 8092 blocked 192.0.2.3"
probe_tcp closed ns3 198.51.100.1 8092 198.51.100.2 "from-addr v4 8092 blocked ns3"
probe_tcp open ns2 2001:db8:1::1 8092 2001:db8:1::2 "from-addr v6 8092 allowed 2001:db8:1::2"
probe_tcp closed ns2 2001:db8:1::1 8092 2001:db8:1::3 "from-addr v6 8092 blocked 2001:db8:1::3"
probe_tcp closed ns3 2001:db8:2::1 8092 2001:db8:2::2 "from-addr v6 8092 blocked ns3"

# Only from CIDR (v4 + v6).
probe_tcp open ns3 198.51.100.1 8093 "" "from-cidr v4 8093 allowed ns3"
probe_tcp closed ns2 192.0.2.1 8093 "" "from-cidr v4 8093 blocked ns2"
probe_tcp open ns3 2001:db8:2::1 8093 "" "from-cidr v6 8093 allowed ns3"
probe_tcp closed ns2 2001:db8:1::1 8093 "" "from-cidr v6 8093 blocked ns2"

# Only on one interface (p1 allowed, p2 blocked; v4 + v6).
probe_tcp open ns2 192.0.2.1 8094 "" "from-iface p1 v4 8094 allowed ns2"
probe_tcp closed ns3 198.51.100.1 8094 "" "from-iface p1 v4 8094 blocked ns3"
probe_tcp open ns2 2001:db8:1::1 8094 "" "from-iface p1 v6 8094 allowed ns2"
probe_tcp closed ns3 2001:db8:2::1 8094 "" "from-iface p1 v6 8094 blocked ns3"

# UDP (v4 + v6).
probe_udp open ns2 192.0.2.1 8095 "" "udp v4 8095 ns2"
probe_udp open ns3 198.51.100.1 8095 "" "udp v4 8095 ns3"
probe_udp open ns2 2001:db8:1::1 8095 "" "udp v6 8095 ns2"
probe_udp open ns3 2001:db8:2::1 8095 "" "udp v6 8095 ns3"

# Port range TCP & UDP (v4 + v6), plus outside-range closed controls.
for p in 8100 8102; do
  probe_tcp open ns2 192.0.2.1 "$p" "" "range tcp v4 $p"
  probe_tcp open ns2 2001:db8:1::1 "$p" "" "range tcp v6 $p"
done
probe_tcp closed ns2 192.0.2.1 8103 "" "range tcp v4 outside 8103"
probe_tcp closed ns2 2001:db8:1::1 8103 "" "range tcp v6 outside 8103"
for p in 8105 8107; do
  probe_udp open ns2 192.0.2.1 "$p" "" "range udp v4 $p"
  probe_udp open ns2 2001:db8:1::1 "$p" "" "range udp v6 $p"
done
probe_udp closed ns2 192.0.2.1 8108 "" "range udp v4 outside 8108"
probe_udp closed ns2 2001:db8:1::1 8108 "" "range udp v6 outside 8108"

wait_probes
((${#errs[@]} == 0)) || exit 1
echo agos-ports-matrix-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-matrix-ok <<<"$out"
}

check_podman_ports() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(</run/agos-python3)
ctr_ip=$(</run/agos-ctr-root-ip)
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }

for tbl in iptables ip6tables; do
  if fwd_chain=$("$tbl" -S agos-forward 2>/dev/null); then
    fwd=$("$tbl" -S FORWARD)
    [[ $(grep -c ' -o podman+ -j agos-forward$' <<<"$fwd" || true) == 1 ]] || miss "$tbl FORWARD missing single -o podman+ jump to agos-forward"
    [[ $(grep -c ' --ctstate DNAT -j agos-forward$' <<<"$fwd" || true) == 1 ]] || miss "$tbl FORWARD missing single DNAT jump to agos-forward"
    grep -qxF -- '-A agos-forward -i podman+ -j RETURN' <<<"$fwd_chain" || miss "$tbl agos-forward missing -i podman+ RETURN"
    grep -qxF -- '-A agos-forward -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN' <<<"$fwd_chain" || miss "$tbl agos-forward missing RELATED,ESTABLISHED RETURN"
    grep -qxF -- '-A agos-forward -p tcp -m conntrack --ctstate DNAT --ctorigdstport 8090 -j RETURN' <<<"$fwd_chain" || miss "$tbl agos-forward missing 8090 rule"
    grep -qxF -- '-A agos-forward -j DROP' <<<"$fwd_chain" || miss "$tbl agos-forward missing final DROP"
  else
    miss "$tbl is missing chain agos-forward"
  fi
done
if v4_fwd=$(iptables -S agos-forward 2>/dev/null); then
  grep -qxF -- '-A agos-forward -s 192.0.2.2/32 -p tcp -m conntrack --ctstate DNAT --ctorigdstport 8114 -j RETURN' <<<"$v4_fwd" ||
    miss "iptables agos-forward missing -s 192.0.2.2/32 rule for 8114"
  grep -qxF -- '-A agos-forward -i p1 -p tcp -m conntrack --ctstate DNAT --ctorigdstport 8115 -j RETURN' <<<"$v4_fwd" ||
    miss "iptables agos-forward missing -i p1 rule for 8115"
fi

# Published port of root (8110) and agent (8111) open to all.
for ns_host in "ns2:192.0.2.1" "ns3:198.51.100.1"; do
  ns=${ns_host%%:*} host=${ns_host#*:}
  ip netns exec "$ns" "$py" /run/agos-port-probe.py tcp-cli "$host" 8110 "" WHO 1.0 >/dev/null 2>&1 ||
    miss "published root podman port 8110 is closed from $ns"
  ip netns exec "$ns" "$py" /run/agos-port-probe.py tcp-cli "$host" 8111 "" WHO 1.0 >/dev/null 2>&1 ||
    miss "published agent podman port 8111 is closed from $ns"
done

# Published root port 8114 only from 192.0.2.2.
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8114 192.0.2.2 WHO 1.0 >/dev/null 2>&1 ||
  miss "published root podman port 8114 is closed from allowed 192.0.2.2"
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8114 192.0.2.3 WHO 0.8 >/dev/null 2>&1; then
  miss "published root podman port 8114 is open from blocked 192.0.2.3"
fi
if ip netns exec ns3 "$py" /run/agos-port-probe.py tcp-cli 198.51.100.1 8114 198.51.100.2 WHO 0.8 >/dev/null 2>&1; then
  miss "published root podman port 8114 is open from blocked ns3"
fi

# Published root port 8115 only on interface p1.
ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli 192.0.2.1 8115 "" WHO 1.0 >/dev/null 2>&1 ||
  miss "published root podman port 8115 is closed on allowed interface p1"
if ip netns exec ns3 "$py" /run/agos-port-probe.py tcp-cli 198.51.100.1 8115 "" WHO 0.8 >/dev/null 2>&1; then
  miss "published root podman port 8115 is open on blocked interface p2"
fi

# Unpublished container port (8112) over direct route must stay closed.
if ip netns exec ns2 "$py" /run/agos-port-probe.py tcp-cli "$ctr_ip" 8112 "" WHO 0.8 >/dev/null 2>&1; then
  miss "unpublished container port $ctr_ip:8112 is reachable from ns2 over route"
fi

# Container still reaches port 443 outside.
podman exec agos-ctr-root "$py" /probe.py tcp-cli 192.0.2.2 443 "" WHO 2.0 </dev/null >/dev/null 2>&1 ||
  miss "root container cannot reach 192.0.2.2:443 outside"

((${#errs[@]} == 0)) || exit 1
echo agos-ports-podman-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-podman-ok <<<"$out"
}

check_forward_services() {
  local ctr_ip pod_gw out svcs apply_rc=0 apply_out
  ctr_ip=$(in_vm cat /run/agos-ctr-root-ip) || return
  pod_gw=$(in_vm cat /run/agos-podman-gw) || return
  svcs="
Service { name: \"fwd-addr\", run: \"\", when: .OnConnect { to: \"192.0.2.2:8097\" }, ports: [Port { number: 8120 }] },
Service { name: \"fwd-addr6\", run: \"\", when: .OnConnect { to: \"[2001:db8:1::2]:8097\" }, ports: [Port { number: 8122 }] },
Service { name: \"fwd-ctr\", run: \"\", when: .OnConnect { to: \"$ctr_ip:8112\" }, ports: [Port { number: 8121 }] },
Service { name: \"fwd-udp\", run: \"exec socat -T 5 UDP4-LISTEN:8123,reuseaddr,fork UDP4:192.0.2.2:8099\", packages: [\"socat\"], ports: [Port { number: 8123, udp: true }] },
Service { name: \"fwd-udp6\", run: \"exec socat -T 5 UDP6-LISTEN:8124,reuseaddr,fork UDP6:[2001:db8:1::2]:8099\", packages: [\"socat\"], ports: [Port { number: 8124, udp: true }] }
"
  apply_out=$(apply_config "$(main_parts)" "$svcs" 2>&1) || apply_rc=$?
  ((apply_rc == 0)) || echo "MISS: apply with OnConnect ports failed (rc=$apply_rc): $(tail -n 5 <<<"$apply_out")"

  out=$(remote_bash 2>&1 <<EOF
py=\$(</run/agos-python3)
ctr_ip=$ctr_ip
pod_gw=$pod_gw
errs=()
miss() { errs+=("\$1"); echo "MISS: \$1"; }

# The host routes between two networks independently of the port forwarders.
echo 1 >/proc/sys/net/ipv4/ip_forward
echo 1 >/proc/sys/net/ipv6/conf/all/forwarding
ip -n ns3 route replace 192.0.2.0/24 via 198.51.100.1
ip -n ns3 -6 route replace 2001:db8:1::/64 via 2001:db8:2::1
"\$py" /run/agos-port-probe.py udp-cli 2001:db8:1::2 8099 "" WHO 0.8 | grep -qx 'u8099:2001:db8:1::1' ||
  miss "setup: IPv6 UDP target did not answer the host"
ip netns exec ns2 "\$py" /run/agos-port-probe.py tcp-cli 192.0.2.2 8098 "" WHO 0.8 >/dev/null 2>&1 ||
  miss "setup: ns2 target port 8098 is not listening on IPv4"
ip netns exec ns2 "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:1::2 8098 "" WHO 0.8 >/dev/null 2>&1 ||
  miss "setup: ns2 target port 8098 is not listening on IPv6"

r=\$(ip netns exec ns3 "\$py" /run/agos-port-probe.py tcp-cli 198.51.100.1 8120 "" WHO 1.0 2>&1 | tail -n 1) || r="ERR:\$r"
[[ \$r == "t8097:192.0.2.1" ]] || miss "fwd-addr v4 got '\$r' (want t8097:192.0.2.1)"

r=\$(ip netns exec ns3 "\$py" /run/agos-port-probe.py tcp-cli 2001:db8:2::1 8122 "" WHO 1.0 2>&1 | tail -n 1) || r="ERR:\$r"
[[ \$r == "t8097:2001:db8:1::1" ]] || miss "fwd-addr v6 got '\$r' (want t8097:2001:db8:1::1)"

r=\$(ip netns exec ns3 "\$py" /run/agos-port-probe.py tcp-cli 198.51.100.1 8121 "" WHO 1.0 2>&1 | tail -n 1) || r="ERR:\$r"
[[ \$r == "t8112:\$pod_gw" ]] || miss "fwd-ctr got '\$r' (want t8112:\$pod_gw)"

r=\$(ip netns exec ns3 "\$py" /run/agos-port-probe.py udp-cli 198.51.100.1 8123 "" WHO 1.0 2>&1 | tail -n 1) || r="ERR:\$r"
[[ \$r == "u8099:192.0.2.1" ]] || miss "fwd-udp got '\$r' (want u8099:192.0.2.1)"

r=\$(ip netns exec ns3 "\$py" /run/agos-port-probe.py udp-cli 2001:db8:2::1 8124 "" WHO 1.0 2>&1 | tail -n 1) || r="ERR:\$r"
[[ \$r == "u8099:2001:db8:1::1" ]] || miss "fwd-udp6 got '\$r' (want u8099:2001:db8:1::1)"
ip netns exec ns3 "\$py" /run/agos-port-probe.py udp-sessions 198.51.100.1 8123 || miss "IPv4 UDP sessions"
ip netns exec ns3 "\$py" /run/agos-port-probe.py udp-sessions 2001:db8:2::1 8124 || miss "IPv6 UDP sessions"

# Ordinary routing must still work. An unpublished container port stays closed.
for target in 192.0.2.2 2001:db8:1::2; do
  ip netns exec ns3 "\$py" /run/agos-port-probe.py tcp-cli "\$target" 8098 "" WHO 0.8 | grep -q '^t8098:' ||
    miss "routing between ns3 and \$target stopped"
done
if ip netns exec ns3 "\$py" /run/agos-port-probe.py tcp-cli "\$ctr_ip" 8113 "" WHO 0.6 >/dev/null 2>&1; then
  miss "container other port \$ctr_ip:8113 reachable from ns3"
fi

((\${#errs[@]} == 0)) || exit 1
echo agos-ports-fwd-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  [[ $apply_rc == 0 ]] && grep -qx agos-ports-fwd-ok <<<"$out"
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

check_reload_one_jump() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
errs=()
miss() { errs+=("$1"); echo "MISS: $1"; }
# Tailscale can put an allow rule ahead of our jumps. A reload must keep their order.
declare -A before=()
allow=(-i p2 -p tcp --dport 8115 -j ACCEPT)
for tbl in iptables ip6tables; do
  "$tbl" -I FORWARD "${allow[@]}"
  before[$tbl]=$("$tbl" -S FORWARD)
done
allowed() {
  ip netns exec ns3 "$(</run/agos-python3)" /run/agos-port-probe.py tcp-cli 198.51.100.1 8115 "" WHO 1.0 | grep -q '^t8115:'
}
allowed || miss "the allow rule did not open 8115 before reload"
systemctl reload firewall.service
systemctl reload firewall.service
allowed || miss "the allow rule no longer opens 8115 after reload"
for tbl in iptables ip6tables; do
  inp=$("$tbl" -S INPUT)
  fw=$("$tbl" -S nixos-fw)
  [[ $("$tbl" -S FORWARD) == "${before[$tbl]}" ]] || miss "$tbl reordered FORWARD on reload"
  "$tbl" -D FORWARD "${allow[@]}"
  [[ $(grep -c ' -j nixos-fw$' <<<"$inp" || true) == 1 ]] || miss "$tbl INPUT jump to nixos-fw count != 1"
  [[ $(grep -c ' -j agos-ports$' <<<"$fw" || true) == 1 ]] || miss "$tbl nixos-fw jump to agos-ports count != 1"
done
((${#errs[@]} == 0)) || exit 1
echo agos-ports-reload-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ports-reload-ok <<<"$out" || return 1
  check_podman_ports
}

check_survives_restart() {
  halt
  up "$(<"$state/vm")" || return
  setup_env || return
  setup_containers || return
  check_rule_matrix || return
  check_podman_ports
}

tests() {
  setup_env
  setup_containers
  expect - "published Podman ports are closed and container reaches 443 before opening" check_podman_closed_before_open
  expect - "apply the port rules" apply_config "$(main_parts)" ""
  expect - "open to all, from address/CIDR, from interface, UDP, range and IPv6" check_rule_matrix
  expect - "Podman root and agent published ports (with from) open, unpublished blocked, 443 reachable" check_podman_ports
  expect - "TCP and UDP forwards keep other routes working and unpublished container ports closed" check_forward_services
  expect - "apply the port rules without the forwards" apply_config "$(main_parts)" ""
  # Right before the reload, which notices a second jump that a refused list left in FORWARD.
  expect - "wrong IPv4-only ports4 leaves both IPv4 and IPv6 lists unchanged" check_bad_ipv4_leaves_both
  expect - "firewall reload keeps one jump per rule and preserves earlier allow rules" check_reload_one_jump
  expect - "all port and Podman rules survive a restart" check_survives_restart
  expect U5 "all checks of open ports, forwarding, wrong lists, reload and restart passed" expect_u5
}
