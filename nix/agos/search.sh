# Finds a package by a part of its name, by its program, or by a file path suffix. Works offline.
#   agos search WORD          prints the names for config/machines.blood, and the program of each
#   agos search --file PATH   prints up to 3 packages with a file ending in PATH
if [[ ${1:-} == --file ]]; then
  query=${2:?usage: agos search --file PATH}
  base=${query##*/}
  hits=$(grep -F -- "$query" /run/current-system/agos/files || true)
  found=$(awk -F '\t' -v q="$query" -v base="$base" '
    NR == FNR {
      prog[$1] = $3
      next
    }
    $1 == q || (length($1) > length(q) && substr($1, length($1) - length(q)) == "/" q) {
      pkg = $2
      kind = (index($1, "bin/") == 1) ? "cmd" : "other"
      if (!(pkg in seen) || kind == "cmd") seen[pkg] = kind
    }
    END {
      for (pkg in seen) {
        rank = (prog[pkg] == base) * -2 + (pkg == base) * -1
        out = (seen[pkg] == "cmd") ? "packages: [\"" pkg "\"]" : "nix-shell -p " pkg
        printf "%d\t%d\t%s\t%s\n", rank, length(pkg), pkg, out
      }
    }' /run/current-system/agos/packages <(printf '%s\n' "$hits") | sort -t $'\t' -k1,1n -k2,2n -k3 | head -n 3 | cut -f4-) || true
  [[ -n $found ]] || { echo "Nothing has a file ending in \"$query\"" >&2; exit 1; }
  printf '%s\n' "$found"
  exit 0
fi
word=${1:?usage: agos search WORD}
# The best first: the program or the package has just this name, then the short names. "grep" is first,
# because it reads the 77,000 lines ten times as fast.
found=$(grep -iF -- "$word" /run/current-system/agos/packages | awk -F '\t' -v word="${word,,}" '
  { name = tolower($1); program = tolower($3) }
  index(name, word) || index(program, word) {
    rank = (program == word) * -2 + (name == word) * -1
    printf "%d\t%d\t%-40s %s\n", rank, length($1), $1, $3
  }' | sort -t $'\t' -k1,1n -k2,2n -k3 | cut -f3-) || true
[[ -n $found ]] || { echo "Nothing has \"$word\" in its name. Only packages that never compile here are listed" >&2; exit 1; }
count=$(wc -l <<<"$found")
most=${AGOS_LINES:-20}
sed "${most}q" <<<"$found"
((count <= most)) || echo "... and $((count - most)) more. A longer word finds less" >&2
