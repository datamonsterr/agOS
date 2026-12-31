# shellcheck shell=bash disable=SC2034,SC2154
# A broken agos/ports leaves the firewall closed after a restart, with SSH still open. dev/vm runs this.
builds=()

make_outside() {
  in_vm 'sudo sh -c "ip netns add out && ip link add in0 type veth peer name out0 netns out &&
    ip addr add 192.0.2.1/24 dev in0 && ip link set in0 up &&
    ip -n out addr add 192.0.2.2/24 dev out0 && ip -n out link set out0 up"'
}
closed() { in_vm "sudo ip netns exec out curl -s --max-time 1 http://192.0.2.1:$1; [[ \$? == 28 ]]"; }

# Clones the running system into a new store path whose agos/ports fails iptables-restore.
# The valid rule before the broken one proves a failed load does not open it either.
boot_broken_ports() {
  local bad
  bad=$(in_vm 'sudo bash -se' <<'EOF'
orig=$(readlink -f /run/current-system)
tmp=$(mktemp -d -p /tmp agos-sys.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
cp -a "$orig/." "$tmp/"
chmod u+w "$tmp" "$tmp/agos"
cp --remove-destination "$(readlink -f "$orig/init")" "$tmp/init"
cp --remove-destination "$(readlink -f "$orig/activate")" "$tmp/activate"
chmod 755 "$tmp/init" "$tmp/activate"
python3 - "$tmp/init" "$tmp/activate" <<'PY'
import re, sys

init_path, act_path = sys.argv[1], sys.argv[2]

init = open(init_path).read()
init, n1 = re.subn(r"^systemConfig=.*\n", "", init, count=1, flags=re.M)
init, n2 = re.subn(
    r"^(export HOME=/root PATH=.*)$",
    r'\1\nsystemConfig=$(readlink -f "${0%/*}")',
    init,
    count=1,
    flags=re.M,
)
assert n1 == 1 and n2 == 1, (n1, n2)
open(init_path, "w").write(init)

act = open(act_path).read()
act, n3 = re.subn(
    r'ln -sfn "\$\(readlink -f "\$systemConfig"\)" /run/current-system',
    'ln -sfn "$(readlink -f "${0%/*}")" /run/current-system',
    act,
    count=1,
)
assert n3 == 1, n3
open(act_path, "w").write(act)
PY
rm -f "$tmp/agos/ports"
cat >"$tmp/agos/ports" <<'PORTS'
*filter
:agos-ports - [0:0]
-A agos-ports -p tcp --dport 8090 -j ACCEPT
-A agos-ports -m owner --uid-owner no-such-user -j ACCEPT
COMMIT
PORTS
bad=$(nix-store --add "$tmp")
nix-env -p /nix/var/nix/profiles/system --set "$bad" >/dev/null
echo "$bad"
EOF
)
  [[ $bad == /nix/store/* ]] || return
  halt
  up "$(<"$state/vm")"
  [[ $(in_vm readlink -f /run/current-system) == "$bad" ]]
}

broken_ports_stays_closed() {
  boot_broken_ports || return
  make_outside || return
  in_vm 'sudo grep -q no-such-user /run/current-system/agos/ports &&
    systemctl is-active firewall &&
    sudo iptables -C INPUT -j nixos-fw &&
    sudo ip6tables -C INPUT -j nixos-fw &&
    systemd-run --quiet --user --unit=agos-fw-test python3 -m http.server 8090 --directory /etc/agos &&
    curl -fsS --max-time 2 --retry 5 --retry-connrefused --retry-delay 0.2 http://127.0.0.1:8090/version >/dev/null &&
    sudo ip netns exec out timeout 3 bash -c "exec 3<>/dev/tcp/192.0.2.1/22; read -r line <&3; [[ \$line == SSH-* ]]"' || return
  closed 8090
}

tests() {
  expect - "a broken agos/ports leaves only SSH open after a restart" broken_ports_stays_closed
}
