#!/usr/bin/env bash
# After "Re-run failed jobs", the newest result of each job counts, and a job without one is a failure. Works on
# a small repository with one VM test. "gh" is replaced by a script that gives the results in a folder.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir"/{bin,setup,dev/tests}
cp "$here/results.sh" "$dir/setup/"
touch "$dir/dev/tests/a.sh"
cat >"$dir/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../run"
case ${@: -1} in
  */artifacts\?*) for page in 1 2; do jq -s "{artifacts: map(select(.page == $page))}" list; done ;;
  */zip) id=${*: -1} id=${id%/zip}; cat "${id##*/}.zip" ;;
  *) exit 1 ;;
esac
GH
chmod +x "$dir/bin/gh"
export PATH=$dir/bin:$PATH
failed=0
after() { # NAME WANTED RESULTS: each is ID,MINUTE,JOB,LINE, in the order of GitHub's list
  local name=$1 wanted=$2 id minute job line now page=1
  shift 2
  rm -rf "$dir/run" "$dir/got"
  mkdir "$dir/run"
  for result in "$@"; do
    IFS=, read -r id minute job line <<<"$result"
    echo "$line" >"$dir/run/$job"
    (cd "$dir/run" && python3 -m zipfile -c "$id.zip" "$job")
    echo "{\"id\": $id, \"name\": \"results-$job\", \"created_at\": \"2027-01-01T10:$minute:00Z\", \"page\": $page}" >>"$dir/run/list"
    page=2
  done
  if "$dir/setup/results.sh" 1 "$dir/got" >"$dir/log" 2>&1; then now=complete; else now=missing; fi
  now+=" $(cat "$dir"/got/*/* | LC_ALL=C sort | paste -sd' ')"
  if [[ $now == "$wanted" ]]; then echo "ok: $name"; else echo "wrong: $name. Wanted \"$wanted\", and it is \"$now\""; cat "$dir/log"; failed=1; fi
}
others=("1,10,config,c" "2,10,nix,n")
after "one attempt" "complete c n ok" "${others[@]}" 3,11,vm-a,ok
after "red, and green in the repeat, with a lower ID" "complete c n ok" "${others[@]}" 9,11,vm-a,FAIL 5,15,vm-a,ok
after "the same, with a higher ID" "complete c n ok" "${others[@]}" 9,15,vm-a,ok 5,11,vm-a,FAIL
after "green, and red in the repeat" "complete FAIL c n" "${others[@]}" 9,11,vm-a,ok 5,15,vm-a,FAIL
after "red, and only another job was repeated" "complete FAIL c n" "${others[@]}" 4,15,nix,n 3,11,vm-a,FAIL
after "no result in any attempt" "missing c n" "${others[@]}" 4,15,nix,n
exit "$failed"
