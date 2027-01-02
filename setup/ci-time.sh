#!/usr/bin/env bash
# S9.1: how long each job of a CI run took, with the job rules before it. It counts our work: waiting for a free
# computer is not a reason to refuse a change.
#   JOBS='rules=success docs=skipped ...' PARTS='["apps", ...]' EVALS='["GOAL", ...]' GITHUB_RUN_ATTEMPT=N setup/ci-time.sh RUN
# PARTS and EVALS are the lists that the matrix of vm and eval come from.
# An eval has its own limit: on a slow computer it starts new VMs and measures again before it refuses a change.
set -euo pipefail
cd "$(dirname "$0")/.."
# With -s, jq reads to the end before it prints, so a broken list gives no names.
matrix() { # JOB LIST
  local found
  if ! found=$(jq -rs --arg job "$1" 'if length == 1 and (.[0] | type) == "array" then .[0][] | "\($job) (\(.))" else error("no list") end' <<<"$2") || [[ -z $found ]]; then
    echo "Nobody says which jobs $1 has" >&2
    exit 1
  fi
  mapfile -t names <<<"$found"
}
must=() evals=() seen=" "
for job in $JOBS; do
  seen+="${job%%=*} "
  case $job in
    *=skipped) ;;
    vm=*) matrix vm "${PARTS:-}"; must+=("${names[@]}") ;;
    ubuntu=*) ;;
    eval=*) matrix eval "${EVALS:-}"; evals=("${names[@]}") ;;
    *) must+=("${job%%=*}") ;;
  esac
done
for req in image ubuntu; do
  [[ $seen == *" $req "* ]] || { echo "JOBS does not say what happened to $req" >&2; exit 1; }
done
line() {
  jq -rs --argjson limit 240 --argjson eval_limit 480 --argjson count "${#evals[@]}" '
    $ARGS.positional[:$count] as $evals
    | [.[].jobs[] | select(.name != "ci" and .conclusion != "skipped")]
    | (map(select(.completed_at | not).name) + ($ARGS.positional - map(.name))) as $open
    | if $open != [] then error("GitHub gave no time for \($open | join(", "))") else . end
    | map({name, seconds: ((.completed_at | fromdate) - (.started_at | fromdate))})
    | (map(select(.name == "rules"))[0].seconds) as $rules
    | map(select(.name != "rules") | .seconds += $rules)
    | (map(select(.name | IN($evals[]) | not).seconds) | max // $rules) as $seconds
    | (map(select(.name | IN($evals[]))) | max_by(.seconds)) as $eval
    | (if $seconds <= $limit and ($eval.seconds // 0) <= $eval_limit then "ok  " else "FAIL" end)
      + " S9.1  a pull request takes \($seconds) s, limit \($limit)"
      + (if $eval then ", and its slowest eval \($eval.seconds) s, limit \($eval_limit): \($eval.name)" else "" end)' --args "${evals[@]}" "${must[@]}"
}
answer=$(mktemp)
trap 'rm "$answer"' EXIT
# The list can be some seconds behind. Without the attempt, GitHub can still give the list of the one before. A job that
# was not repeated is in the list of each attempt, with its own time. After a re-run, one answer took up to 17 s, and the
# job has 2 minutes for everything.
# GitHub answers 502 for a page of 100 jobs of a re-run, every time. A page of 50 works.
for try in 1 2 3 4 5 6; do
  ((try == 1)) || sleep 5
  ((SECONDS < 50)) || break
  ! timeout 30 gh api --paginate "repos/{owner}/{repo}/actions/runs/$1/attempts/$GITHUB_RUN_ATTEMPT/jobs?per_page=50" >"$answer" ||
    ! line <"$answer" || exit 0
done
exit 1
