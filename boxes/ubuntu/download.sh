#!/usr/bin/env bash
# Downloads every .deb listed in LOCK (format: SHA256 SIZE POOL-PATH) into OUT,
# trying archive.ubuntu.com first and falling back to snapshot.ubuntu.com/ubuntu/SNAPSHOT.
# Verifies every file size and SHA-256.
set -euo pipefail

if (($# != 3)); then
  echo "usage: $0 LOCK SNAPSHOT OUT" >&2
  exit 2
fi

lock=$1
snapshot=$2
out=$3
snap_base=https://snapshot.ubuntu.com/ubuntu/$snapshot

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$out"

curl_archive=$tmp/curl-archive.cfg
: >"$curl_archive"
count=0
while read -r sha size path; do
  [[ -n ${sha:-} ]] || continue
  mkdir -p "$out/$(dirname "$path")"
  printf 'url = "https://archive.ubuntu.com/ubuntu/%s"\noutput = "%s/%s"\n' "$path" "$out" "$path" >>"$curl_archive"
  count=$((count + 1))
done <"$lock"

((count > 0)) || { echo "No packages in $lock" >&2; exit 1; }

echo "Downloading $count .deb files (archive.ubuntu.com)..." >&2
curl --parallel --parallel-max 16 --fail --location --retry 3 --silent --show-error --config "$curl_archive" >&2 || true

curl_snapshot=$tmp/curl-snapshot.cfg
: >"$curl_snapshot"
missing=0
while read -r sha size path; do
  [[ -n ${sha:-} ]] || continue
  f=$out/$path
  if [[ ! -s $f ]] || ! printf '%s  %s\n' "$sha" "$f" | sha256sum --check --quiet >/dev/null 2>&1; then
    printf 'url = "%s/%s"\noutput = "%s/%s"\n' "$snap_base" "$path" "$out" "$path" >>"$curl_snapshot"
    missing=$((missing + 1))
  fi
done <"$lock"

if ((missing > 0)); then
  echo "Falling back to snapshot.ubuntu.com for $missing .deb file(s)..." >&2
  curl --parallel --parallel-max 16 --fail --location --retry 3 --silent --show-error --config "$curl_snapshot" >&2
fi

echo "Verifying size and SHA-256 for $count .deb files..." >&2
while read -r sha size path; do
  [[ -n ${sha:-} ]] || continue
  f=$out/$path
  actual_size=$(stat -c %s "$f")
  if [[ $actual_size != "$size" ]]; then
    echo "Size mismatch for $path: expected $size, got $actual_size" >&2
    exit 1
  fi
  printf '%s  %s\n' "$sha" "$f"
done <"$lock" | sha256sum --check --quiet >&2
