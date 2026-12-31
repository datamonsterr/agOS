#!/usr/bin/env bash
# One issue for each broken workflow: it opens once, gets a comment for each more failure, and closes
# itself. "gh" is replaced by a script that keeps the issues in a file.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cat >"$dir/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
echo "$1 $2 ${3:-}" >>log
case "$1 $2" in
  "run view") echo "{\"jobs\": [{\"conclusion\": \"cancelled\", \"steps\": $(cat steps)}]}" | jq -r "${@: -1}" ;;
  "issue list") jq -rn '[inputs]' issues | jq -r "${@: -1}" ;;
  "issue create") jq -nc --arg t "$4" --argjson n "$(($(wc -l <issues) + 1))" '{number: $n, title: $t}' >>issues ;;
  "issue close") jq -c --argjson n "$3" 'select(.number != $n)' issues >left && mv left issues ;;
esac
GH
chmod +x "$dir/gh"
touch "$dir/issues"
echo "[]" >"$dir/steps"
export PATH=$dir:$PATH
failed=0
after() { # NAME WANTED WORKFLOW CONCLUSION
  local now
  : >"$dir/log"
  "$here/alarm.sh" "$3" "$4" https://example.org/run
  now="$(grep -vE 'issue list|run view' "$dir/log" | cut -d' ' -f1,2 | paste -sd,) $(jq -r .title "$dir/issues" | paste -sd,)"
  if [[ $now == "$2" ]]; then echo "ok: $1"; else echo "wrong: $1. Wanted \"$2\", and it is \"$now\""; failed=1; fi
}
after "all is well" " " Release success
after "the first failure" "label create,issue create Release is broken on main" Release failure
after "again" "issue comment Release is broken on main" Release timed_out
after "another one is well" " Release is broken on main" Docs success
after "another one fails too" "label create,issue create Release is broken on main,Docs is broken on main" Docs failure
after "a newer run took its place" " Release is broken on main,Docs is broken on main" Docs cancelled
echo '[{"name": "a step that hangs"}]' >"$dir/steps"
after "it took too long" "issue comment Release is broken on main,Docs is broken on main" Docs cancelled
after "it passes again" "issue close Docs is broken on main" Release success
exit "$failed"
