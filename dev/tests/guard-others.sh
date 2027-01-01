# shellcheck shell=bash disable=SC2034,SC2154
# The other machines of a config decide whether somebody can log in, and a good change stays when the router, the
# internet or another machine is away. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=()

# A second machine: a network of its own with its own SSH server, and the key that agents have on both.
second_machine() {
  in_vm 'bash -se' <<'SH'
ssh-keygen -q -t ed25519 -N "" -f .ssh/id_ed25519
cat .ssh/id_ed25519.pub >>.ssh/authorized_keys
printf 'Host second\n  HostName 192.0.2.2\n' >.ssh/config
chmod 600 .ssh/authorized_keys .ssh/config
sudo sh -e <<'ROOT'
ip netns add second
ip link add in0 type veth peer name out0 netns second
ip addr add 192.0.2.1/24 dev in0
ip link set in0 up
ip -n second addr add 192.0.2.2/24 dev out0
ip -n second link set out0 up
systemd-run --quiet --unit=second -p KillMode=control-group ip netns exec second "$(readlink "/proc/$(systemctl show -P MainPID sshd)/exe")" -D -e -f /etc/ssh/sshd_config
ROOT
for _ in $(seq 50); do ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new second true 2>/dev/null && break; sleep 0.2; done
ssh -o BatchMode=yes second 'ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new agent@192.0.2.1 echo both ways'
SH
}
# The same machine once more in the config, with another name.
with_second() { # SERVICES
  config "$1"
  sed -n '/^        Machine {/,/^        },/p' "$try/config/machines.blood" | sed 's/"vm"/"second"/; s/services: services()/services: []/' >"$state/second"
  sed -i "/^        },/r $state/second" "$try/config/machines.blood"
}
# This computer must stay away meanwhile: a login from it would show that somebody can log in.
second_cannot_log_in() {
  local before
  before=$(system)
  with_second "$(root wall "sleep 5; iptables -I INPUT -i in0 -p tcp --dport 22 -j DROP")"
  applied "$short"
  in_vm 'cat >look' <<'SH'
last=$SECONDS lost=
while ((SECONDS < 150)); do
  if ssh -o BatchMode=yes -o ConnectTimeout=2 second ssh -o BatchMode=yes -o ConnectTimeout=2 agent@192.0.2.1 true; then
    [[ -z $lost ]] || { echo $((SECONDS - last)); exit; }
    last=$SECONDS
  else lost=1; fi
  sleep 1
done
echo never
SH
  in_vm 'systemd-run --quiet --user --unit=look --property=StandardOutput=file:/home/agent/looked --setenv=PATH="$PATH" bash look'
  sleep $((short + 40))
  in_vm cat looked | tee "$state/looked"
  [[ $(<"$state/looked") =~ ^[0-9]+$ ]] && (($(<"$state/looked") <= 90)) && as_before "$before"
}
router() { in_vm ip -4 route show default | sed -n "1s/.* via \([^ ]*\) .*/\1/p"; }
stays() { # SYSTEM
  in_vm 'sudo agos-guard; sudo journalctl -q -b -o cat -t agos-guard | tail -n 20'
  echo "live $(system), and it was $1"
  [[ $(system) == "$1" && $(default) == "$1" ]]
}
second_is_off() {
  local now
  with_second "$(root good "true")"
  applied "$short"
  now=$(system)
  in_vm 'sudo grep -q "\"second\"" /var/lib/agos/trial.json' || { echo "the second machine was not asked"; return 1; }
  in_vm "sudo systemd-run --quiet --collect sh -c 'systemctl stop second; iptables -I OUTPUT -o eth0 ! -d $(router)/24 -j REJECT'"
  sleep $((short * 2 + 10))
  in_vm 'sudo journalctl -q -b -o cat -t sshd -t sshd-session --since=-20s | grep "^Accepted .* 198.51.100.2 "' && stays "$now"
}
# The router has another address for 40 s, so nothing gets in or out.
router_starts_again() {
  local now
  config "$(root other "true")"
  tar -C "$try" -c workspace.blood config schema compose | in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm && agos apply agos/config' || return
  now=$(system)
  in_vm "sudo systemd-run --quiet --collect sh -c 'sleep 1; ip neigh replace $(router) lladdr 02:00:00:00:00:99 nud permanent dev eth0; sleep 40; ip neigh del $(router) dev eth0'"
  sleep 3
  ! timeout 4 "$0" ssh true || { echo "the router was not away"; return 1; }
  comes_back 60 && ((gone >= 30)) && stays "$now"
}

tests() {
  apply . >/dev/null
  second_machine || { echo "FAIL S5.1  a second machine"; failed=1; }
  # Its name must be in the system that runs before the change.
  with_second ""
  apply "$try" >/dev/null
  expect S5.1 "another machine cannot log in, and this one can: back in 90 s" second_cannot_log_in
  expect S5.1 "a change stays when the other machine and the internet are away" second_is_off
  expect S5.1 "a change stays when the router is away for 40 s" router_starts_again
  timed "ask another machine"
}
