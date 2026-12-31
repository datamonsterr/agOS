#!/usr/bin/env bash
# Nobody looks at a red run on main. So each workflow that fails there has one open issue, with the label
# "broken", until it passes again. .github/workflows/alarm.yml runs this after each run.
#   setup/alarm.sh WORKFLOW CONCLUSION URL
set -euo pipefail
workflow=$1 conclusion=$2 url=$3
title="$workflow is broken on main"
# Only people with rights here can set a label, so a stranger cannot make or hide an alarm.
open=$(TITLE=$title gh issue list --state open --label broken --limit 100 --json number,title --jq '[.[] | select(.title == env.TITLE).number][0] // empty')
# GitHub also says "cancelled" for a job that took too long. When no job has started, a newer run took its place.
if [[ $conclusion == cancelled ]] &&
  (($(gh run view "${url##*/}" --json jobs --jq '[.jobs[] | select(.conclusion == "cancelled" and (.steps | length) > 0)] | length') > 0)); then
  conclusion="it took too long, or somebody stopped it"
fi
case $conclusion in
  success)
    [[ -z $open ]] || gh issue close "$open" --comment "It passes again: $url"
    ;;
  # Nothing ran, or GitHub waits for a person.
  cancelled | skipped | neutral | action_required) ;;
  *)
    if [[ -n $open ]]; then
      gh issue comment "$open" --body "Again ($conclusion): $url"
    else
      gh label create broken --description "Fix this first" --color b60205 --force
      gh issue create --title "$title" --label broken --body "The first run that failed ($conclusion): $url

This issue closes itself when the workflow passes."
    fi
    ;;
esac
