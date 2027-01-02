#!/usr/bin/env bash
# A server that the machine downloads: a download goes on where it stopped, a wrong file never starts, and
# its state says what happens. With a program and a curl of our own, so it needs no network.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
pid=
# The child first: without its parent, nobody finds it any more. The parent still writes until it has ended.
finish() {
  [[ -z $pid ]] || { pkill -P "$pid"; kill "$pid"; wait "$pid"; } 2>/dev/null || true
  rm -rf "$work"
}
trap finish EXIT
export HOME=$work/home STATE_DIRECTORY=$work/state
mkdir -p "$HOME/.local/bin" "$STATE_DIRECTORY" "$work/t3"
port=$((20000 + $$ % 20000))
cat >"$work/t3/t3" <<'T3'
#!/usr/bin/env bash
[[ $1 != --version ]] || exit 0
[[ ! -e $HOME/broken ]] || exit 7
exec python3 -m http.server "$5" --bind "$3" --directory "$HOME"
T3
chmod +x "$work/t3/t3"
tar -czf "$work/good" -C "$work" t3
echo "somebody else made this" >"$work/bad"
# Gives what is next in the list: "half" of the file, the "rest" of it, the "bad" one, or no network.
cat >"$HOME/.local/bin/curl" <<'CURL'
#!/usr/bin/env bash
if [[ " $* " != *" -C "* ]]; then exec 3<>"/dev/tcp/127.0.0.1/$PORT"; exit; fi
next=$(head -n 1 "$HOME/next"); sed -i 1d "$HOME/next"
while [[ $1 != -o ]]; do shift; done
have=$(stat -c %s "$2" 2>/dev/null || echo 0) all=$(stat -c %s "$HOME/../good")
echo "$next $have" >>"$HOME/asked"
case $next in
  none) echo "curl: (6) Could not resolve host: github.com" >&2; exit 6 ;;
  bad) cat "$HOME/../bad" >"$2" ;;
  half) head -c $((all / 2)) "$HOME/../good" >"$2"; echo "curl: (18) end of response with bytes missing" >&2; exit 18 ;;
  rest) tail -c "+$((have + 1))" "$HOME/../good" >>"$2" ;;
