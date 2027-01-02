#!/usr/bin/env bash
# Runs one of the servers that only their makers give away, as agent: downloads it into the home of agent,
# checks it, starts it. "agos hello" and agos-check read how it is in /var/lib/NAME/agos-state.
set -euo pipefail
XDG_RUNTIME_DIR=/run/user/$(id -u)
export XDG_RUNTIME_DIR
export DBUS_SESSION_BUS_ADDRESS=unix:path=$XDG_RUNTIME_DIR/bus
export NIX_LD=/run/current-system/sw/share/nix-ld/lib/ld.so
export NIX_LD_LIBRARY_PATH=/run/current-system/sw/share/nix-ld/lib
export PATH="$HOME/.local/bin:/run/current-system/tools/bin:$PATH:/run/wrappers/bin"
case $1 in
  goat2)
    url=https://github.com/goat-si/goat2-releases/releases/download/goat2-v0.1.5
    file=goat2-host-linux-x64.tar.gz mb=164
    hash=6a94c9c297ea436bbae67f0330a5915ac5589b014089b0825d010dd2339c8921
    installer=install-goat2-server.sh
    installer_hash=76477c93a3bfe36a5c248ad377ce5744b7d5b15d52a6f1126e12024b923de28e
    folder=$HOME/.local/share/goat2-host/versions/${url##*/}
    program=$folder/goat2-host
    args=(serve)
    answers() { timeout 5 "$program" status | jq -e .running; }
    ;;
  t3code)
    url=https://github.com/pingdotgg/t3code/releases/download/v0.1.18
    file=t3-0.1.18-linux-x64.tar.gz mb=198
    hash=f0e117ca1fd9319a6161db432f99db7f51ef26d59e1efdb5dd3001eab97f75b2
    folder=$HOME/.local/share/t3code-${url##*/}
    program=$folder/t3
    args=(serve --host 127.0.0.1 --port 3773)
    answers() { curl -fsS --max-time 5 http://127.0.0.1:3773/; }
    ;;
  orca)
    url=https://github.com/stablyai/orca/releases/download/v1.4.329
    file=orca-server-linux-x64.tar.gz mb=75
    hash=89c52084f26cd86fb73d9b83814c097b2831b7fbbf7f77461690c52ff1f2f9b9
    folder=$HOME/.local/share/orca-${url##*/}
    program=$folder/bin/orca-ide
    args=(serve --bind 127.0.0.1 --port 6768 --no-pairing)
    answers() { : <>/dev/tcp/127.0.0.1/6768; }
    ;;
  *) exit 2 ;;
esac
name=$1
link=$HOME/.local/bin/${program##*/}
downloads=$STATE_DIRECTORY/download
# The hash of each file of this version. It is there only after all of them were on the disk.
files=$STATE_DIRECTORY/files-${url##*/}
state() { echo "$*" >"$STATE_DIRECTORY/agos-state.new" && mv "$STATE_DIRECTORY/agos-state.new" "$STATE_DIRECTORY/agos-state"; }
matches() { echo "$2  $1" | sha256sum --check --status 2>/dev/null; }

hashes() { (cd "$1" && find . -type f -print0 | sort -z | xargs -0 sha256sum); }
installed() { [[ -x $program && -e $files ]]; }
# Goes on where the last try stopped, also after a restart. There is no limit for the whole download: a slow
# line gets there. It stops only when nothing comes for a minute.
fetch() { curl --proto '=https' -fsSL --connect-timeout 15 --speed-limit 1 --speed-time 60 -C - -o "$1" "$url/$1"; }
get() { # FILE HASH
  matches "$1" "$2" && return
  fetch "$1" || return
  matches "$1" "$2" && return
  # Nothing can be added to a file that is wrong.
  rm "$1"
  echo "$1 is not the file that agOS has checked" >&2
  return 1
}
install_server() (
  set -e
  mkdir -p "$downloads" "$HOME/.local/bin" "$HOME/.local/share"
  cd "$downloads"
  if ! installed; then
    get "$file" "$hash"
    # What a power cut left, or a file that is damaged.
    rm -rf "$folder" "$files"
    if [[ $name == goat2 ]]; then
      get "$installer" "$installer_hash"
      sh "$installer" --archive "$file" --sha256 "$hash" --version "${url##*/}" --no-service
    else
      rm -rf tree
      mkdir tree
      tar -xzf "$file" --strip-components=1 -C tree
      "tree/${program#"$folder/"}" --version </dev/null >/dev/null
      sync -f tree
      mv -T tree "$folder"
    fi
    hashes "$folder" >"$files.new"
    sync -f "$folder"
    mv "$files.new" "$files"
    sync -f "$files"
  fi
  if [[ ! $link -ef $program ]]; then
    if [[ -e $link && $(readlink "$link") != "${folder%"${url##*/}"}"* ]]; then echo "$link is there already, and agOS did not make it" >&2; exit 1; fi
    ln -sfn "$program" "$link"
  fi
  if [[ $name == goat2 && -x $folder/goat2 ]]; then
    local cli_link=$HOME/.local/bin/goat2
    if [[ ! -e $cli_link || $(readlink "$cli_link" 2>/dev/null || true) == "${folder%"${url##*/}"}"* ]]; then
      ln -sfn "$folder/goat2" "$cli_link"
    fi
  fi
  rm -rf "$downloads"
)

seed_goat2_mcp() {
  local stamp=$STATE_DIRECTORY/mcp-seeded-v1 cli=$folder/goat2 ok=1
  [[ $name == goat2 && ! -e $stamp && -x $cli ]] || return 0
  add_mcp() {
    local srv=$1 bin=$2
    shift 2
    type -P "$bin" >/dev/null 2>&1 || return 0
    "$cli" mcp get "$srv" >/dev/null 2>&1 && return 0
    timeout 15 "$cli" mcp add "$srv" "$@" >/dev/null 2>&1 || ok=0
  }
  add_mcp context7 context7-mcp --stdio context7-mcp
  add_mcp box agos-box --stdio agos-box --arg mcp
  add_mcp agos agos-mcp --stdio agos-mcp
  if ((ok == 1)); then touch "$stamp"; fi
}
reason='' offline='' waiting=''
while ! installed || [[ ! $link -ef $program ]]; do
  install_server >"$STATE_DIRECTORY/log" 2>&1 &
  while kill -0 "$!" 2>/dev/null; do
    size=$(stat -c %s "$downloads/$file" 2>/dev/null || echo 0)
    if [[ $size == "$waiting" ]]; then state "waiting for the network"
    else state "downloading, $((size / 1000000)) of $mb MB${reason:+. The last try: $reason}"; fi
    sleep 1
  done
  code=0
  wait "$!" || code=$?
  ((code != 0)) || break
  waiting=
  # curl found no name or no connection. The machine starts some seconds before its network does.
  if ((code == 6 || code == 7)); then
    offline=${offline:-$SECONDS}
    if ((SECONDS - offline < 120)); then
      waiting=$(stat -c %s "$downloads/$file" 2>/dev/null || echo 0)
      state "waiting for the network"
      sleep 2
      continue
    fi
  else
    offline=
  fi
  reason=$(tail -n 1 "$STATE_DIRECTORY/log")
  state "failed: $reason"
  echo "$reason" >&2
  sleep 20
done

# For an installer, which has nothing to start.
[[ ${2:-} != --only-get ]] || exit 0
# A server that ends again and again keeps its reason until it answers.
grep -qs ^failed "$STATE_DIRECTORY/agos-state" || state starting
cd "$HOME"
started=$SECONDS
# Some print links that let anybody in. The journal does not get them.
"$program" "${args[@]}" >/dev/null 2>&1 &
server=$!
until answers >/dev/null 2>&1; do
  kill -0 "$server" 2>/dev/null || break
  sleep 1
done
if kill -0 "$server" 2>/dev/null; then
  seed_goat2_mcp || true
  state running
  # Orca does not sync the keys that it makes at its first start. Empty after a power cut, they stop it for ever.
  sync -f "$HOME" || true
fi
code=0
wait "$server" || code=$?
state "failed: ${program##*/} ended with code $code after $((SECONDS - started)) s"
if ((SECONDS - started < 60)) && ! hashes "$folder" | cmp -s - "$files"; then
  rm "$files"
  state "failed: a file of ${program##*/} is damaged, so the next try downloads it again"
fi
exit 1
