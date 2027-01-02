#!/usr/bin/env bash
# Moves one pinned version to the newest, for the weekly pull requests. Prints the new version.
#   setup/update.sh nixpkgs
#   setup/update.sh blood
#   setup/update.sh claude-code
#   setup/update.sh ubuntu
#   setup/update.sh egm        not weekly: these are instructions for agents, so an agent reads the difference first
set -euo pipefail
cd "$(dirname "$0")/.."

# The list of all packages is too big for Git, so it is a file of a release that is not for machines.
publish_index() {
  local tag dir
  tag=packages-$(cut -c1-12 core/UPSTREAM)
  dir=$(mktemp -d)
  if ! gh release download "$tag" --dir "$dir" 2>/dev/null; then
    setup/index.sh "$dir/packages.tsv"
    nix shell --inputs-from . nixpkgs#zstd -c zstd -q -19 -T0 --rm "$dir/packages.tsv"
    gh release create "$tag" --prerelease --title "Package list for nixpkgs ${tag#packages-}" \
      --notes "For machines that run agOS. Made by setup/index.sh." "$dir/packages.tsv.zst"
  fi
  jq -n --arg rev "$(<core/UPSTREAM)" --arg hash "$(nix hash file "$dir/packages.tsv.zst")" \
    --arg url "https://github.com/$(gh repo view --json nameWithOwner --jq .nameWithOwner)/releases/download/$tag/packages.tsv.zst" \
    '{$rev, $url, $hash}' >nix/index.json
  rm -r "$dir"
}
case ${1:-} in
  nixpkgs)
    fetched() { nix flake prefetch --json "github:NixOS/nixpkgs/$1" | jq -er .storePath; }
    nix flake update nixpkgs >&2
    rev=$(jq -er .nodes.nixpkgs.locked.rev flake.lock)
    old=$(fetched "$(<core/UPSTREAM)")
    new=$(fetched "$rev")
    setup/merge-core.sh "$old" "$new" >&2
    # Last: after a conflict, core/ still belongs to the old version.
    echo "$rev" >core/UPSTREAM
    publish_index >&2
    jq -r '.nodes.nixpkgs.locked | "\(.rev[:12]) (\(.lastModified | todate[:10]))"' flake.lock
    ;;
  blood)
    release=$(gh api repos/anomalyco/blood/releases/latest)
    version=$(jq -r '.tag_name | ltrimstr("v")' <<<"$release")
    name=blood-$version-linux-x86_64.tar.gz
    sha256=$(jq -er --arg n "$name" '.assets[] | select(.name == $n).digest | ltrimstr("sha256:")' <<<"$release")
    jq -n --arg version "$version" --arg sha256 "$sha256" '{$version, $sha256}' >blood-toolchain.json
    sed -i -E "s/^( *toolchain: )\"[^\"]*\"/\1\"$version\"/" workspace.blood
    # The skill for agents comes from the same archive, so it fits the compiler.
    dir=$(mktemp -d)
    trap 'rm -rf "$dir"' EXIT
    setup/blood.sh "$dir" >&2
    rm -rf .agents/skills/blood
    cp -r "$dir/share/skill" .agents/skills/blood
    cp "$dir/LICENSE" .agents/skills/blood/LICENSE
    echo "$version"
    ;;
  claude-code)
    # "stable" is about a week behind, and leaves out the releases that broke something.
    maker=https://downloads.claude.ai/claude-code-releases
    version=$(curl -fsSL "$maker/stable")
    url=$maker/$version/linux-x64/claude
    file=$(nix store prefetch-file --executable --json --name "claude-code-$version" "$url")
    sha256=$(curl -fsSL "$maker/$version/manifest.json" | jq -er '.platforms["linux-x64"].checksum')
    sha256sum --check --quiet <<<"$sha256  $(jq -r .storePath <<<"$file")" >&2
    jq --arg version "$version" --arg url "$url" --arg hash "$(jq -r .hash <<<"$file")" \
      '."claude-code" += {$version, $url, $hash}' nix/downloads.json >nix/downloads.json.new
    mv nix/downloads.json.new nix/downloads.json
    echo "$version"
    ;;
  ubuntu)
    lock=boxes/ubuntu/lock.json
    debs_lock=boxes/ubuntu/debs.lock
    pkg_file=boxes/ubuntu/packages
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
    echo "$base_sha  $dir/base.tar.gz" | sha256sum --check --quiet >&2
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
        rel = url[len(prefix):]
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
    # Download once (archive first, snapshot fallback) and compute the fixed-output NAR hash.
    debs_out=$dir/debs
    mkdir -p "$debs_out"
    curl_cfg=$dir/curl-archive.cfg
    : >"$curl_cfg"
    while read -r sha size path; do
      mkdir -p "$debs_out/$(dirname "$path")"
      printf 'url = "https://archive.ubuntu.com/ubuntu/%s"\noutput = "%s/%s"\n' "$path" "$debs_out" "$path" >>"$curl_cfg"
    done <"$dir/debs.lock"
    echo "Downloading $count .deb files (archive.ubuntu.com)..." >&2
    curl --parallel --parallel-max 16 --fail --location --retry 3 --silent --show-error --config "$curl_cfg" >&2 || true
    fallback_cfg=$dir/curl-snapshot.cfg
    : >"$fallback_cfg"
    missing=0
    while read -r sha size path; do
      f=$debs_out/$path
      if [[ ! -s $f ]] || ! echo "$sha  $f" | sha256sum --check --quiet >/dev/null 2>&1; then
        printf 'url = "%s/%s"\noutput = "%s/%s"\n' "$snap_base" "$path" "$debs_out" "$path" >>"$fallback_cfg"
        missing=$((missing + 1))
      fi
    done <"$dir/debs.lock"
    if ((missing > 0)); then
      echo "Fetching $missing .deb files from snapshot.ubuntu.com..." >&2
      curl --parallel --parallel-max 16 --fail --location --retry 3 --silent --show-error --config "$fallback_cfg" >&2
    fi
    echo "Verifying SHA-256 and size for $count .deb files..." >&2
    while read -r sha size path; do
      f=$debs_out/$path
      [[ $(stat -c %s "$f") == "$size" ]] || { echo "Size mismatch for $path" >&2; exit 1; }
      printf '%s  %s\n' "$sha" "$f"
    done <"$dir/debs.lock" | sha256sum --check --quiet >&2
    output_hash=$(nix hash path --mode nar --type sha256 "$debs_out")
    mv "$dir/debs.lock" "$debs_lock"
    jq --arg snapshot "$snapshot" --arg hash "$output_hash" \
      '.snapshot = $snapshot | .debs.outputHash = $hash' "$lock" >"$lock.new"
    mv "$lock.new" "$lock"
    echo "$snapshot"
    ;;
  egm)
    # Only the reviewers and what they judge by, unchanged. SKILL.md is ours: theirs waits for a person at each step.
    version=$(gh api repos/google/elephant-goldfish-model/releases/latest --jq .tag_name)
    dir=$(mktemp -d)
    trap 'rm -rf "$dir"' EXIT
    git -c advice.detachedHead=false clone --quiet --depth 1 --branch "$version" https://github.com/google/elephant-goldfish-model "$dir"
    skill=$PWD/.agents/skills/egm
    rm -rf "$skill"/{agents,resources,LICENSE}
    (cd "$dir" && cp --parents LICENSE agents/{zoom_out,comprehension,design_critic,codebase_details,implementation_readiness}.md \
      resources/document_standards/{zoom-out,feature-spec,implementation-readiness}-standard.md "$skill")
    echo "$version $(git -C "$dir" rev-parse HEAD)" >"$skill/.version"
    echo "$version"
    ;;
  *) sed -n '2,6p' "$0"; exit 2 ;;
esac
