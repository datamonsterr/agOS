#!/usr/bin/env bash
# Prints the machines of a config as JSON. When something is wrong, prints all of it and fails.
#   agos evaluate [FOLDER]
#   agos evaluate --with-source [FOLDER]    for "agos apply": also the files of the config. Then problems are a
#                                           part of the answer, so that compose/ can add what it finds
# Blood's virtual machine for tests runs the config, so it can read no file, clock or network. It has one
# way to give us text: a test that fails with a message. "blood run" would need clang, which is 2 GB on
# each machine, and takes longer.
set -euo pipefail
# A service has no HOME. This gives the one of the user, and keeps one that is set.
export HOME=~
with_source=
if [[ ${1:-} == --with-source ]]; then
  with_source=1
  shift
fi
folder=$(realpath "${1:-.}")
[[ -e $folder/package.blood ]] || { echo "agos evaluate: there is no config in $folder" >&2; exit 2; }

# A copy, because nobody wants those tests in their config. Always the same place for the same folder, or
# Blood would compile everything again.
work=${XDG_CACHE_HOME:-$HOME/.cache}/agos/evaluate/$(sha256sum <<<"$folder" | cut -c1-16)
mkdir -p "$work"
exec 8>"$work.lock"
flock 8
# Not a new folder each time: Blood knows folders by more than their path, and then compiles everything
# again or misses a change.
sync() { # FROM TO
  mkdir -p "$2"
  (cd "$2" && find . -name '*.blood' -print0) | (cd "$1" && while read -r -d '' file; do [[ -e $file ]] || rm "$2/$file"; done)
  (cd "$1" && find . -name '*.blood' -print0 | tar --null --files-from=- -c) | tar -C "$2" -xm
}
sync "$folder" "$work/config"
# On a machine, the schema is the one of its base system.
sync "${SCHEMA:-$folder/../schema}" "$work/schema"
cd "$work"
echo 'Workspace { members: ["config", "schema"] }' >workspace.blood
{ echo "namespace fleet"; printf 'test "answer%d" { answer(machines(), %d) }\n' {0..7}{,}; } >config/answer_tests.blood

parts() { # NAMES OF TESTS...
  { blood --json test "$@" --engine vm 2>/dev/null || true; } | jq -rj '
    [.choices[] | select(.observation.detail // "" | startswith("assertion_failed: "))] | sort_by(.name)[] |
    .observation.detail | ltrimstr("assertion_failed: ")' 2>/dev/null || true
}
answer=$(parts -k answer0)
count=${answer::1}
answer=${answer:1}
if ((count > 1)); then
  mapfile -t more < <(seq -f 'fleet.answer%g' $((count - 1)))
  answer+=$(parts "${more[@]}")
fi
# The last line has the machines, and each line before it is a problem.
machines=${answer##*$'\n'}
problems=${answer%"$machines"}
if [[ $machines != "{"* ]]; then problems=$answer machines=; fi

# Read the source files in the same jq that expands the compact answer.
# Keep the original spelling of numbers in each home.
# Put problems first so apply can tell them from a program's own settings.
output() {
  exec jq --raw-output --arg problems "$problems" --arg with_source "$with_source" "$@" '
    def expand:
      .homes as $homes | $ENV.AGOS_APPLY_MACHINE as $target | .machines |
      # Keep every name for the unknown-machine error and all problems for the fleet.
      if $with_source != "" and $target and any(.[]; .name == $target) then map(select(.name == $target)) else . end |
      map(.home as $i | (del(.home) | tojson | rtrimstr("}")) + ",\"home\":" + $homes[$i] + "}") |
      "[" + join(",") + "]";
    ([.machines[].name] | if $ENV.AGOS_APPLY_MACHINE then map(select(. != $ENV.AGOS_APPLY_MACHINE)) else [] end) as $others |
    expand as $machines |
    if $with_source == "" then $machines
    else
      (if $problems == "" then {} else {problems: ($problems | rtrimstr("\n") | split("\n"))} end) +
      (if ($others | length) == 0 then {} else {others: $others} end) +
      {source: ($ARGS.named | del(.problems, .with_source) | to_entries | map({path: .key, text: .value}))} |
      (tojson | rtrimstr("}")) + ",\"machines\":" + $machines + "}"
    end'
}
if [[ -n $machines && -n $with_source ]]; then
  # From our copy: somebody can edit the config at this moment.
  cd config
  find . -name '*.blood' ! -name answer_tests.blood -printf '%P\0' | sort -z | {
    files=()
    while read -r -d '' file; do files+=(--rawfile "$file" "$file"); done
    output "${files[@]}" <<<"$machines"
  }
elif [[ -n $problems ]]; then
  echo "${problems%$'\n'}" >&2
  exit 1
elif [[ -n $machines ]]; then
  output <<<"$machines"
else
  # The config does not compile. This says why.
  blood check >&2 || exit 1
  echo "agos evaluate: Blood gave no answer" >&2
  exit 1
fi
