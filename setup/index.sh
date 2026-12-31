#!/usr/bin/env bash
# Makes the list of all packages, so that a machine finds one without the Nix language.
#   setup/index.sh FILE     about 3 minutes, 4 processes with 3 GB each. Needs Nix and jq
# One line for each name, sorted by bytes, with tabs:
#   NAME   STORE-PATHS (to install, with spaces)   PROGRAM (the main one, or empty)
# Only what the official cache has, so nothing in the list ever compiles on a machine.
set -euo pipefail
file=$(realpath -m "${1:?usage: setup/index.sh FILE}")
cd "$(dirname "$0")/.."
export LC_ALL=C
rev=$(<core/UPSTREAM)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# The channel publishes the paths that it built, in a folder with the start of the version at the end.
branch=$(jq -er .nodes.nixpkgs.original.ref flake.lock) # nixos-26.11
folder=$(curl -fsS --retry 3 "https://nix-releases.s3.amazonaws.com/?delimiter=/&prefix=nixos/${branch#nixos-}/$branch." |
  grep -oE "nixos/${branch#nixos-}/$branch\.[0-9]+\.${rev:0:12}" | head -n 1)
curl -fsS --retry 3 "https://releases.nixos.org/$folder/store-paths.xz" | xz -dc | sort >"$work/cached"

nixpkgs=$(nix flake prefetch --json "github:NixOS/nixpkgs/$rev" | jq -er .storePath)
eval_jobs=$(nix build --no-link --print-out-paths --inputs-from . nixpkgs#nix-eval-jobs)
# Many names fail on purpose, such as old ones. The checks below notice when too many do.
"$eval_jobs/bin/nix-eval-jobs" --workers 4 --max-memory-size 3000 --no-instantiate --meta \
  --expr "import $nixpkgs { system = \"x86_64-linux\"; config.allowAliases = false; }" 2>"$work/log" |
  jq -r 'select(.error == null and .outputs != null) | . as $p |
    [.attr, ((.meta.outputsToInstall // ["out"]) | map($p.outputs[.] // empty) | join(" ")), (.meta.mainProgram // "")] | @tsv' >"$work/all"

# The list of the channel lacks some that the cache has, such as firefox. So ask the cache for the rest.
cut -f 2 "$work/all" | tr ' ' '\n' | grep . | sort -u | comm -23 - "$work/cached" |
  sed -E 's|^/nix/store/([a-z0-9]{32})-.*|url = "https://cache.nixos.org/\1.narinfo"\noutput = /dev/null|' >"$work/ask"
curl --silent --head --parallel --parallel-max 100 --retry 3 --write-out '%{http_code} %{url}\n' --config "$work/ask" |
  sed -nE 's|^200 .*/([a-z0-9]{32})\.narinfo$|\1|p' >"$work/found" || true # a missing one is no error
echo "$(wc -l <"$work/found") of $(grep -c ^url "$work/ask") other paths are in the cache too" >&2

awk -F '\t' 'function hash(path) { return substr(path, 12, 32) }
  FILENAME != ARGV[3] { cached[$1 ~ /^\// ? hash($1) : $1]; next }
  { n = split($2, paths, " "); if (n == 0) next; for (i in paths) if (!(hash(paths[i]) in cached)) next; print }' \
  "$work/cached" "$work/found" "$work/all" | sort -t "$(printf '\t')" -k1,1 -u >"$file"

found=$(wc -l <"$file")
echo "$found of $(wc -l <"$work/all") packages are in the cache" >&2
((found > 60000)) || { tail -n 20 "$work/log" >&2; echo "That is too few" >&2; exit 1; }
