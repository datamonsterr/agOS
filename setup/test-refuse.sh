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

# Three broken things in one run: two with many lines, and then one with few. Only one run, because it is all of
# dev/check again, and the longest part of it.
mkdir "$work/two"
tar -C "$repo" -c --exclude=./.git --exclude=./.agos --exclude=./docs/node_modules --exclude=./docs/dist . | tar -C "$work/two" -x
echo '[]' >"$work/two/generated/fleet.json"
echo 'exit $unquoted' >>"$work/two/setup/blood.sh"
for _ in $(seq 70); do echo 'exit $unquoted' >>"$work/two/dev/why"; done
echo 'exit $unquoted' >>"$work/two/nix/shell/bashrc"
AGOS_NO_NESTING=1 "$work/two/dev/check" config >"$work/out" 2>&1 && { echo "FAIL three failures: the check passed" >&2; exit 1; }
for name in generated-json shellcheck shellcheck-agos; do
  grep -qE "^FAIL .* $name\$" "$work/out" || { echo "FAIL three failures: $name is not reported" >&2; cat "$work/out" >&2; exit 1; }
done
grep -q '^ .*nix/shell/bashrc:' "$work/out" || { echo "FAIL three failures: the short one does not say where" >&2; cat "$work/out" >&2; exit 1; }
echo "ok   one run shows all three failures"
# Many problems of one kind do not hide another one.
log=$(grep -oE 'more lines in .*/shellcheck$' "$work/out" | cut -d' ' -f4)
for name in dev/why setup/blood.sh; do
  grep -q "$name" "$work/two/$log" || { echo "FAIL many failures: $name is not in \"$log\"" >&2; cat "$work/out" >&2; exit 1; }
done
grep -q 'run setup/generate.sh$' "$work/two/.agos/log/generated-json" || { echo "FAIL many failures: the first log has something else" >&2; exit 1; }
echo "ok   a long failure is complete in its log"
# One of the three could be all that makes that run fail. So three more runs, of only two checks: a long failure and a
# short one, a long one and an "ok", an "ok" and a short one.
sed -i -E '/^  start .* (generated-json|shellcheck-agos|docs) /!{/^  start /d}' "$work/two/dev/check"
small() { # NAME ANSWER
  AGOS_NO_NESTING=1 "$work/two/dev/check" config >"$work/out" 2>&1 && { echo "FAIL $1: the check passed" >&2; exit 1; }
  [ "$(grep -E '^(ok|FAIL)' "$work/out" | tr -s ' ' | paste -sd,)" = "$2" ] || { echo "FAIL $1: another answer:" >&2; cat "$work/out" >&2; exit 1; }
}
alone() { # NAME ANSWER TEXT
  small "only $1 fails" "$2"
  # What it shows of the log: all, or its start, how much is missing, and its end.
  log=.agos/log/$1
  (cd "$work/two" && lines=$(wc -l <"$log") && if [ "$lines" -le 60 ]; then cat "$log"; else
    head -n 30 "$log"; echo "... $((lines - 60)) more lines in $log"; tail -n 30 "$log"; fi) >"$work/wanted"
  sed -n 's/^      //p' "$work/out" | cmp - "$work/wanted" >&2 || { echo "FAIL only $1 fails: it shows something else" >&2; cat "$work/out" >&2; exit 1; }
  grep -qE "$3" "$work/wanted" || { echo "FAIL only $1 fails: it does not say \"$3\"" >&2; cat "$work/out" >&2; exit 1; }
}
small "a long and a short failure" "FAIL - generated-json,FAIL - shellcheck-agos"
cp "$repo/nix/shell/bashrc" "$work/two/nix/shell/"
alone generated-json "FAIL - generated-json,ok - shellcheck-agos" 'out of date: run setup/generate.sh$'
grep -q 'more lines in .agos/log/generated-json$' "$work/wanted" || { echo "FAIL this failure must be long" >&2; exit 1; }
echo "ok   a long failure alone is enough"
cp "$repo/generated/fleet.json" "$work/two/generated/"
echo 'exit $unquoted' >>"$work/two/nix/shell/bashrc"
alone shellcheck-agos "ok - generated-json,FAIL - shellcheck-agos" '^nix/shell/bashrc:'
! grep -q 'more lines in' "$work/wanted" || { echo "FAIL this failure must be short" >&2; exit 1; }
echo "ok   a short failure alone is enough"