esac
CURL
chmod +x "$HOME/.local/bin/curl"
cat >"$HOME/.local/bin/sync" <<'SYNC'
#!/usr/bin/env bash
if [[ -e $HOME/.local/share/t3code-v0.1.18 ]]; then echo "after $2"; else echo before; fi >>"$HOME/synced"
SYNC
chmod +x "$HOME/.local/bin/sync"
export PORT=$port
hash=$(sha256sum <"$work/good")
sed -e "/t3-0/,/args=/s/hash=.*/hash=${hash%% *}/" -e "s/3773/$port/" -e 's/sleep 20/sleep 1/' -e 's/offline < 120/offline < 3/' nix/server.sh >"$work/server.sh"
start() { bash "$work/server.sh" t3code >"$work/log" 2>&1 & pid=$!; }
want() { # NAME STATE
  local seen='' i
  for ((i = 0; i < 100; i++)); do
    seen=$(cat "$STATE_DIRECTORY/agos-state" 2>/dev/null || true)
    # shellcheck disable=SC2053
    if [[ $seen == $2 ]]; then echo "ok   $1"; return; fi
    sleep 0.1
  done
  echo "FAIL $1. Its state is \"$seen\""
  cat "$work/log" "$HOME/asked"
  exit 1
}
printf '%s\n' none none bad half >"$HOME/next"
for _ in 1 2 3 4 5; do echo none; done >>"$HOME/next"
start
want "it waits for the network first" "waiting for the network"
want "without a network it says why" "failed: curl: (6) Could not resolve host: github.com"
want "a wrong file is refused" "failed: * is not the file that agOS has checked"
[[ ! -e $HOME/.local/bin/t3 ]] || { echo "FAIL a wrong file started"; exit 1; }
want "a download that stopped says so" "failed: curl: (18)*"
# As a restart of the machine in the middle.
kill "$pid"; wait "$pid" 2>/dev/null || true
echo rest >"$HOME/next"
start
want "it runs after a restart in the middle of the download" running
grep -qxF "rest $(($(stat -c %s "$work/good") / 2))" "$HOME/asked" || { echo "FAIL it began the download again"; cat "$HOME/asked"; exit 1; }
echo "ok   the download went on where it stopped"
[[ $(head -n 1 "$HOME/synced") == before ]] || { echo "FAIL its files were not on the disk before their folder had its name"; exit 1; }
echo "ok   its files are on the disk before their folder has its name"
for _ in 1 2 3 4 5 6 7 8 9 10; do ! grep -qxF "after $HOME" "$HOME/synced" || break; sleep 0.1; done
grep -qxF "after $HOME" "$HOME/synced" || { echo "FAIL what it wrote at its first start is not on the disk"; exit 1; }
echo "ok   what it wrote at its first start is on the disk"
# The console shows the states once, so it says when that was, unless all is well.
mkdir -p "$work/system/units" "$work/system/agos"
touch "$work/system/units/t3code.service"
echo '-A agos-ports -p udp --dport 22 -j ACCEPT' >"$work/system/agos/ports4"
echo 1 >"$work/version"
printf '#!/bin/sh\necho active\n' >"$HOME/.local/bin/systemctl"
printf '#!/bin/sh\necho "2: eth0    inet 192.0.2.15/24 scope global eth0"\n' >"$HOME/.local/bin/ip"
chmod +x "$HOME/.local/bin/"{systemctl,ip}
hello() {
  sed -e "s|/run/current-system|$work/system|; s|/etc/agos/version|$work/version|; s|/var/lib/\$server|$STATE_DIRECTORY|; /^login /d" nix/agos/hello.sh |
    PATH=$HOME/.local/bin:$PATH bash -euo pipefail >"$work/hello"
  grep -qE "$1" "$work/hello" || { echo "FAIL $2"; cat "$work/hello"; exit 1; }
  echo "ok   $2"
}
hello "^Run agos hello to see this again" "the console shows servers that run"
hello "^  192\.0\.2\.15$" "the console shows the address of the machine"
echo '-A agos-ports -p tcp --dport 22 -j ACCEPT' >"$work/system/agos/ports4"
hello "^  ssh agent@192\.0\.2\.15$" "the console offers SSH only for TCP 22"
cp "$STATE_DIRECTORY/agos-state" "$work/state-before"
echo "downloading, 1 of 198 MB" >"$STATE_DIRECTORY/agos-state"
hello "^This was at [0-9:]{8}\. Run agos hello to see how the servers are now" "the console says that a download goes on after it"
mv "$work/state-before" "$STATE_DIRECTORY/agos-state"
pkill -P "$pid"
want "a server that ends says how" "failed: t3 ended with code * after * s"
wait "$pid" || true
touch "$HOME/broken"
start
wait "$pid" || true
want "one that ends again and again keeps its reason" "failed: t3 ended with code 7 after * s"
rm "$HOME/broken"
# As a power cut leaves it: the file has its name and its rights, and nothing in it.
program=$HOME/.local/share/t3code-v0.1.18/t3
truncate -s 0 "$program"
echo rest >"$HOME/next"
start
wait "$pid" || true
want "a damaged file is found" "failed: a file of t3 is damaged*"
start
want "it is downloaded again, and runs" running
pkill -P "$pid" 2>/dev/null || true; kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; pid=

# Verify goat2 MCP seeding registers context7, box, and agos once and creates mcp-seeded-v1.
gwork=$work/goat2-mcp
mkdir -p "$gwork/bin" "$gwork/folder" "$gwork/state"
for b in context7-mcp agos-box agos-mcp; do
  printf '#!/bin/sh\nexit 0\n' >"$gwork/bin/$b"
  chmod 755 "$gwork/bin/$b"
done
cat >"$gwork/folder/goat2" <<'G2'
#!/usr/bin/env bash
case $1:$2 in
  mcp:get) grep -qxF "$3" "$GOAT2_SEEN" 2>/dev/null ;;
  mcp:add) echo "$3" >>"$GOAT2_SEEN"; echo "$*" >>"$GOAT2_LOG" ;;
esac
G2
chmod 755 "$gwork/folder/goat2"
seed_fn=$(sed -n '/^seed_goat2_mcp()/,/^}/p' nix/server.sh)
GOAT2_SEEN=$gwork/seen GOAT2_LOG=$gwork/log STATE_DIRECTORY=$gwork/state PATH=$gwork/bin:$PATH \
  bash -euo pipefail -c "$seed_fn; name=goat2 folder='$gwork/folder'; seed_goat2_mcp; seed_goat2_mcp"
[[ -f $gwork/state/mcp-seeded-v1 ]]
[[ $(wc -l <"$gwork/log") == 3 ]]
grep -qxF "mcp add context7 --stdio context7-mcp" "$gwork/log"
grep -qxF "mcp add box --stdio agos-box --arg mcp" "$gwork/log"
grep -qxF "mcp add agos --stdio agos-mcp" "$gwork/log"
echo "ok   goat2 seeds context7, box, and agos MCP servers once"
