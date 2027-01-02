# shellcheck shell=bash disable=SC2154
# udev rules and on-demand services for devices and D-Bus.
# shellcheck source=dev/tests/files.bash
. dev/tests/files.bash

u4_udev_hand_rule_and_refusals() {
  local base_count before marker
  base_count=$(in_vm 'ls -1 /etc/udev/rules.d | wc -l') || return
  in_vm 'printf "# hand\n" | sudo tee /etc/udev/rules.d/80-agos-hand.rules >/dev/null' || return
  config_files 'Part { files: [File { path: "/etc/udev/rules.d/90-agos-mode.rules", text: "# ours\n", mode: "0644" }] }' || return
  in_vm 'test -e /etc/udev/rules.d/90-agos-mode.rules && test -e /etc/udev/rules.d/80-agos-hand.rules' || return
  undo_within 1 || return
  in_vm "test -e /etc/udev/rules.d/80-agos-hand.rules &&
    ! test -e /etc/udev/rules.d/90-agos-mode.rules &&
    test -e /etc/udev/rules.d/00-path.rules &&
    test -e /etc/udev/rules.d/73-seat-late.rules &&
    [[ \$(ls -1 /etc/udev/rules.d | grep -vx '80-agos-hand.rules' | wc -l) == $base_count ]]" || return
  in_vm 'sudo rm -f /etc/udev/rules.d/80-agos-hand.rules' || return
  before=$(system) || return
  for path in /etc/sudoers.d/99-agos /etc/pam.d/agos /etc/systemd/system/agos.service /etc/systemd/user/agos.service /etc/ssh/authorized_keys.d/agent /etc/agos/x /etc/udev/hwdb.d/99-agos.hwdb /etc/fonts/2.11/99-agos.conf /etc/fonts/conf.d/00-agos-fonts.conf; do
    ! config_files "Part { files: [File { path: \"$path\", text: \"x\\n\" }] }" >/dev/null 2>&1 || return
  done
  marker="PRIVATE ""KEY-----"
  ! config_files "Part { files: [File { path: \"/etc/agos-file-test/key\", text: \"${marker}\n\", mode: \"0600\" }] }" >"$state/refused" 2>&1 || return
  ! grep -qF "$marker" "$state/refused" && [[ $(system) == "$before" ]] || return
  config_files 'Part { files: [File { path: "/etc/systemd/network/90-agos-note.conf", text: "# ok\n" }] }'
}

u18_uaccess_and_on_demand_wants() {
  local rule wants svc
  in_vm 'sudo modprobe loop && sudo udevadm settle --timeout=5 &&
    test -e /dev/loop0 && test -e /dev/loop1 && ! test -r /dev/loop0 && ! test -r /dev/loop1' || return
  # A block device gets a change event during undo. Its normal base rule is add-only.
  config_files 'Part { files: [File { path: "/etc/udev/rules.d/98-agos-reset.rules", text: "KERNEL==\"loop0\", GROUP=\"disk\", MODE=\"0660\"\n" }] }' || return
  rule=$(loop_rule)
  wants='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agosdev0", TAG+="systemd", ENV{SYSTEMD_WANTS}+="dev-seen.service"'
  svc='Service { name: "dev-seen", run: "echo seen >> seen; exec sleep infinity", when: .OnDemand }'
  in_vm 'sudo ip link del agosdev0 2>/dev/null || true' || return
  config_files "Part { services: [$svc], files: [File { path: \"/etc/udev/rules.d/99-agos-loop.rules\", text: $(blood_str "$rule"$'\n') }, File { path: \"/etc/udev/rules.d/99-agos-wants.rules\", text: $(blood_str "$wants"$'\n') }] }" || return
  in_vm 'grep -qF "TAG==\"uaccess\", GROUP=\"users\"" /etc/udev/rules.d/* &&
    test -r /dev/loop0 &&
    ! test -r /dev/loop1 &&
    [[ $(systemctl show -P ActiveState dev-seen.service) == inactive ]] &&
    [[ $(systemctl show -P ExecMainStartTimestampMonotonic dev-seen.service) == 0 ]] && ! sudo test -e /var/lib/dev-seen/seen &&
    sudo ip link add agosdev0 type dummy &&
    for _ in $(seq 1 50); do [[ $(systemctl show -P ExecMainStartTimestampMonotonic dev-seen.service) -gt 0 ]] && break; sleep 0.1; done &&
    [[ $(systemctl show -P ExecMainStartTimestampMonotonic dev-seen.service) -gt 0 ]] &&
    sudo test -s /var/lib/dev-seen/seen' || return
  in_vm 'sudo ip link del agosdev0; sudo modprobe -r dummy 2>/dev/null || true' || return
  undo_within 1 || return
  in_vm '! test -r /dev/loop0'
}

