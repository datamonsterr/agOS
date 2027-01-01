#!/usr/bin/env bash
# The results of a CI run, each in DIR/NAME. CI and dev/why read them. Fails when a job has no report.
#   PARTS='["apps", ...]' setup/results.sh RUN DIR    with the VM tests of this run
# After "Re-run failed jobs" a run has two results with one name, and the newest counts. GitHub's own download
# takes the one with the highest ID, but the IDs are not in the order of time.
set -euo pipefail
cd "$(dirname "$0")/.."
run=$1 dir=$2
zips=$(mktemp -d)
trap 'rm -rf "$zips"' EXIT
ask() { # FILE ARGUMENTS...
  local file=$1
  shift
  for _ in 1 2 3; do ! gh api "$@" >"$file" || return 0; sleep 1; done
  echo "GitHub does not answer: $*"
  return 1
}
get() { # ID NAME
  ask "$zips/$2" "repos/{owner}/{repo}/actions/artifacts/$1/zip" && python3 -m zipfile -e "$zips/$2" "$dir/$2"
}
export zips dir
export -f ask get

ask "$zips/list" --paginate "repos/{owner}/{repo}/actions/runs/$run/artifacts?per_page=100"
mkdir -p "$dir"
failed=0 parts=()
jq -rs '[.[].artifacts[] | select(.name | startswith("results-"))] | group_by(.name)[] | max_by(.created_at) | "\(.id) \(.name)"' "$zips/list" |
  xargs -r -P 8 -L 1 bash -c 'get "$@"' get || failed=1
# With -s, jq reads to the end before it prints, so a broken list gives no names.
if names=$(jq -rs 'if length == 1 and (.[0] | type) == "array" then .[0][] else error("no list") end' <<<"${PARTS:-}") && [[ -n $names ]]; then
  mapfile -t parts <<<"$names"
else
  echo "PARTS must name the VM tests that ran"
  failed=1
fi
for report in check-config check-nix "${parts[@]/#/vm-}"; do
  file=$dir/results-${report#check-}/$report
  [[ -f $file && -s $file ]] || { echo "No attempt of run $run has the report $report"; failed=1; }
done
exit "$failed"
