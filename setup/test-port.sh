#!/usr/bin/env bash
# dev/vm talks only to the VM of its own folder, also when two worktrees want the same port. The VMs are small
# programs that listen on their port, and say which one they are. All accept everybody, as the real ones do.
set -euo pipefail
cd "$(dirname "$0")/.."
unset "${!AGOS_@}"
root=$PWD dir=$(realpath "$(mktemp -d)") failed=0
end_all() { local pid; while read -r pid; do kill -KILL "$pid" 2>/dev/null || true; done <"$dir/started"; }
trap 'end_all; rm -rf "$dir"' EXIT
cd "$dir"
# As root, dev/vm starts the VM as another user, who must reach this folder.
chmod 711 "$dir"
: >started
chmod 666 started
mkdir -p vms bin system/bin one/{dev,boxes,core,nix,schema,compose,config,generated}
cp "$root/dev/vm" one/dev/
cp "$root/schema/live-settings.json" one/schema/
# The same first port for each worktree, and another one in each run of this test. Nobody has it, or one of the
# nine after it.
used=$(awk '{ print substr($2, length($2) - 3) }' /proc/net/tcp*)
while first=$((20000 + RANDOM % 10000)); do
  for ((port = first; port < first + 10; port++)); do ! grep -qx "$(printf %04X "$port")" <<<"$used" || continue 2; done
  break
done
sed -i "s/20000 + .* % 20000/$first/" one/dev/vm
grep -q "(($first))" one/dev/vm || { echo "wrong: there is no first port to set"; exit 1; }
touch one/{flake.nix,flake.lock,blood-toolchain.json,version.txt,schema/a.blood,workspace.blood}
echo 'packages: []' >one/config/machines.blood
echo '[{"packages": ["a"]}]' >one/generated/fleet.json
printf '#!/bin/sh\necho 1\n' >one/dev/goals
cat >listen.py <<'END'
import os, re, socket, sys
# Like QEMU: it ends when somebody has the port.
port = int(re.search(r"127\.0\.0\.1:(\d+)-", os.environ["QEMU_NET_OPTS"]).group(1))
server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    server.bind(("127.0.0.1", port))
except OSError:
    sys.exit(f"Could not set up host forwarding rule for {port}")
server.listen(20)
me = f"{os.getcwd()} root=x {os.environ.get('QEMU_KERNEL_PARAMS', '')}\n"
while True:
    client, _ = server.accept()
    try:
        client.sendall(me.encode())
    except OSError:
        pass
    client.close()
END
printf '#!/bin/sh\necho $$ >>"%s/started"\nset -- $QEMU_OPTS\n[ "$1" != -pidfile ] || echo $$ >"$2"\nexec python3 "%s/listen.py"\n' "$dir" "$dir" >system/bin/run-test-vm
printf '#!/bin/sh\nprintf "%%s\\n" "%s" "%s" "%s"\n' "$dir/system" "$dir/one/flake.nix" "$dir/system" >bin/nix
printf '#!/bin/sh\necho 1000\n' >bin/stat
# It writes down what each VM was told. "whoami" prints the folder of the VM that answers.
cat >bin/ssh <<END
#!/usr/bin/env bash
while [[ \$1 != agent@* ]]; do [[ \$1 != -p ]] || port=\$2; shift; done
shift
# Somebody else can have the port, and say nothing.
answer=\$(timeout 5 bash -c 'read -r line <"/dev/tcp/127.0.0.1/\$0" && echo "\$line"' "\$port" 2>/dev/null) || exit 255
read -r me params <<<"\$answer"
case \$* in
  true) ;;
  whoami) echo "\$me" ;;
  *cmdline*) echo "\$params" >"$dir/cmdline.\$\$"; command="\$*"; exec bash -c "\${command//\/proc\/cmdline/$dir/cmdline.\$\$}" ;;
  *) cat >/dev/null; echo "\$*" | head -n 1 >>"$dir/told.\${me##*-}" ;;
esac
END
chmod +x bin/* system/bin/* one/dev/*
cp -r one two
export AGOS_VMS=$dir/vms AGOS_FREE_MB=0 PATH=$dir/bin:$PATH
# A wait of 90 s is over after some turns.
echo 'sleep() { command sleep 0.2; SECONDS=$((SECONDS + 5)); }' >hurry
# It looks for a free port a moment too early, when the other VM does not have it yet.
{ cat hurry; echo 'grep() { [[ $* != */proc/net/tcp* ]] && command grep "$@"; }'; } >same-moment

