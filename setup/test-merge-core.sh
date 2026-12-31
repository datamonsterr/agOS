#!/usr/bin/env bash
# S2.3: an update keeps our changes, takes the ones from upstream, and stops at a conflict.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir old new core
printf '%s\n' a b c d e f g | tee old/x old/same core/same >/dev/null
cp old/same new/same
sed 's/^a$/ours/' old/x >core/x
sed 's/^g$/upstream/' old/x >new/x
mkdir new/sub
sed 's|^c$|./sub/more|' new/x >new/y && mv new/y new/x
echo more >new/sub/more
echo only-agos >core/mine
AGOS_CORE=$work/core "$here/merge-core.sh" old new
[[ $(tr '\n' ' ' <core/x) == "ours b ./sub/more d e f upstream " && $(<core/mine) == only-agos ]]
echo "ok: both changes are there"
[[ $(<core/sub/more) == more ]]
echo "ok: a new file that they need is there"
sed 's/^a$/theirs/' old/x >new/x
cp core/x before
if AGOS_CORE=$work/core "$here/merge-core.sh" old new 2>err; then echo "the conflict was not reported" >&2; exit 1; fi
grep -q 'conflict: ./x' err
echo "ok: a conflict stops the update"
rm new/x
if AGOS_CORE=$work/core "$here/merge-core.sh" old new 2>err; then echo "the missing file was not reported" >&2; exit 1; fi
grep -q 'gone upstream: ./x' err
echo "ok: a file that is gone upstream stops the update"
