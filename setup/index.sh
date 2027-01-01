#!/usr/bin/env bash
# Makes the list of all packages, so that a machine finds one without the Nix language.
#   setup/index.sh FILE [FILES_FILE]  about 3 minutes, 4 processes with 3 GB each. Needs Nix and jq
# One line for each name, sorted by bytes, with tabs:
#   NAME   STORE-PATHS (to install, with spaces)   PROGRAM (the main one, or empty)
# Only what the official cache has, so nothing in the list ever compiles on a machine.
set -euo pipefail
file=$(realpath -m "${1:?usage: setup/index.sh FILE [FILES_FILE]}")
files_file=${2:+$(realpath -m "$2")}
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
  --expr "import $nixpkgs { system = \"x86_64-linux\"; config.allowAliases = false; }" >"$work/eval.jsonl" 2>"$work/log"

jq -r 'select(.error == null and .outputs != null) | . as $p |
  [.attr, ((.meta.outputsToInstall // ["out"]) | map($p.outputs[.] // empty) | join(" ")), (.meta.mainProgram // "")] | @tsv' \
  "$work/eval.jsonl" >"$work/all"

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

if [[ -n $files_file ]]; then
  jq -r 'select(.error == null and .outputs != null) | .attr as $attr |
    .outputs | to_entries[] |
    select(.key | IN("doc", "man", "info", "debug", "devdoc", "dist") | not) |
    [$attr, .value] | @tsv' "$work/eval.jsonl" >"$work/all-outputs"
  awk -F '\t' 'function hash(path) { return substr(path, 12, 32) }
    FILENAME != ARGV[3] { cached[$1 ~ /^\// ? hash($1) : $1]; next }
    hash($2) in cached { print $1 "\t" hash($2) }' \
    "$work/cached" "$work/found" "$work/all-outputs" | sort -u >"$work/cached-outputs"
  mkdir -p "$work/ls"
  cut -f 2 "$work/cached-outputs" | sort -u |
    sed -E "s|^([a-z0-9]{32})\$|url = \"https://cache.nixos.org/\1.ls\"\\noutput = \"$work/ls/\1.ls\"|" >"$work/ls-ask"
  curl --silent --parallel --parallel-max 100 --retry 3 --config "$work/ls-ask" || true
  python3 - "$work/cached-outputs" "$work/ls" "$files_file" <<'PY'
import json, os, re, subprocess, sys

outputs_file, ls_dir, dest = sys.argv[1:4]
lib_re = re.compile(r"^[^/]+\.so(\.|$)")
by_hash = {}
with open(outputs_file) as f:
    for line in f:
        pkg, h = line.rstrip("\n").split("\t")
        by_hash.setdefault(h, []).append(pkg)

def read_ls(path):
    with open(path, "rb") as f:
        raw = f.read()
    if raw.startswith(b"\x28\xb5\x2f\xfd"):
        raw = subprocess.run(["zstd", "-dq", "-c"], input=raw, capture_output=True, check=True).stdout
    return json.loads(raw)

def walk_include(node, prefix, out):
    for name, child in node.get("entries", {}).items():
        rel = f"{prefix}/{name}"
        if child.get("type") == "directory":
            walk_include(child, rel, out)
        else:
            out.append(rel)

rows = set()
for h, pkgs in by_hash.items():
    p = os.path.join(ls_dir, h + ".ls")
    if not os.path.isfile(p) or os.path.getsize(p) == 0:
        continue
    root = read_ls(p).get("root", {}).get("entries", {})
    found = []
    if "bin" in root and root["bin"].get("type") == "directory":
        for name, child in root["bin"].get("entries", {}).items():
            if child.get("type") != "directory":
                found.append(f"bin/{name}")
    if "lib" in root and root["lib"].get("type") == "directory":
        for name, child in root["lib"].get("entries", {}).items():
            if child.get("type") != "directory" and lib_re.match(name):
                found.append(f"lib/{name}")
    if "include" in root and root["include"].get("type") == "directory":
        walk_include(root["include"], "include", found)
    for rel in found:
        for pkg in pkgs:
            rows.add(f"{rel}\t{pkg}\n")

with open(dest, "w") as out:
    out.writelines(sorted(rows, key=lambda s: s.encode("utf-8")))
PY
fi
