#!/usr/bin/env bash
# S9.1: how long a pull request took, from the jobs of its CI run on stdin, as GitHub gives them.
# It counts our work. Waiting for a free computer is not a reason to refuse a change.
# An eval has its own limit: on a slow computer it starts new VMs and measures again before it refuses a change.
set -euo pipefail
jq -rs --argjson limit 240 --argjson evals 480 '
  [.[].jobs[] | select(.completed_at and .name != "ci" and .conclusion != "skipped")
    | {name, seconds: ((.completed_at | fromdate) - (.started_at | fromdate))}]
  | (map(select(.name == "rules"))[0] // error("GitHub gave no time for the job rules")) as $rules
  | map(select(.name != "rules") | .seconds += $rules.seconds)
  | (map(select(.name | startswith("eval ") | not).seconds) | max // $rules.seconds) as $seconds
  | (map(select(.name | startswith("eval "))) | max_by(.seconds)) as $eval
  | (if $seconds <= $limit and ($eval.seconds // 0) <= $evals then "ok  " else "FAIL" end)
    + " S9.1  a pull request takes \($seconds) s, limit \($limit)"
    + (if $eval then ", and its slowest eval \($eval.seconds) s, limit \($evals): \($eval.name)" else "" end)'
