#!/usr/bin/env bash
# Resolves the Ubuntu 26.04 box package set against snapshot.ubuntu.com using apt
# in a throwaway rootless directory (verified with the archive key from ubuntu-base),
# downloads and verifies all .debs via boxes/ubuntu/download.sh, writes
# boxes/ubuntu/debs.lock and updates boxes/ubuntu/lock.json. Prints the snapshot version.
set -euo pipefail
cd "$(dirname "$0")/.."

lock=boxes/ubuntu/lock.json
debs_lock=boxes/ubuntu/debs.lock
pkg_file=boxes/ubuntu/packages
download_script=$PWD/boxes/ubuntu/download.sh

suite=$(jq -er .suite "$lock")
arch=$(jq -er .arch "$lock")
base_url=$(jq -er .base.url "$lock")
base_sha=$(jq -er .base.sha256 "$lock")

if [[ -n ${UBUNTU_SNAPSHOT:-} ]]; then
  snapshot=$UBUNTU_SNAPSHOT
else
  candidate=$(date -u +%Y%m%dT%H0000Z)
  if curl -fsSI "https://snapshot.ubuntu.com/ubuntu/$candidate/dists/$suite/InRelease" >/dev/null 2>&1; then
    snapshot=$candidate
  else
    snapshot=$(date -u +%Y%m%dT000000Z)
  fi
fi

snap_base=https://snapshot.ubuntu.com/ubuntu/$snapshot
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT

echo "Fetching Ubuntu base image..." >&2
curl -fsSL -o "$dir/base.tar.gz" "$base_url"
printf '%s  %s\n' "$base_sha" "$dir/base.tar.gz" | sha256sum --check --quiet >&2

mkdir -p "$dir/apt/state/lists/partial" "$dir/apt/cache/archives/partial" "$dir/apt/etc/sources.list.d" "$dir/apt/etc/preferences.d" "$dir/apt/log"
tar -xzOf "$dir/base.tar.gz" usr/share/keyrings/ubuntu-archive-keyring.gpg >"$dir/ubuntu-archive-keyring.gpg"
tar -xzOf "$dir/base.tar.gz" var/lib/dpkg/status >"$dir/apt/status"

cat >"$dir/apt/etc/sources.list" <<EOF
deb [signed-by=$dir/ubuntu-archive-keyring.gpg] $snap_base/ $suite main universe
deb [signed-by=$dir/ubuntu-archive-keyring.gpg] $snap_base/ $suite-updates main universe
deb [signed-by=$dir/ubuntu-archive-keyring.gpg] $snap_base/ $suite-security main universe
EOF

cat >"$dir/apt/etc/preferences" <<'EOF'
Package: snapd
Pin: release a=*
Pin-Priority: -10
EOF

resolve_debs() {
  local opts=(
    -o "APT::Architecture=$arch"
    -o "APT::Architectures=$arch"
    -o "APT::Install-Recommends=false"
    -o "APT::Install-Suggests=false"
    -o "Acquire::Languages=none"
    -o "Acquire::By-Hash=no"
    -o "Dir=$dir/apt"
    -o "Dir::State=$dir/apt/state"
    -o "Dir::State::status=$dir/apt/status"
    -o "Dir::Cache=$dir/apt/cache"
    -o "Dir::Etc=$dir/apt/etc"
    -o "Dir::Etc::sourcelist=$dir/apt/etc/sources.list"
    -o "Dir::Etc::sourceparts=$dir/apt/etc/sources.list.d"
    -o "Dir::Etc::preferences=$dir/apt/etc/preferences"
    -o "Dir::Etc::preferencesparts=$dir/apt/etc/preferences.d"
    -o "Dir::Log=$dir/apt/log"
  )
  echo "Updating apt indexes from snapshot $snapshot..." >&2
  apt-get "${opts[@]}" update >&2
  mapfile -t req_pkgs < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' "$pkg_file")
  mapfile -t upg_pkgs < <(apt-get "${opts[@]}" -s dist-upgrade | awk '/^Inst / { print $2 }')
  echo "Resolving packages (${#req_pkgs[@]} requested, ${#upg_pkgs[@]} base upgrades)..." >&2
  # --print-uris outputs: 'URL' filename size hash
  apt-get "${opts[@]}" --print-uris -y --no-install-recommends install "${upg_pkgs[@]}" "${req_pkgs[@]}" >"$dir/uris"
  # Look up authoritative SHA256 and Size from the signature-verified Packages indexes.
  python3 - "$snap_base/" "$dir/uris" "$dir/debs.lock" "$dir/apt/state/lists/"*_Packages <<'PY'
import sys
import urllib.parse

prefix, uris_path, out_path, *pkg_files = sys.argv[1:]
wanted = {}
with open(uris_path, encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if not line.startswith("'"):
            continue
        parts = line.split()
        url = parts[0].strip("'")
        if not url.startswith(prefix):
            raise SystemExit(f"unexpected URL: {url}")
        rel = urllib.parse.unquote(url[len(prefix):])
        wanted[rel] = int(parts[2])

if not wanted:
    raise SystemExit("apt-get --print-uris returned 0 packages")

found = {}
for pfile in pkg_files:
    fn = sz = sha = None
    with open(pfile, encoding="utf-8", errors="replace") as f:
        for raw in f:
            line = raw.rstrip("\n")
            if not line:
                if fn in wanted:
                    if not (sz and sha):
                        raise SystemExit(f"incomplete metadata for {fn} in {pfile}")
                    if int(sz) != wanted[fn]:
                        raise SystemExit(f"size mismatch for {fn}: {sz} != {wanted[fn]}")
                    if fn in found and found[fn] != (int(sz), sha):
                        raise SystemExit(f"conflicting metadata for {fn}")
                    found[fn] = (int(sz), sha)
                fn = sz = sha = None
            elif line.startswith("Filename: "):
                fn = line[10:].strip()
            elif line.startswith("Size: "):
                sz = line[6:].strip()
            elif line.startswith("SHA256: "):
                sha = line[8:].strip()
        if fn in wanted and sz and sha:
            if int(sz) != wanted[fn]:
                raise SystemExit(f"size mismatch for {fn}: {sz} != {wanted[fn]}")
            if fn in found and found[fn] != (int(sz), sha):
                raise SystemExit(f"conflicting metadata for {fn}")
            found[fn] = (int(sz), sha)

missing = sorted(set(wanted) - set(found))
if missing:
    raise SystemExit(f"missing metadata for {len(missing)} packages, e.g. {missing[0]}")

with open(out_path, "w", encoding="utf-8") as out:
    for rel in sorted(found):
        sz, sha = found[rel]
        out.write(f"{sha} {sz} {rel}\n")
PY
}

if command -v apt-get >/dev/null 2>&1; then
  resolve_debs
else
  export -f resolve_debs
  export arch suite snap_base snapshot dir pkg_file
  nix shell --inputs-from . nixpkgs#apt nixpkgs#dpkg nixpkgs#gnupg -c bash -euo pipefail -c 'resolve_debs'
fi

count=$(wc -l <"$dir/debs.lock")
((count > 0)) || { echo "Resolved 0 packages" >&2; exit 1; }

"$download_script" "$dir/debs.lock" "$snapshot" "$dir/debs"
output_hash=$(nix hash path --mode nar --algo sha256 "$dir/debs")

mv "$dir/debs.lock" "$debs_lock"
jq --arg snapshot "$snapshot" --arg hash "$output_hash" \
  '.snapshot = $snapshot | .debs.outputHash = $hash' "$lock" >"$lock.new"
mv "$lock.new" "$lock"
echo "$snapshot"
