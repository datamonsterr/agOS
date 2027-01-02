#!/usr/bin/env bash
# Installs license-restricted coding agent binaries from their makers on first boot (and updates them
# when a new agOS release pins newer versions in /etc/agos/maker-agents.json). Resumable and SHA-256 verified.
# "agos hello" and agos-check read its state in /var/lib/maker-agents/agos-state.
set -euo pipefail
XDG_RUNTIME_DIR=/run/user/$(id -u)
export XDG_RUNTIME_DIR
export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
export NIX_LD=/run/current-system/sw/share/nix-ld/lib/ld.so
export NIX_LD_LIBRARY_PATH=/run/current-system/sw/share/nix-ld/lib
export PATH="$HOME/.local/bin:/run/current-system/tools/bin:$PATH:/run/wrappers/bin"

manifest=${AGOS_DOWNLOADS_JSON:-/etc/agos/maker-agents.json}
base_dir=$HOME/.local/share/agos-agents
downloads=$STATE_DIRECTORY/download
mkdir -p "$base_dir" "$HOME/.local/bin" "$downloads"

state() {
  echo "$*" >"$STATE_DIRECTORY/agos-state.new"
  mv "$STATE_DIRECTORY/agos-state.new" "$STATE_DIRECTORY/agos-state"
}

sri_to_hex() {
  local sri=$1
  [[ $sri == sha256-* ]] || { echo "unsupported hash format: $sri" >&2; return 1; }
  printf '%s' "${sri#sha256-}" | base64 -d | od -An -tx1 | tr -d ' \n'
}

matches() { echo "$2  $1" | sha256sum --check --status 2>/dev/null; }
# Single-file entries in nix/downloads.json (e.g. claude-code) store the Nix executable-file NAR
# SHA-256 produced by `nix store prefetch-file --executable`. Frame the file identically and stream
# it directly into sha256sum so verification uses O(1) memory and needs no extra tools.
nar_exec_matches() {
  local file=$1 hex=$2 size pad le="" n i actual
  [[ -f $file ]] || return 1
  size=$(stat -c %s "$file")
  pad=$(((8 - (size % 8)) % 8))
  n=$size
  for ((i = 0; i < 8; i++)); do
    printf -v le '%s\\x%02x' "$le" $((n & 255))
    n=$((n >> 8))
  done
  actual=$(
    {
      printf '\x0d\0\0\0\0\0\0\0nix-archive-1\0\0\0'
      printf '\x01\0\0\0\0\0\0\0(\0\0\0\0\0\0\0'
      printf '\x04\0\0\0\0\0\0\0type\0\0\0\0'
      printf '\x07\0\0\0\0\0\0\0regular\0'
      printf '\x0a\0\0\0\0\0\0\0executable\0\0\0\0\0\0'
      printf '\x00\0\0\0\0\0\0\0'
      printf '\x08\0\0\0\0\0\0\0contents'
      printf '%b' "$le"
      cat "$file"
      ((pad == 0)) || head -c "$pad" /dev/zero
      printf '\x01\0\0\0\0\0\0\0)\0\0\0\0\0\0\0'
    } | sha256sum | cut -d' ' -f1
  )
  [[ $actual == "$hex" ]]
}
payload_matches() {
  local file=$1 hex=$2 archive=$3
  matches "$file" "$hex" || { [[ -z $archive ]] && nar_exec_matches "$file" "$hex"; }
}
hashes() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }
fetch() { curl --proto '=https' -fsSL --connect-timeout 15 --speed-limit 1 --speed-time 60 -C - -o "$1" "$2"; }

