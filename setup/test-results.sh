#!/usr/bin/env bash
# After "Re-run failed jobs", the newest result of each job counts, and a job without a report is a failure. Works
# on a small repository with one VM test that CI runs, and one that it does not. "gh" is replaced by a script that
# gives the results in a folder.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir"/{bin,setup,dev/tests}
cp "$here/results.sh" "$dir/setup/"
touch "$dir"/dev/tests/{a,remote}.sh
export PARTS='["a"]'
# As the real one, it gives only the first page without --paginate.
cat >"$dir/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../run"
pages=1
[[ " $* " != *" --paginate "* ]] || pages='1 2'
case ${@: -1} in
  */artifacts\?*) for page in $pages; do jq -s "{artifacts: map(select(.page == $page))}" list; done ;;
  */zip) id=${*: -1} id=${id%/zip}; cat "${id##*/}.zip" ;;
  *) exit 1 ;;
esac
GH
chmod +x "$dir/bin/gh"
export PATH=$dir/bin:$PATH
failed=0
after() { # NAME WANTED RESULTS: each is ID,MINUTE,JOB,FILE,LINE. The second one of a job is on the second page
  local name=$1 wanted=$2 id minute job file line now page
  shift 2
  rm -rf "$dir/run" "$dir/got"
  mkdir "$dir/run"
  for result in "$@"; do
    IFS=, read -r id minute job file line <<<"$result"
    printf '%s' "${line:+$line$'\n'}" >"$dir/run/$file"
    (cd "$dir/run" && python3 -m zipfile -c "$id.zip" "$file")
    page=1
    ! grep -qs "\"results-$job\"" "$dir/run/list" || page=2
    echo "{\"id\": $id, \"name\": \"results-$job\", \"created_at\": \"2027-01-01T10:$minute:00Z\", \"page\": $page}" >>"$dir/run/list"
  done
  if "$dir/setup/results.sh" 1 "$dir/got" >"$dir/log" 2>&1; then now=complete; else now=missing; fi
  now+=" $(cat "$dir"/got/*/* | LC_ALL=C sort | paste -sd' ')"
  if [[ $now == "$wanted" ]]; then echo "ok: $name"; else echo "wrong: $name. Wanted \"$wanted\", and it is \"$now\""; cat "$dir/log"; failed=1; fi
}
others=("1,10,config,check-config,c" "2,10,nix,check-nix,n")
after "one attempt" "complete c n ok" "${others[@]}" 3,11,vm-a,vm-a,ok
after "red, and green in the repeat, with a lower ID" "complete c n ok" "${others[@]}" 9,11,vm-a,vm-a,FAIL 5,15,vm-a,vm-a,ok
after "the same, with a higher ID" "complete c n ok" "${others[@]}" 5,11,vm-a,vm-a,FAIL 9,15,vm-a,vm-a,ok
after "green, and red in the repeat" "complete FAIL c n" "${others[@]}" 9,11,vm-a,vm-a,ok 5,15,vm-a,vm-a,FAIL
after "red, and only another job was repeated" "complete FAIL c n" "${others[@]}" 3,11,vm-a,vm-a,FAIL 4,15,nix,check-nix,n
after "no result in any attempt" "missing c n" "${others[@]}" 4,15,nix,check-nix,n
after "an empty report" "missing c n" "${others[@]}" 3,11,vm-a,vm-a,
after "a result without its report" "missing c log n" "${others[@]}" 3,11,vm-a,vm-loop,log
after "the same for the checks" "missing log n ok" 1,10,config,check-nix,log 2,10,nix,check-nix,n 3,11,vm-a,vm-a,ok
for PARTS in '' '[]' null '["a"] bad' '{"x": "a"}'; do after "\"$PARTS\" names no VM test" "missing c n ok" "${others[@]}" 3,11,vm-a,vm-a,ok; done
unset PARTS
after "nobody names the VM tests" "missing c n ok" "${others[@]}" 3,11,vm-a,vm-a,ok
exit "$failed"