vm() { (cd "$1" && shift && BASH_ENV=${early:-$dir/hurry} dev/vm "$@") </dev/null; }
say() { if [[ -z $2 ]]; then echo "ok: $1"; else echo "wrong: $1. $2:"; sed 's/^/  /' log; failed=1; fi; }
told() { cat "told.${1##*-}" 2>/dev/null || true; }
one=$(vm one state) two=$(vm two state)
out=
vm one >log 2>&1 || out="The first one did not start"
before=$(told "$one")
vm two >log 2>&1 || out="The second one did not start"
[[ $(told "$one") == "$before" ]] || out="The second one changed the VM of the first one"
[[ $(vm one ssh whoami) == "$one" ]] || out="The first one talks to $(vm one ssh whoami)"
[[ $(vm two ssh whoami) == "$two" ]] || out="The second one talks to $(vm two ssh whoami)"
say "two worktrees with the same first port" "$out"

# Our VM ended, and another one has its port now.
out=
vm one off >log 2>&1
cp -r two three
vm three >log 2>&1 || out="The third one did not start"
[[ $(vm three ssh whoami) == "$(vm three state)" ]] || out="The third one talks to somebody else"
if vm one ssh whoami >log 2>&1; then out="It talks to somebody else"; fi
grep -q "does not run" log || out="${out:-It does not say why}"
say "a VM that ended, and another one has its port" "$out"
vm one >log 2>&1 || say "it starts again" "It failed"
vm three down >log 2>&1; vm two down >log 2>&1; vm one off >log 2>&1

# Both look for a free port before one of them has it.
out=
vm one >log 2>&1 || out="The first one did not start"
before=$(told "$one")
if early=$dir/same-moment vm two >log 2>&1; then out="It says that it started"; fi
[[ $(told "$one") == "$before" ]] || out="It changed the VM of the first one"
grep -q "forwarding rule" log || out="${out:-It does not say why}"
say "two VMs that start at the same moment" "$out"
out=
vm two >log 2>&1 || out="It failed"
[[ $(vm two ssh whoami) == "$two" ]] || out="It talks to somebody else"
say "and the next try takes another port" "$out"
vm one down >log 2>&1; vm two down >log 2>&1

# The window in which QEMU is about to fail: its process is there, and somebody else answers on the port.
out=
vm one >log 2>&1 || out="It did not start"
mkdir -p "$two"
echo "$dir/two" >"$two/path"
setsid sleep 300 &
echo $! >>started
echo "$! $(cut -d' ' -f22 "/proc/$!/stat") $first" >"$two/process"
# Also when "ours" is left from a VM before, with the same number or the same start.
read -r pid since port <"$two/process"
for before in "" "1 $since" "$pid 1"; do
  echo "$before" >"$two/ours"
  if vm two ssh whoami >log 2>&1; then out="It talks to somebody else, and 'ours' was '$before'"; fi
done
say "a command while the VM starts" "$out"
vm two down >log 2>&1; vm one down >log 2>&1

# An older dev/vm wrote no port, and its VM does not know whose it is.
for file in process pid; do
  out=
  mkdir -p "$one"
  # What an older dev/vm did with this folder before.
  echo "$dir/one" >"$one/path"
  (cd "$one" && QEMU_NET_OPTS="hostfwd=tcp:127.0.0.1:$first-:22" exec setsid bash -c 'exec -a qemu-old python3 "$0" -pidfile "$1"' "$dir/listen.py" "$one/pid") &
  echo $! >>started
  for ((i = 0; i < 50; i++)); do [[ $(ssh -p "$first" agent@vm whoami) != "$one" ]] || break; sleep 0.1; done
  if [[ $file == pid ]]; then echo $! >"$one/pid"; else echo "$! $(cut -d' ' -f22 "/proc/$!/stat")" >"$one/process"; fi
  [[ $(vm one ssh whoami 2>log) == "$one" ]] || out="It does not answer"
  say "the VM of an older dev/vm that left only the file '$file'" "$out"
  vm one down >log 2>&1
done

# A process that ends while it is read: the file is there, and empty.
mkdir -p proc/7
: >proc/7/stat
out=
(eval "$(sed -n '/^began() /,/^}/p' one/dev/vm | sed "s|/proc|$dir/proc|")"; began 7 || true) >log 2>&1 || true
[[ ! -s log ]] || out="It says something"
say "a process that disappears while it is read" "$out"

out=
while read -r pid; do if kill -0 "$pid" 2>/dev/null; then out="$pid still runs"; fi; done <started
say "no VM is left" "$out"
exit "$failed"
