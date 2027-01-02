# shellcheck shell=bash disable=SC2154
# Socket, path, demand and timer triggers, including a timer missed while the VM was off.
# shellcheck source=dev/tests/switch.bash
. dev/tests/switch.bash
steady='Service { name: "steady", run: "exec sleep infinity" }'

make_outside() {
  in_vm 'sudo sh -c "ip netns add out && ip link add in0 type veth peer name out0 netns out &&
    ip addr add 192.0.2.1/24 dev in0 && ip link set in0 up &&
    ip -n out addr add 192.0.2.2/24 dev out0 && ip -n out link set out0 up"'
}
outside() { in_vm "sudo ip netns exec out curl -s --max-time 3 --retry 3 --retry-connrefused --retry-delay 1 http://192.0.2.1:$1"; }
closed() { in_vm "sudo ip netns exec out curl -s --max-time 1 http://192.0.2.1:$1; [[ \$? == 28 ]]"; }

on_connect_changed_and_removed() {
  local direct direct_v2 backend proxied
  direct='Service { name: "sock-direct", run: "exec python3 -c '\''import socket; s=socket.socket(fileno=3)\nwhile True:\n c,_=s.accept(); c.sendall(b\"HTTP/1.0 200 OK\\r\\nContent-Length: 6\\r\\n\\r\\ndirect\"); c.close()'\''", packages: ["python3"], when: .OnConnect {}, open_ports: [8095] }'
  direct_v2='Service { name: "sock-direct", run: "exec python3 -c '\''import socket; s=socket.socket(fileno=3)\nwhile True:\n c,_=s.accept(); c.sendall(b\"HTTP/1.0 200 OK\\r\\nContent-Length: 6\\r\\n\\r\\ndirect\"); c.close()'\''", packages: ["python3"], when: .OnConnect {}, open_ports: [8097] }'
  backend='Service { name: "sock-back", run: "exec python3 -c '\''import socket; s=socket.socket(); s.setsockopt(1,2,1); s.bind((\"127.0.0.1\",18096)); s.listen(8)\nwhile True:\n c,_=s.accept(); c.sendall(b\"HTTP/1.0 200 OK\\r\\nContent-Length: 7\\r\\n\\r\\nproxied\"); c.close()'\''", packages: ["python3"] }'
  # Empty run is allowed when OnConnect.to is set.
  proxied='Service { name: "sock-proxy", run: "", when: .OnConnect { to: "127.0.0.1:18096" }, open_ports: [8096] }'
  config_units "$direct, $backend, $proxied, $steady" || return
  in_vm 'systemctl is-active sock-direct.socket sock-proxy.socket &&
    ! systemctl is-active sock-direct.service && ! systemctl is-active sock-proxy.service' || { echo "sockets not active or services started before connect"; return 1; }
  [[ $(outside 8095) == direct ]] || { echo "direct socket did not answer on 8095"; return 1; }
  [[ $(outside 8096) == proxied ]] || { echo "proxied socket did not answer on 8096"; return 1; }
  { closed 18096 && closed 8097; } || { echo "internal or unused port is open"; return 1; }
  # Change the socket while sock-direct.service is running (systemctl restart x.socket alone fails).
  in_vm systemctl is-active sock-direct.service || { echo "sock-direct.service not running before socket change"; return 1; }
  config_units "$direct_v2, $backend, $proxied, $steady" || return
  closed 8095 || { echo "old socket port 8095 is still open"; return 1; }
  [[ $(outside 8097) == direct ]] || { echo "changed socket did not answer on 8097"; return 1; }
  # Remove the sockets and verify nothing is left behind.
  config_units "$steady" || return
  { closed 8096 && closed 8097; } || { echo "removed socket port still open"; return 1; }
  in_vm 'left=$(systemctl list-units --plain --no-legend --all "sock-*")
    [[ -z $left ]] || { echo "leftover socket units: $left"; exit 1; }'
}

proxy_waits_for_backend() {
  local svc
  svc='Service { name: "slowserver", run: "sleep 0.5; exec python3 -m http.server 18098 --bind 127.0.0.1 --directory /etc/agos", packages: ["python3"], when: .OnConnect { to: "127.0.0.1:18098" }, more: "[Socket]\nListenStream=/run/agos-front.sock\n" }'
  config_units "$steady, $svc" || return
  in_vm 'test -S /run/agos-front.sock && ! systemctl is-active slowserver &&
    curl -fsS --max-time 5 --unix-socket /run/agos-front.sock http://localhost/version | cmp - /etc/agos/version'
}

socket_file_removed() {
  in_vm test -S /run/agos-front.sock || return
  config_units "$steady" || return
  in_vm 'test ! -e /run/agos-front.sock && ! systemctl is-active slowserver'
}

on_change_coalesce_and_remove() {
  local watcher count
  in_vm 'sudo rm -rf /run/agos-watch && sudo install -d -m 1777 /run/agos-watch' || return
  watcher='Service { name: "watcher", run: "date +%s%N >> runs", when: .OnChange { path: "/run/agos-watch/flag" } }'
  config_units "$watcher, $steady" || return
  in_vm 'echo unrelated >/run/agos-watch/other && sleep 1 && ! sudo test -e /var/lib/watcher/runs' || { echo "watcher ran for an unrelated file"; return 1; }
  in_vm 'echo first >/run/agos-watch/flag && sleep 1 && sudo test -s /var/lib/watcher/runs' || { echo "watcher did not run when flag changed"; return 1; }
  in_vm 'sudo rm -f /var/lib/watcher/runs; for i in $(seq 1 20); do echo "$i" >/run/agos-watch/flag; done; sleep 2' || return
  count=$(in_vm 'sudo wc -l < /var/lib/watcher/runs') || return
  echo "--    OnChange 20 writes triggered $count runs"
  { [[ -n $count ]] && ((count >= 1 && count <= 2)); } || { echo "expected 1 or 2 runs, got $count"; return 1; }
  # Move the watch. A write to the old file must no longer trigger it.
  config_units "${watcher/\/flag/\/other}, $steady" || return
  in_vm 'sudo rm -f /var/lib/watcher/runs && echo old >/run/agos-watch/flag && sleep 1 &&
    ! sudo test -e /var/lib/watcher/runs && echo new >/run/agos-watch/other && sleep 1 &&
    sudo test -s /var/lib/watcher/runs' || { echo "change of watched path did not take effect"; return 1; }
  # Remove the path unit and verify nothing is left behind.
  config_units "$steady" || return
  in_vm 'left=$(systemctl list-units --plain --no-legend --all "watcher.*")
    [[ -z $left ]] || { echo "leftover path units: $left"; exit 1; }'
}

ondemand_does_not_start_until_asked() {
  local svc
  svc='Service { name: "ondemand", run: "echo asked >> ran", when: .OnDemand, more: "[Service]\nType=oneshot\n" }'
  config_units "$steady, $svc" || return
  in_vm 'systemctl cat ondemand.service >/dev/null &&
    ! systemctl is-active ondemand.service &&
    ! sudo test -e /var/lib/ondemand/ran &&
    ! grep -q "ondemand" /run/current-system/agos/services' || { echo "ondemand ran or was listed in agos/services before being asked"; return 1; }
  in_vm 'sudo systemctl start ondemand.service && [[ $(sudo wc -l < /var/lib/ondemand/ran) == 1 ]]' || { echo "ondemand did not run when started"; return 1; }
}

once_and_missed_timer_across_restart() {
  local now target target_cal once missed nomiss
  once='Service { name: "once", run: "echo once >> times", more: "[Service]\nType=oneshot\nRemainAfterExit=yes\nRestart=no\n" }'
  config_units "$steady, $once" || return
  in_vm '[[ $(sudo wc -l < /var/lib/once/times) == 1 ]] &&
    [[ $(systemctl show -P ActiveState once) == active ]] &&
    [[ $(systemctl show -P SubState once) == exited ]] &&
    [[ $(systemctl show -P Restart once) == no ]]' || { echo "once did not run cleanly once"; return 1; }
  # An unchanged apply must not re-run the oneshot.
  config_units "$steady, $once" || return
  in_vm '[[ $(sudo wc -l < /var/lib/once/times) == 1 ]]' || { echo "unchanged apply re-ran once"; return 1; }

  # Schedule both timers ahead of VM UTC clock, halt before they fire, boot after they pass.
  now=$(in_vm date -u +%s) || return
  target=$((now + 15))
  target_cal=$(date -u -d "@$target" '+%Y-%m-%d %H:%M:%S')
  missed="Service { name: \"missed\", run: \"echo ran >> ran\", when: .At { calendar: \"$target_cal\" } }"
  nomiss="Service { name: \"nomiss\", run: \"echo ran >> ran\", when: .At { calendar: \"$target_cal\" }, more: \"[Timer]\\nPersistent=false\\n\" }"
  config_units "$steady, $once, $missed, $nomiss" || return
  in_vm '! sudo test -e /var/lib/missed/ran && ! sudo test -e /var/lib/nomiss/ran' || { echo "timer ran before halt"; return 1; }

  # halt cuts the power. Keep the first boot's evidence and the timer stamp on disk.
  in_vm '[[ $(sudo wc -l < /var/lib/once/times) == 1 ]] && sudo sync -f /var/lib/once/times' || return
  now=$(in_vm date -u +%s) || return
  ((now < target)) || { echo "timer time already reached before halt (now=$now, target=$target)"; return 1; }
  halt
  while (($(date -u +%s) < target + 2)); do sleep 0.5; done
  up "$(<"$state/vm")" && make_outside || return

  in_vm 'set -eu
    agos-check
    once_n=$(sudo test -e /var/lib/once/times && sudo sh -c "wc -l < /var/lib/once/times" || echo missing)
    missed_n=$(sudo test -e /var/lib/missed/ran && sudo sh -c "wc -l < /var/lib/missed/ran" || echo missing)
    nomiss_n=$(sudo test -e /var/lib/nomiss/ran && sudo sh -c "wc -l < /var/lib/nomiss/ran" || echo absent)
    if [[ $once_n != 2 || $missed_n != 1 || $nomiss_n != absent ]]; then
      echo "unexpected state after restart: once=$once_n (want 2), missed=$missed_n (want 1), nomiss=$nomiss_n (want absent)"
      exit 1
    fi' || return 1
  # Opposite: RemainAfterExit=no fails agos-check.
  ! config_units "$steady, Service { name: \"once\", run: \"echo once >> times\", more: \"[Service]\\nType=oneshot\\nRemainAfterExit=no\\nRestart=no\\n\" }" >/dev/null 2>&1 || { echo "RemainAfterExit=no was accepted"; return 1; }
}

tests() {
  make_outside
  config_units "" >/dev/null
  expect U2 "OnConnect starts, changes while running, proxies, and goes away" on_connect_changed_and_removed
  expect - "a proxy waits for its backend on the first connection" proxy_waits_for_backend
  expect - "removing the socket removes its file too" socket_file_removed
  expect U2 "OnChange runs on change, coalesces bursts, and goes away" on_change_coalesce_and_remove
  expect U2 "OnDemand does not start until asked for" ondemand_does_not_start_until_asked
  expect U3 "a timer missed while the VM was off runs once, and Persistent=false does not" once_and_missed_timer_across_restart
}
