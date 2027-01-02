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
    setup/ubuntu-lock.sh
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
