#!/usr/bin/env bash
# These run as agent. Only the machine downloads them, into the agent's home.
set -euo pipefail
XDG_RUNTIME_DIR=/run/user/$(id -u)
export XDG_RUNTIME_DIR
export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
export NIX_LD=/run/current-system/sw/share/nix-ld/lib/ld.so
export NIX_LD_LIBRARY_PATH=/run/current-system/sw/share/nix-ld/lib
export PATH="$HOME/.local/bin:/run/current-system/tools/bin:$PATH:/run/wrappers/bin"
cd "$HOME"
mkdir -p .local/bin .local/share
case $1 in
  goat2)
    repo=goat-si/goat2-releases tag=goat2-v0.1.5 file=install-goat2-server.sh
    hash=76477c93a3bfe36a5c248ad377ce5744b7d5b15d52a6f1126e12024b923de28e
    program=goat2-host path=goat2-host
    args=(serve)
    ;;
  t3code)
    repo=pingdotgg/t3code tag=v0.1.18 file=t3-0.1.18-linux-x64.tar.gz sums=SHA256SUMS
    hash=f0e117ca1fd9319a6161db432f99db7f51ef26d59e1efdb5dd3001eab97f75b2
    program=t3 path=t3
    args=(serve --host 127.0.0.1 --port 3773)
    ;;
  orca)
    repo=stablyai/orca tag=v1.4.329 file=orca-server-linux-x64.tar.gz sums=orca-server-sha256sums.txt
    hash=89c52084f26cd86fb73d9b83814c097b2831b7fbbf7f77461690c52ff1f2f9b9
    program=orca-ide path=bin/orca-ide
    args=(serve --bind 127.0.0.1 --port 6768 --no-pairing)
    ;;
  *) exit 2 ;;
esac
url=https://github.com/$repo/releases/download
dest=$HOME/.local/share/$1-$tag
if [[ $1 == goat2 ]]; then dest=$HOME/.local/share/goat2-host/versions/$tag; fi
bin=$HOME/.local/bin/$program

fetch() { curl --proto '=https' -fsSL --connect-timeout 15 --max-time 600 -o "$1" "$url/$tag/$1"; }
install_server() (
  set -e
  work=$(mktemp -d "$HOME/.local/share/.$1.XXXXXXXX")
  trap 'rm -rf "$work"' EXIT
  cd "$work"
  if [[ $1 == goat2 ]]; then
    fetch "$file"
    echo "$hash  $file" | sha256sum --check -
    # The pinned installer verifies the signed manifest and archive before switching launchers.
    sh "$file" --base-url "$url" --version "$tag" --no-service
  else
    if [[ ! -x $dest/$path ]]; then
      fetch "$sums"
      grep -Fx "$hash  $file" "$sums"
      fetch "$file"
      echo "$hash  $file" | sha256sum --check -
      mkdir tree
      tar -xzf "$file" --strip-components=1 -C tree
      "tree/$path" --version </dev/null >/dev/null
      mv -T tree "$dest"
    fi
    if [[ -e $bin || -L $bin ]]; then
      [[ -L $bin && $(readlink "$bin") == "$HOME/.local/share/$1-"*/"$path" ]] ||
        { echo "Will not replace $bin" >&2; exit 1; }
    fi
    ln -s "$dest/$path" launcher
    mv -T launcher "$bin"
  fi
)
# The machine may start with the network still down. A failed attempt leaves no partial program.
while [[ ! -x $bin || ! $bin -ef $dest/$path ]]; do
  install_server "$1" &
  if ! wait "$!"; then echo "Could not install $1. Trying again in a minute." >&2; sleep 60; fi
done
[[ ${2:-} != --only-get ]] || exit 0
# Some servers print one-time pairing links on startup. Keep them out of the journal.
exec "$bin" "${args[@]}" >/dev/null 2>&1