u2_device_part() {
  local wants svc
  wants='ACTION=="add", SUBSYSTEM=="net", KERNEL=="agosu2", TAG+="systemd", ENV{SYSTEMD_WANTS}+="u2-dev.service"'
  svc='Service { name: "u2-dev", run: "echo triggered >> hit; exec sleep infinity", when: .OnDemand }'
  in_vm 'sudo ip link del agosu2 2>/dev/null || true' || return
  config_files "Part { services: [$svc], files: [File { path: \"/etc/udev/rules.d/99-agos-u2.rules\", text: $(blood_str "$wants"$'\n') }] }" || return
  in_vm '[[ $(systemctl show -P ActiveState u2-dev.service) == inactive && $(systemctl show -P ExecMainStartTimestampMonotonic u2-dev.service) == 0 ]] &&
    ! sudo test -e /var/lib/u2-dev/hit &&
    sudo ip link add agosu2 type dummy &&
    for _ in $(seq 1 50); do [[ $(systemctl show -P ExecMainStartTimestampMonotonic u2-dev.service) -gt 0 ]] && break; sleep 0.1; done &&
    [[ $(systemctl show -P ExecMainStartTimestampMonotonic u2-dev.service) -gt 0 ]] &&
    sudo test -s /var/lib/u2-dev/hit' || return
  in_vm 'sudo ip link del agosu2; sudo modprobe -r dummy 2>/dev/null || true'
}

# As in update.sh, give the disposable VM one extra package in its index.
package_rules() (
  local service
  in_vm 'bash -se' <<'SH' | grep -Fx installed || return
sudo modprobe loop
test -e /dev/loop1 && ! test -r /dev/loop1 || exit 1
pkg=$(mktemp -d)
mkdir -p "$pkg"/{etc,lib}/udev/rules.d "$pkg"/share/dbus-1/{system.d,system-services}
echo 'KERNEL=="loop1", ENV{AGOS_LOOP}="yes"' >"$pkg/lib/udev/rules.d/91-agos-package.rules"
echo 'KERNEL=="loop1", ENV{AGOS_LOOP}=="yes", GROUP="users", MODE="0660"' >"$pkg/etc/udev/rules.d/92-agos-package.rules"
cat >"$pkg/lib/udev/rules.d/94-agos-optional.rules" <<'RULES'
KERNEL=="agos-unused", RUN+="/nonexistent/agos-package-tool arg"
KERNEL=="agos-unused", PROGRAM=="/nonexistent/agos-package-tool"
KERNEL=="agos-unused", RUN+="$env{REMOVE_CMD}"
KERNEL=="agos-unused", RUN+="%E{AGOS_CMD}"
RULES
echo 'AGOS_UNKNOWN=="value"' >"$pkg/etc/udev/rules.d/95-agos-bad.rules"
cat >"$pkg/share/dbus-1/system.d/org.agos.Live.conf" <<'XML'
<busconfig>
  <policy user="agent"><allow own="org.agos.Live"/></policy>
  <policy context="default"><allow send_destination="org.agos.Live"/></policy>
</busconfig>
XML
cat >"$pkg/share/dbus-1/system-services/org.agos.Live.service" <<'SERVICE'
[D-BUS Service]
Name=org.agos.Live
User=agent
Exec=/run/current-system/sw/bin/false
SystemdService=onbus.service
SERVICE
path=$(nix store add "$pkg")
index=$(realpath /run/current-system/agos/packages)
{ cat "$index"; printf 'agos-test-device\t%s\t\n' "$path"; } | LC_ALL=C sort >test-index
sudo mount --bind test-index "$index"
echo installed
SH
  trap 'in_vm '\''sudo umount "$(realpath /run/current-system/agos/packages)"'\''' EXIT
  service='Service { name: "onbus", when: .OnDemand, run: "exec /run/current-system/sw/bin/dbus-test-tool echo --system --name=org.agos.Live" }'
  config_files "Part { packages: [\"agos-test-device\"], services: [$service], files: [File { path: \"/etc/udev/rules.d/93-agos-local.rules\", text: \"KERNEL==\\\"loop0\\\", GROUP=\\\"disk\\\"\n\" }] }" 2>&1 | tee "$state/rules" || return
  [[ $(grep -Fc 'udev cannot run /nonexistent/agos-package-tool' "$state/rules") == 1 ]] &&
    grep -Fq '95-agos-bad.rules' "$state/rules" &&
    ! grep -Eq 'cannot run .*(REMOVE_CMD|AGOS_CMD)' "$state/rules" || return
  in_vm 'test -r /dev/loop1 && ! test -r /dev/loop0 && test -e /etc/udev/rules.d/93-agos-local.rules'
)

