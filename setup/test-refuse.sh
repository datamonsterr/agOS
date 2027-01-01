#!/bin/sh
# S1.3: a bad config fails, says what to fix, and leaves generated/fleet.json alone. And one run of
# dev/check shows every failure. Works on a copy.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# Its copies of the config go away with the rest.
export XDG_CACHE_HOME="$work/cache"
copy() { cp -r "$repo/workspace.blood" "$repo/config" "$repo/schema" "$repo/compose" "$repo/generated" "$repo/setup" "$repo/nix" "$1"; }
refuse() {
  rm -rf "$work/r" && mkdir "$work/r"
  copy "$work/r"
  sed -i "$2" "$work/r/config/machines.blood"
  if cmp -s "$repo/config/machines.blood" "$work/r/config/machines.blood"; then
    echo "FAIL $1: the test changed nothing" >&2; exit 1
  fi
  if "$work/r/setup/generate.sh" >"$work/out" 2>&1; then
    echo "FAIL $1: the config was accepted" >&2; exit 1
  fi
  cmp "$repo/generated/fleet.json" "$work/r/generated/fleet.json"
  [ "$(grep -cE "$3" "$work/out")" = "${4:-1}" ] || { echo "FAIL $1: another error:" >&2; cat "$work/out" >&2; exit 1; }
  echo "ok   $1"
}
refuse "wrong type" 's/watchdog_secs: 0/watchdog_secs: "0"/' type_mismatch
refuse "agent machine without an SSH key" 's/role: .Test/role: .Agent/' 'machine "vm": add a key'
refuse "both problems of one machine" 's/open_ports: \[\]/open_ports: [22]/; s/agent_memory_percent: 80/agent_memory_percent: 99/' 'port 22 .*|agent_memory_percent is 99' 2
refuse "port 22" 's/open_ports: \[\]/open_ports: [22]/' 'machine "vm": port 22'

# Two broken things in one run
mkdir "$work/two"
tar -C "$repo" -c --exclude=./.git --exclude=./.agos --exclude=./docs/node_modules --exclude=./docs/dist . | tar -C "$work/two" -x
# The tests themselves run beside this one already. Here only the two broken things count, and that both are reported.
for test in "$work"/two/setup/test-*.sh; do printf '#!/bin/sh\nexit 0\n' >"$test"; done
for test in "$work"/two/installer/test_*.py; do : >"$test"; done
echo '[]' >"$work/two/generated/fleet.json"
echo 'exit $unquoted' >>"$work/two/setup/blood.sh"
AGOS_NO_NESTING=1 "$work/two/dev/check" config >"$work/out" 2>&1 && { echo "FAIL two failures: the check passed" >&2; exit 1; }
for name in generated-json shellcheck; do
  grep -qE "^FAIL .*$name" "$work/out" || { echo "FAIL two failures: $name is not reported" >&2; cat "$work/out" >&2; exit 1; }
done
echo "ok   one run shows both failures"
# Many problems of one kind do not hide another one.
for _ in $(seq 70); do echo 'exit $unquoted' >>"$work/two/dev/why"; done
AGOS_NO_NESTING=1 "$work/two/dev/check" config >"$work/out" 2>&1 && { echo "FAIL many failures: the check passed" >&2; exit 1; }
log=$(grep -oE 'more lines in .*/shellcheck$' "$work/out" | cut -d' ' -f4)
for name in dev/why setup/blood.sh; do
  grep -q "$name" "$work/two/$log" || { echo "FAIL many failures: $name is not in \"$log\"" >&2; cat "$work/out" >&2; exit 1; }
done
echo "ok   a long failure is complete in its log"