install_one() (
  set -euo pipefail
  local name=$1
  local version url sri program archive bin strip_root hex folder stamp link target
  version=$(jq -er --arg n "$name" '.[$n].version' "$manifest")
  url=$(jq -er --arg n "$name" '.[$n].url' "$manifest")
  sri=$(jq -er --arg n "$name" '.[$n].hash' "$manifest")
  program=$(jq -er --arg n "$name" '.[$n].program' "$manifest")
  archive=$(jq -r --arg n "$name" '.[$n].archive // ""' "$manifest")
  bin=$(jq -r --arg n "$name" '.[$n].bin // .[$n].program' "$manifest")
  strip_root=$(jq -r --arg n "$name" 'if .[$n].stripRoot then "1" else "0" end' "$manifest")
  hex=$(sri_to_hex "$sri")

  folder=$base_dir/${name}-${version}
  stamp=$STATE_DIRECTORY/files-${name}-${version}
  link=$HOME/.local/bin/$program
  target=$folder/bin/$program

  if [[ -x $target && -e $stamp ]]; then
    if hashes "$folder" | cmp -s - "$stamp"; then
      if [[ ! $link -ef $target ]]; then
        if [[ -e $link && $(readlink "$link" 2>/dev/null || true) != "$base_dir/"* ]]; then
          echo "$link is there already, and agOS did not make it" >&2
          exit 1
        fi
        ln -sfn "$target" "$link"
      fi
      exit 0
    fi
    rm -rf "$folder" "$stamp"
  fi

  local payload=$downloads/${name}-${version}.payload
  if ! payload_matches "$payload" "$hex" "$archive"; then
    fetch "$payload" "$url"
    if ! payload_matches "$payload" "$hex" "$archive"; then
      rm -f "$payload"
      echo "$name is not the file that agOS has checked" >&2
      exit 1
    fi
  fi

  local stage=$downloads/stage-${name}-${version}
  rm -rf "$stage" "$folder" "$stamp"
  mkdir -p "$stage"
  if [[ -z $archive ]]; then
    mkdir -p "$stage/bin"
    cp "$payload" "$stage/bin/$program"
    chmod 755 "$stage/bin/$program"
  else
    local unpacked=$stage/unpacked
    mkdir -p "$unpacked"
    case $archive in
      tar) tar --no-same-owner --delay-directory-restore -xf "$payload" -C "$unpacked" ;;
      tar.gz | tgz) gzip -dc "$payload" | tar --no-same-owner --delay-directory-restore -xf - -C "$unpacked" ;;
      tar.xz | txz) xz -dc "$payload" | tar --no-same-owner --delay-directory-restore -xf - -C "$unpacked" ;;
      zip) unzip -q "$payload" -d "$unpacked" ;;
      *) echo "unsupported archive format '$archive' for $name" >&2; exit 1 ;;
    esac
    local root=$unpacked
    if [[ $strip_root == 1 ]]; then
      set -- "$unpacked"/*
      [[ $# == 1 && ! -L $1 && -d $1 ]] || { echo "expected a single top-level directory in $name" >&2; exit 1; }
      root=$1
    fi
    local clean_bin=$bin
    while [[ ${clean_bin#./} != "$clean_bin" ]]; do clean_bin=${clean_bin#./}; done
    [[ -n $clean_bin && $clean_bin != /* && $clean_bin != */ && "/$clean_bin/" != */../* ]] || {
      echo "invalid bin path '$bin' in $name" >&2; exit 1
    }
    local root_real bin_real
    root_real=$(readlink -f "$root")
    bin_real=$(readlink -e "$root/$clean_bin") || { echo "missing executable '$clean_bin' in $name" >&2; exit 1; }
    [[ $bin_real == "$root_real"/* && -f $bin_real ]] || { echo "invalid executable '$clean_bin' in $name" >&2; exit 1; }
    mkdir -p "$stage/tree"
    cp -a "$root"/. "$stage/tree/"
    chmod -R u+w "$stage/tree"
    chmod +x "$stage/tree/$clean_bin"
    if [[ $clean_bin != "bin/$program" ]]; then
      mkdir -p "$stage/tree/bin"
      ln -s "../$clean_bin" "$stage/tree/bin/$program"
    fi
    rm -rf "${unpacked:?}"
    mv "$stage/tree" "$stage/final"
    rm -rf "${stage:?}/bin"
    mv "$stage/final" "$stage/out"
  fi
  local final_dir=$stage
  [[ ! -d $stage/out ]] || final_dir=$stage/out
  sync -f "$final_dir"
  mv -T "$final_dir" "$folder"
  rm -rf "$stage"
  hashes "$folder" >"$stamp.new"
  sync -f "$folder"
  mv "$stamp.new" "$stamp"
  sync -f "$stamp"

  if [[ -e $link && $(readlink "$link" 2>/dev/null || true) != "$base_dir/"* ]]; then
    echo "$link is there already, and agOS did not make it" >&2
    exit 1
  fi
  ln -sfn "$target" "$link"
  rm -f "$payload"
  # Remove older versions of the same agent once the new version is linked.
  local old
  for old in "$base_dir/${name}-"*; do
    [[ $old == "$folder" || ! -d $old ]] || rm -rf "$old"
  done
)

all_ready() {
  local name version program folder stamp link target
  while IFS= read -r name; do
    version=$(jq -er --arg n "$name" '.[$n].version' "$manifest")
    program=$(jq -er --arg n "$name" '.[$n].program' "$manifest")
    folder=$base_dir/${name}-${version}
    stamp=$STATE_DIRECTORY/files-${name}-${version}
    link=$HOME/.local/bin/$program
    target=$folder/bin/$program
    [[ -x $target && -e $stamp && $link -ef $target ]] || return 1
  done < <(jq -r 'keys[]' "$manifest")
}

mapfile -t names < <(jq -r 'keys[]' "$manifest")
reason='' offline=''
while ! all_ready; do
  failed_this_round=0
  last_error=''
  for name in "${names[@]}"; do
    version=$(jq -er --arg n "$name" '.[$n].version' "$manifest")
    program=$(jq -er --arg n "$name" '.[$n].program' "$manifest")
    folder=$base_dir/${name}-${version}
    stamp=$STATE_DIRECTORY/files-${name}-${version}
    link=$HOME/.local/bin/$program
    target=$folder/bin/$program
    if [[ -x $target && -e $stamp && $link -ef $target ]]; then continue; fi
    state "downloading $program${reason:+. The last try: $reason}"
    code=0
    install_one "$name" >"$STATE_DIRECTORY/log" 2>&1 || code=$?
    if ((code == 0)); then
      offline=''
      continue
    fi
    failed_this_round=1
    if ((code == 6 || code == 7)); then
      offline=${offline:-$SECONDS}
      if ((SECONDS - offline < 120)); then
        state "waiting for the network"
        sleep 2
        break
      fi
    else
      offline=
    fi
    reason=$(tail -n 1 "$STATE_DIRECTORY/log")
    last_error="$program: $reason"
    state "failed: $last_error"
    echo "$last_error" >&2
  done
  if ((failed_this_round != 0)); then
    [[ -z $last_error ]] || state "failed: $last_error"
    [[ ${1:-} != --once ]] || exit 1
    sleep 20
  fi
done

rm -rf "$downloads"
state ready
[[ ${1:-} != --once ]] || exit 0
exec sleep infinity
