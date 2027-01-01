# shellcheck shell=bash disable=SC2154,SC2034
# A web service and a client outside the VM's firewall.
# shellcheck source=dev/tests/switch.bash
. dev/tests/switch.bash
page() { echo "web_page(8081, \"$1\")"; }
steady='Service { name: "steady", run: "sleep infinity" }'
clock='Service { name: "clock", run: "date >>times", when: .At { calendar: "*:*:0/1" }, user: .Own }'
# It always runs when the config drops it. systemd calls a job that it stopped "failed".
long='Service { name: "long", run: "sleep 1000", when: .At { calendar: "*:*:0/1" } }'
file='File { path: "/etc/app/app.conf", text: "100% \"$HOME\"\n" }'

config() { # PORTS FILES SERVICES, as lists in Blood
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn ports() -> Vec<u64> { [$1] }
pub fn files() -> Vec<File> { [${2//\$/\$\$}] }
pub fn services() -> Vec<Service> { [$3] }
EOF
  sed -i '0,/open_ports: .*/s//open_ports: ports(), files: files(), services: services()/' "$try/config/machines.blood"
  apply "$try"
}
# Says nothing, unless it fails. Then also what the services that failed said, because nobody can ask them later.
quiet_config() {
  if config "$@" >"$state/applied"; then return; fi
  cat "$state/applied"
  in_vm 'systemctl list-units --failed --plain --no-legend | while read -r unit _; do sudo journalctl -b -u "$unit" -n 8 --no-pager </dev/null; done'
  return 1
}
# From another network, because the firewall lets everything from the machine itself in.
make_outside() {
  in_vm 'sudo sh -c "ip netns add out && ip link add in0 type veth peer name out0 netns out &&
    ip addr add 192.0.2.1/24 dev in0 && ip link set in0 up &&
    ip -n out addr add 192.0.2.2/24 dev out0 && ip -n out link set out0 up"'
}
outside() { in_vm "sudo ip netns exec out curl -s --max-time 2 --retry 3 --retry-connrefused --retry-delay 1 http://192.0.2.1:$1"; }
# The firewall gives no answer at all, so one try is enough. "Refused" would mean that it is open.
closed() { in_vm "sudo ip netns exec out curl -s --max-time 1 http://192.0.2.1:$1; [[ \$? == 28 ]]"; }
