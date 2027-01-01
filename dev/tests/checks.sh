# shellcheck shell=bash disable=SC2154
# Two agents check two copies of the repository at the same time, and each sees its own code.
# shellcheck source=dev/tests/copy.bash
. dev/tests/copy.bash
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
  expect S1.5 "two copies, two checks" each_check_reports_its_own_code
  rm -rf "$copy" "$copy-good"
}
