# shellcheck shell=bash disable=SC2034,SC2154
# Without a default route it goes back. When only the internet and another machine are away, a good change stays.
# dev/vm runs this.
# shellcheck source=dev/tests/guard-others.sh
. dev/tests/guard-others.sh
builds=()

# This computer is in the same network as the VM, and sees nothing of it. Each login from here would give the change more
# time, so it does not ask.
no_way_out() {
  local before
  trusted
  before=$(system)
  config "$(root route "sleep 5; ip route del default")"
  applied "$short"
  [[ $(system) != "$before" ]] || return
  sleep $((short + 20))
  as_before "$before" && in_vm 'for i in $(seq 20); do ip -4 route show default | grep . && exit; sleep 0.5; done; exit 1' &&
    went_back | tee -a /dev/stderr | grep "there is no default route for IPv4"
}
second_is_off() {
  local now
  trusted
  with_second "$(root good "true")"
  applied "$short"
  now=$(system)
  in_vm 'sudo grep -q "\"second\"" /run/agos-guard/trial.json' || { echo "the second machine was not asked"; return 1; }
  later "systemctl stop second; iptables -I OUTPUT -o eth0 ! -d $(router)/24 -j REJECT" && sleep 2
  in_vm '! ssh -n -o BatchMode=yes -o ConnectTimeout=1 second true && sudo iptables -C OUTPUT -o eth0 ! -d '"$(router)"'/24 -j REJECT' || { echo "they are not away"; return 1; }
  sleep $((short * 2 + 10))
  in_vm 'sudo journalctl -q -b -o cat -t sshd -t sshd-session --since=-20s | grep "^Accepted .* 198.51.100.2 "' && stays "$now"
}

tests() {
  apply . >/dev/null
  # First, while the config has no other machine.
  expect S5.1 "the default route is gone: back in 90 s" whole no_way_out
  start_again
  there_are_two
  expect S5.1 "a change stays when the other machine and the internet are away" whole second_is_off
  timed "no way out"
}
