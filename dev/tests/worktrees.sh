# shellcheck shell=bash disable=SC2034,SC2154
# Two agents in two copies of the repository work at the same time, and each sees its own code.
copy=$state-copy
make_copy() { # FOLDER
  rm -rf "$1"
  mkdir "$1"
  cp -r flake.nix flake.lock blood-toolchain.json version.txt workspace.blood boxes config schema compose core generated installer nix setup dev .shellcheckrc "$1"
}
each_vm_runs_its_own_code() {
  make_copy "$copy"
  (cd "$copy" && sed -i '0,/open_ports: \[.*\]/s//open_ports: [4242]/' config/machines.blood && setup/generate.sh)
  (cd "$copy" && dev/vm) >"$state/copy.log" 2>&1 &
  local theirs=$!
  dev/vm || return
  wait "$theirs" || { cat "$state/copy.log"; return 1; }
  (cd "$copy" && dev/vm ssh 'sudo iptables -S | grep -w 4242') && ! in_vm 'sudo iptables -S | grep -w 4242'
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
  expect S1.5 "two copies, two checks" each_check_reports_its_own_code
  (cd "$copy" && dev/vm down)
  rm -rf "$copy" "$copy-good"
}
