# shellcheck shell=bash disable=SC2034,SC2154
# Two agents in two copies of the repository work at the same time, and each sees its own code.
copy=$state/copy
in_copy() { (cd "$copy" && "$@"); }
make_copy() { # FOLDER
  rm -rf "$1"
  mkdir "$1"
  # There may be no Git here, see dev/remote.
  tar -c --exclude=./.git --exclude=./.agos --exclude=./docs/node_modules --exclude=./docs/dist . | tar -x -C "$1"
}
each_vm_runs_its_own_code() {
  make_copy "$copy"
  (cd "$copy" && sed -i '0,/open_ports: \[.*\]/s//open_ports: [4242]/' config/machines.blood && setup/generate.sh)
  in_copy dev/vm >"$state/copy.log" 2>&1 &
  local theirs=$!
  dev/vm || return
  wait "$theirs" || { cat "$state/copy.log"; return 1; }
  in_copy dev/vm ssh 'sudo iptables -S | grep -w 4242' && ! in_vm 'sudo iptables -S | grep -w 4242'
}
# QEMU can end before its launcher, and then the next VM may get its port. Here the file says so at once.
only_its_own_vm_gets_a_command() {
  local folder pid since session port before status=0
  folder=$(in_copy dev/vm state)
  running && before=$(in_vm readlink /run/current-system) || return
  cp "$folder/process" "$state/process.copy"
  sed -i "s/[0-9]*$/$port/" "$folder/process"
  if in_copy dev/vm ssh true; then echo "ssh reached the other VM"; status=1; fi
  if in_copy dev/vm edit; then echo "edit changed the other VM"; status=1; fi
  cp "$state/process.copy" "$folder/process"
  in_copy dev/vm ssh true && [[ $(in_vm readlink /run/current-system) == "$before" ]] && return "$status"
}
# "dev/vm" after an edit of Nix code: a new base system, and not only the config.
base_edit_is_live() {
  sed -i '$i\  environment.etc."agos/edit".text = "new";' "$copy/nix/machine.nix"
  live_in_copy 'grep new /etc/agos/edit'
}
# The system that runs does not know this setting yet.
new_setting_is_live() {
  sed -i 's/^    pub watchdog_secs: u64$/&\n    pub test_setting: u64 = 0/' "$copy/schema/machine.blood"
  sed -i '0,/watchdog_secs: .*/s//&\n            test_setting: 1/' "$copy/config/machines.blood"
  live_in_copy 'grep test_setting /run/current-system/agos/config/machines.blood'
}
live_in_copy() { # COMMAND IN ITS VM
  { in_copy dev/vm && in_copy dev/vm ssh "$1"; } >"$state/copy.log" 2>&1 || { cat "$state/copy.log"; return 1; }
  sed -n 's/^ok   S1.2 /--    /p' "$state/copy.log" | grep .
}
each_check_reports_its_own_code() {
  # Two copies, because the results of a check in this folder count for dev/goals.
  make_copy "$copy-good"
  make_copy "$copy"
  sed -i '0,/open_ports: \[.*\]/s//open_ports: [22]/' "$copy/config/machines.blood"
  export AGOS_NO_NESTING=1
  (cd "$copy" && ! dev/check config) >"$state/copy.log" 2>&1 &
  local theirs=$!
  (cd "$copy-good" && dev/check config) || return
  wait "$theirs" && grep -E 'port 22|22 ' "$state/copy.log"
}

tests() {
  expect S1.5 "two copies, two VMs" each_vm_runs_its_own_code
  expect S1.5 "another VM on its port gets no command" only_its_own_vm_gets_a_command
  expect S1.2 "an edit of the base system is live" base_edit_is_live
  expect S1.2 "a new setting is live" new_setting_is_live
  expect S1.5 "two copies, two checks" each_check_reports_its_own_code
  in_copy dev/vm down
  rm -rf "$copy" "$copy-good"
}
