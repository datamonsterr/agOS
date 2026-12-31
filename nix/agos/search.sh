# Finds a package by a part of its name or by the name of its program. Works offline.
#   agos search WORD     prints the names for config/machines.blood, and the program of each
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