bus_call_starts_service() {
  in_vm '[[ $(systemctl show -P ActiveState onbus) == inactive && $(systemctl show -P ExecMainStartTimestampMonotonic onbus) == 0 ]] &&
    busctl --system --timeout=5 call org.agos.Live / org.freedesktop.DBus.Peer Ping &&
    systemctl is-active onbus.service' || return
  config_files "" || return
  in_vm '! test -e /etc/udev/rules.d/91-agos-package.rules &&
    ! test -e /etc/udev/rules.d/92-agos-package.rules &&
    ! busctl --system --activatable list | grep -q org.agos.Live'
}

u2_dbus_broken_xml_goes_back() {
  local good bad before
  good='<busconfig><policy context="default"><allow send_destination="org.agos.Test"/></policy></busconfig>'
  bad='<busconfig><policy context="default"><unclosed></busconfig>'
  config_files "Part { files: [File { path: \"/etc/dbus-1/system.d/org.agos.Test.conf\", text: $(blood_str "$good"$'\n') }] }" || return
  before=$(system) || return
  [[ -n $before ]] || return
  ! config_files "Part { files: [File { path: \"/etc/dbus-1/system.d/org.agos.Test.conf\", text: $(blood_str "$bad"$'\n') }] }" >"$state/refused" 2>&1 || return
  grep -q "so this machine is back on $before" "$state/refused" || { cat "$state/refused"; return 1; }
  [[ $(system) == "$before" ]] && in_vm 'grep -qF "org.agos.Test" /etc/dbus-1/system.d/org.agos.Test.conf && ! grep -qF "unclosed" /etc/dbus-1/system.d/org.agos.Test.conf' || return
  config_files "" || return
  in_vm '! test -e /etc/dbus-1/system.d/org.agos.Test.conf'
}

hanging_rule_does_not_hold_lock() {
  local rule start elapsed before
  rule='ACTION=="add|change", SUBSYSTEM=="net", KERNEL=="agoshang0", IMPORT{program}="/bin/sh -c '\''sleep 30'\''"'
  in_vm 'sudo ip link del agoshang0 2>/dev/null || true; sudo modprobe -r dummy 2>/dev/null || true' || return
  in_vm 'sudo ip link add agoshang0 type dummy' || return
  before=$(system) || return
  start=$SECONDS
  ! config_files "Part { files: [File { path: \"/etc/udev/rules.d/99-agos-hang.rules\", text: $(blood_str "$rule"$'\n') }] }" >"$state/hang.out" 2>&1 || return
  elapsed=$((SECONDS - start))
  in_vm 'sudo ip link del agoshang0 2>/dev/null || true; sudo modprobe -r dummy 2>/dev/null || true' || return
  echo "--    timeout and rollback: $elapsed s"
  grep -q "so this machine is back on $before" "$state/hang.out" || { cat "$state/hang.out"; return 1; }
  ((elapsed >= 8 && elapsed < 25)) && [[ $(system) == "$before" ]] &&
    in_vm 'sudo flock -n /run/agos-activate.lock true && ! test -e /etc/udev/rules.d/99-agos-hang.rules'
}

tests() {
  expect U4 "a rule with a mode and one by hand keep all base rules after undo, and reserved paths stay refused" u4_udev_hand_rule_and_refusals
  expect U18 "a udev rule gives the agent a device with uaccess and starts an OnDemand service via SYSTEMD_WANTS" u18_uaccess_and_on_demand_wants
  expect U2 "a device starts an OnDemand service only when it appears" u2_device_part
  expect U18 "package rules beside a local rule give the agent a device" package_rules
  expect U2 "a D-Bus call starts the package's inactive service and removal stops activation" bus_call_starts_service
  expect U2 "a D-Bus policy with broken XML goes back" u2_dbus_broken_xml_goes_back
  expect - "a hanging udev rule does not hold the lock forever" hanging_rule_does_not_hold_lock
}
