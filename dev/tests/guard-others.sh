# shellcheck shell=bash disable=SC2034,SC2154
# The other machines of a config decide whether somebody can log in. dev/vm runs this.
# shellcheck source=dev/tests/guard.sh
. dev/tests/guard.sh
builds=()

# A second machine: a network of its own with its own SSH server, and the key that agents have on both.
second_machine() {
  in_vm 'bash -se' <<'SH'
mkdir -p -m 700 .ssh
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
for _ in $(seq 50); do ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new second true 2>/dev/null && break; sleep 0.2; done
ssh -n -o BatchMode=yes second 'ssh -n -o BatchMode=yes -o StrictHostKeyChecking=accept-new agent@192.0.2.1 echo both ways'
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
  trusted
  before=$(system)
  with_second "$(root wall "sleep 5; iptables -I INPUT -i in0 -p tcp --dport 22 -j DROP")"
  applied "$short"
  in_vm 'cat >look' <<'SH'
last=$SECONDS lost=
while ((SECONDS < 150)); do
  # A login that has begun when the rule comes would wait for ever.
  if timeout 5 ssh -n -o BatchMode=yes -o ConnectTimeout=2 second ssh -o BatchMode=yes -o ConnectTimeout=2 agent@192.0.2.1 true; then
    [[ -z $lost ]] || { echo $((SECONDS - last)); exit; }
    last=$SECONDS
  else lost=1; fi
  sleep 1
done
echo never
SH
  in_vm 'systemd-run --quiet --user --unit=look --property=StandardOutput=file:/home/agent/looked --property=StandardError=journal --setenv=PATH="$PATH" bash look'
  sleep $((short + 40))
  { for _ in {1..10}; do in_vm test -s looked && break; sleep 2; done; in_vm cat looked; } >"$state/looked"
  echo "--    the other machine could not log in for $(<"$state/looked") s"
  in_vm 'sudo journalctl -q -b -o short-monotonic -t agos-guard | tail -n 15'
  [[ $(<"$state/looked") =~ ^[0-9]+$ ]] && (($(<"$state/looked") <= 90)) && as_before "$before"
}
# Nobody can log in then, and that is what the config asks for. We stay in with one connection, which sshd does not end.
ssh_is_off_on_purpose() {
  trusted
  config ""
  sed -i '0,/ssh_keys:/s//ssh: false, ssh_keys:/' "$try/config/machines.blood"
  tar -C "$try" -c workspace.blood config schema compose | in_vm 'rm -rf agos && mkdir agos && tar -C agos -xm' || return
  in_vm "bash -s -- $short" <<'SH'
before=$(readlink /run/current-system) failed=0
said=$(sudo AGOS_GUARD_WAIT="$1" agos-apply agos/config 2>&1 </dev/null) || failed=1
echo "$said"
grep -q "turns SSH off" <<<"$said" || failed=1
now=$(readlink /run/current-system)
sleep $(($1 + 12))
echo "sshd: $(systemctl is-active sshd). live $(readlink /run/current-system), it was $now, and before $before"
[[ $now != "$before" && $(readlink /run/current-system) == "$now" && $(systemctl is-active sshd) == inactive ]] || failed=1
agos undo </dev/null
[[ $(readlink /run/current-system) == "$before" ]] && systemctl is-active sshd || failed=1
sudo journalctl -q -b -o short-monotonic -t agos-guard | tail -n 12
exit "$failed"
SH
}
# A file that sshd takes, and that refuses every key. Nobody can see that before the switch.
sshd_refuses_keys() {
  local before text
  trusted
  before=$(system)
  config ""
  text=$({ in_vm cat /etc/ssh/sshd_config; echo "PubkeyAcceptedAlgorithms ecdsa-sha2-nistp521"; } | jq -Rs .) || return
  cat >>"$try/config/mine.blood" <<BLOOD
pub fn files() -> Vec<File> { [File { path: "/etc/ssh/sshd_config", text: $text }] }
BLOOD
  sed -i '0,/services: services()/s//&, files: files()/' "$try/config/machines.blood"
  applied "$short" &
  job=$!
  comes_back 90 || { wait "$job"; return 1; }
  wait "$job"
  sshd_starts && as_before "$before" && went_back | tee -a /dev/stderr | grep -q " went back to $before: " &&
    in_vm '! sudo "$(readlink "/proc/$(systemctl show -P MainPID sshd)/exe")" -T | grep -i "^pubkeyacceptedalgorithms ecdsa-sha2-nistp521$"'
}
there_are_two() {
  second_machine || { echo "FAIL S5.1  a second machine"; failed=1; }
  # Its name must be in the system that runs before the change.
  with_second ""
  apply "$try" >/dev/null
}
tests() {
  apply . >/dev/null
  there_are_two
  expect S5.1 "another machine cannot log in, and this one can: back in 90 s" whole second_cannot_log_in
  start_again
  expect S5.1 "a new file for sshd refuses every key: back in 90 s" whole sshd_refuses_keys
  start_again
  expect - "a change that turns SSH off stays" whole ssh_is_off_on_purpose
  timed "ask another machine"
}
