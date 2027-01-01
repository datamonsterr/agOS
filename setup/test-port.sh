#!/usr/bin/env bash
# dev/vm talks only to the VM of its own folder, also when two worktrees want the same port. The VMs are small
# programs that listen on their port. Each connection is a real SSH, and as in the real ones, each disk has its own
# host key, and everybody may log in.
set -euo pipefail
# What a person has set for the own programs. With CDPATH, "cd one" can go to another folder.
unset CDPATH BASH_ENV "${!AGOS_@}" "${!SSH_@}" "${!QEMU_@}"
cd "$(dirname "$0")/.."
# White space, as the PATH of some people has.
PATH="$PATH:/usr/sbin:/opt/white space"
root=$PWD dir=$(realpath "$(mktemp -d)") failed=0
# "started" has the number of each process of this test, and when it began: somebody else can get the number later.
alive() { [[ -n $2 && $(cut -d' ' -f22 "/proc/$1/stat" 2>/dev/null) == "$2" ]]; }
end_all() { local pid since; while read -r pid since; do ! alive "$pid" "$since" || kill -KILL "$pid" 2>/dev/null || true; done <"$dir/started"; }
: >"$dir/started"
trap 'end_all; rm -rf "$dir"' EXIT
[[ $dir =~ ^[A-Za-z0-9/._+-]+$ ]] || { echo "wrong: this test cannot work in $dir. Set another TMPDIR"; exit 1; }
cd "$dir"
# As root, dev/vm starts the VM as another user, who must reach this folder.
chmod 711 "$dir"
: >heard
# Nobody else may write a number there.
((EUID)) || chown 1000 started heard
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
# As root, dev/vm starts the VM as this user, and sshd lets only its own user in.
user=$EUID
((user)) || user=1000
user=$(awk -F: -v id="$user" '$3 == id { print $1; exit }' /etc/passwd)
[[ -n $user ]] || { echo "wrong: no user has the number that dev/vm gives to a VM"; exit 1; }
cat >listen.py <<END
import os, re, socket, subprocess, sys
# Like QEMU: it ends when somebody has the port.
port = int(re.search(r"127\.0\.0\.1:(\d+)-", os.environ["QEMU_NET_OPTS"]).group(1))
server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
try:
    server.bind(("127.0.0.1", port))
except OSError:
    sys.exit(f"Could not set up host forwarding rule for {port}")
disk = os.environ["NIX_DISK_IMAGE"]
if not os.path.exists(disk):
    subprocess.run(["ssh-keygen", "-qt", "ed25519", "-N", "", "-f", disk], check=True)
with open("sshd", "w") as file:
    file.write(f"""HostKey {disk}
AuthorizedKeysFile $dir/client.pub
StrictModes no
UsePAM no
PermitUserRC no
SetEnv HOME=$dir
ForceCommand $dir/guest {os.getcwd()} root=x {os.environ.get("QEMU_KERNEL_PARAMS", "")}
""")
server.listen(20)
if sys.argv[1:2] == ["-pidfile"]:
    with open(sys.argv[2], "w") as file:
        file.write(f"{os.getpid()}\n")
while True:
    client, _ = server.accept()
    subprocess.Popen(["$(command -v sshd)", "-i", "-f", "sshd"], stdin=client, stdout=client, stderr=subprocess.DEVNULL)
    client.close()
END
# The inside of a VM. It writes down what it was told. "whoami" prints the folder of the VM that answers.
cat >guest <<END
#!$(command -v bash)
PATH=$(printf %q "$PATH")
me=\$1 command=\$SSH_ORIGINAL_COMMAND
shift
echo "\${me##*-} \${command%%\$'\\n'*}" >>"$dir/heard"
case \$command in
  true) ;;
  whoami) echo "\$me" ;;
  *cmdline*) exec bash -c "\${command//\/proc\/cmdline/<(echo "\$*")}" ;;
  *) cat >/dev/null ;;
esac
END
# As in the real one, QEMU is the child of a launcher, which has one more helper and ends after QEMU. Also another
# port goes to the VM, as somebody may add one.
cat >system/bin/run-test-vm <<END
#!/usr/bin/env bash
mark \$\$
command sleep 300 &
helper=\$!
echo \$helper >helper
mark \$helper
(exec -a qemu-test python3 "$dir/listen.py" \$QEMU_OPTS -netdev "user,id=user.0,hostfwd=tcp:127.0.0.1:1-:2222,\$QEMU_NET_OPTS" -append "root=x \$QEMU_KERNEL_PARAMS") &
mark \$!
wait \$!
kill \$helper
END
ssh-keygen -qt ed25519 -N '' -f client
chmod 644 client.pub
printf '#!/bin/sh\nprintf "%%s\\n" "%s" "%s" "%s"\n' "$dir/system" "$dir/client" "$dir/system" >bin/nix
printf '#!/bin/sh\necho 1000\n' >bin/stat
# The real one. With the settings of this person, all commands to one port share a connection.
printf 'ControlMaster auto\nControlPath %s/shared-%%p\nControlPersist 20\n' "$dir" >settings
cat >bin/ssh <<END
#!/usr/bin/env bash
ssh=("$(command -v ssh)" -F "$dir/settings" "\${@/#agent@/$user@}")
[[ -e "$dir/slow" && "\$*" == *accept-new* ]] || exec "\${ssh[@]}"
# The answer is there, and dev/vm gets it later.
mv "$dir/slow" "$dir/asked"
"\${ssh[@]}"
status=\$?
touch "$dir/answered"
for ((i = 0; i < 300; i++)); do [[ ! -e "$dir/go" ]] || break; command sleep 0.1; done
exit "\$status"
END
cat >bin/mark <<END
#!/usr/bin/env bash
echo "\$1 \$(cut -d' ' -f22 "/proc/\$1/stat" 2>/dev/null)" >>"$dir/started"
END
chmod +x guest bin/* system/bin/* one/dev/*
cp -r one two
export AGOS_VMS=$dir/vms AGOS_FREE_MB=0 PATH=$dir/bin:$PATH
# A wait of 90 s is over after some turns.
echo 'sleep() { command sleep 0.2; SECONDS=$((SECONDS + 5)); }' >hurry
# It looks for a free port a moment too early, when the other VM does not have it yet.
{ cat hurry; echo 'grep() { [[ $* != */proc/net/tcp* ]] && command grep "$@"; }'; } >same-moment

vm() { (cd "$1" && shift && BASH_ENV=${early:-$dir/hurry} dev/vm "$@") </dev/null; }
who() { vm "$1" ssh whoami 2>log || echo nobody; }
say() { if [[ -z $2 ]]; then echo "ok: $1"; else echo "wrong: $1. $2:"; sed 's/^/  /' log; failed=1; fi; }
# What the VM of this folder heard. The question whose VM it is may come from everybody.
told() { grep "^${1##*-} " heard | grep -v ' grep -qF .agos\.vm=' || true; }
heard() { grep "^${1##*-} " heard || true; }
one=$(vm one state) two=$(vm two state)
out=
vm one >log 2>&1 || out="The first one did not start"
before=$(told "$one")
vm two >log 2>&1 || out="The second one did not start"
[[ $(told "$one") == "$before" ]] || out="The second one changed the VM of the first one"
[[ $(who one) == "$one" ]] || out="The first one talks to $(who one)"
[[ $(who two) == "$two" ]] || out="The second one talks to $(who two)"
say "two worktrees with the same first port" "$out"

# Our VM ended, and another one has its port now.
out=
vm one off >log 2>&1
cp -r two three
vm three >log 2>&1 || out="The third one did not start"
[[ $(who three) == "$(vm three state)" ]] || out="The third one talks to somebody else"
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
[[ $(who two) == "$two" ]] || out="It talks to somebody else"
say "and the next try takes another port" "$out"
vm one down >log 2>&1; vm two down >log 2>&1

# The window in which QEMU is about to fail: its process is there, and somebody else answers on the port.
out=
vm one >log 2>&1 || out="It did not start"
mkdir -p "$two"
echo "$dir/two" >"$two/path"
cp client "$two/key"
setsid sleep 300 &
mark $!
echo "$! $(cut -d' ' -f22 "/proc/$!/stat") $first" >"$two/process"
before=$(told "$one")
# The second time, it could know the host key of the wrong one.
for i in 1 2; do
  if vm two ssh whoami >log 2>&1; then out="It talks to somebody else, at command $i"; fi
done
[[ $(told "$one") == "$before" ]] || out="It sent a command to the first one"
say "a command while the VM starts" "$out"
vm two down >log 2>&1; vm one down >log 2>&1

# Only the launcher died, and QEMU runs on. Somebody else has the first port.
out=
vm one >log 2>&1 && vm two >log 2>&1 || out="They did not start"
before=$(told "$one")
read -r launcher _ port <"$two/process"
qemu=$(<"$two/pid")
[[ $port != "$first" && $launcher != "$qemu" ]] || out="This shows nothing"
kill -KILL "$launcher"
answer=$(who two)
[[ $answer == "$two" ]] || out="It talks to '$answer'"
vm two >log 2>&1 || out="dev/vm fails"
[[ $(told "$one") == "$before" ]] || out="It changed the VM of the first one"
helper=$(<"$two/helper")
kill -0 "$helper" 2>/dev/null || out="The helper ended before, so this shows nothing"
vm two down >log 2>&1 || out="down fails"
[[ ! -e $two ]] && ! kill -0 "$qemu" 2>/dev/null || out="QEMU still runs"
[[ -z $(ps -o pid= -s "$launcher") ]] || out="A helper still runs"
say "the launcher of a VM died" "$out"

# It is one of ours, and somebody else answers on the port that it names, or it names none. Nobody may guess.
before=$(told "$one")
for net in "hostfwd=tcp:127.0.0.1:$first-:22" "hostfwd=tcp:127.0.0.1:$first-:2222" ""; do
  out=
  mkdir -p "$two"
  echo "$dir/two" >"$two/path"
  cp client "$two/key"
  setsid bash -c 'exec -a qemu-test bash -c "while :; do command sleep 0.1; done" -pidfile "$0" -netdev "$2" -append "agos.vm=$1:"' "$two/pid" "$two" "$net" &
  echo $! >"$two/pid"
  mark $!
  command sleep 0.2
  for command in "ssh whoami" edit ""; do
    # shellcheck disable=SC2086
    if vm two $command >log 2>&1; then out="'dev/vm $command' passed"; fi
  done
  [[ $(told "$one") == "$before" ]] || out="It sent a command to the first one"
  vm two ssh whoami >log 2>&1 || true
  grep -q "does not answer" log || out="${out:-It does not say why}"
  vm two off >log 2>&1 || out="off fails"
  if kill -0 "$!" 2>/dev/null; then out="off left it"; fi
  say "a VM of ours that lost its launcher, with '$net'" "$out"
done
vm two down >log 2>&1; vm one down >log 2>&1

# QEMU died, and its launcher did not see it yet. The VM of another worktree gets the port.
out=
vm one >log 2>&1 || out="The first one did not start"
[[ $(who one) == "$one" ]] || out="The first one does not answer"
read -r launcher _ port <"$one/process"
kill -STOP "$launcher"
kill -KILL "$(<"$one/pid")"
vm two >log 2>&1 || out="The second one did not start"
[[ $(cut -d' ' -f3 "$two/process") == "$port" ]] || out="They have different ports, so this shows nothing"
before=$(heard "$two")
for command in "ssh whoami" edit ""; do
  # shellcheck disable=SC2086
  if vm one $command >log 2>&1; then out="'dev/vm $command' passed"; fi
  [[ $command != ssh* ]] || grep -q '"dev/vm off" and a new start help' log || out="It does not say what helps"
done
[[ $(heard "$two") == "$before" ]] || out="It sent a command to the second one"
[[ $(who two) == "$two" ]] || out="The second one does not answer"
say "QEMU died before its launcher, and another one has its port" "$out"
# Also with the file that lets the other worktree in.
out=
cp "$two/host" "$one/host"
before=$(heard "$two")
for command in "ssh whoami" edit ""; do
  # shellcheck disable=SC2086
  if vm one $command >log 2>&1; then out="'dev/vm $command' passed"; fi
done
[[ $(heard "$two") == "$before" ]] || out="It sent a command to the second one"
say "the host key of another worktree" "$out"
out=
kill -CONT "$launcher"
vm one down >log 2>&1 || out="down fails"
say "down after QEMU died before its launcher" "$out"
vm two down >log 2>&1

# The disk has the host key. A command with the key of a VM before would not reach its own one.
out=
vm one >log 2>&1 || out="It did not start"
key=$(cut -d' ' -f3 "$one/host")
vm one off >log 2>&1
vm one >log 2>&1 || out="It did not start with a new disk"
[[ $(who one) == "$one" ]] || out="It does not answer"
[[ -n $key && $(cut -d' ' -f3 "$one/host") != "$key" ]] || out="It has the same key, so this shows nothing"
say "a new disk has another host key" "$out"
vm one down >log 2>&1

# A command asks the VM whose it is, and gets the answer when a new VM has its place.
out=
vm one >log 2>&1 || out="It did not start"
rm "$one/host"
touch slow
vm one ssh whoami >late 2>&1 &
late=$!
for ((i = 0; i < 100; i++)); do [[ ! -e answered ]] || break; sleep 0.1; done
[[ -e answered ]] || out="Nobody asked, so this shows nothing"
vm one off >log 2>&1
vm one >log 2>&1 || out="The new one did not start"
key=$(<"$one/host")
touch go
if wait "$late"; then out="The late command passed"; fi
grep -q "does not answer" late || out="${out:-The late command does not say why: $(<late)}"
[[ $(<"$one/host") == "$key" ]] || out="It wrote the host key of the VM before"
[[ $(who one) == "$one" ]] || out="The new one does not answer"
[[ -z $(find "$one" -name 'host.*') ]] || out="A file of the late command is left"
say "an answer of the VM before" "$out"

# The agent of a person offers its keys first, and sshd takes six.
out=
for i in {1..7}; do ssh-keygen -qt ed25519 -N '' -f "other$i"; done
ssh-agent -D -a "$dir/agent" >log 2>&1 &
agent=$!
mark "$agent"
for ((i = 0; i < 50; i++)); do if [[ -S agent ]] || ! kill -0 "$agent" 2>/dev/null; then break; fi; sleep 0.1; done
export SSH_AUTH_SOCK=$dir/agent
if ssh-add -q other? 2>>log; then
  [[ $(who one) == "$one" ]] || out="It does not answer"
else
  out="The agent did not start, so this shows nothing"
fi
unset SSH_AUTH_SOCK
read -r _ since < <(grep "^$agent " started)
! alive "$agent" "$since" || kill "$agent"
wait "$agent" 2>/dev/null || true
say "an SSH agent with many keys" "$out"
vm one down >log 2>&1

# An older dev/vm wrote no port, and its VM does not know whose it is.
as=()
((EUID)) || as=(setpriv --reuid=1000 --regid=1000 --clear-groups)
for file in process pid; do
  out=
  mkdir -p "$one"
  # What an older dev/vm did with this folder before.
  echo "$dir/one" >"$one/path"
  cp client "$one/key"
  ((EUID)) || chown 1000 "$one"
  (cd "$one" && NIX_DISK_IMAGE=$one/disk.qcow2 QEMU_NET_OPTS="hostfwd=tcp:127.0.0.1:$first-:22" exec setsid "${as[@]}" bash -c 'exec -a qemu-old python3 "$0" -pidfile "$1"' "$dir/listen.py" "$one/pid") &
  mark $!
  for ((i = 0; i < 50; i++)); do [[ ! -s $one/pid ]] || break; sleep 0.1; done
  if [[ $file == pid ]]; then echo $! >"$one/pid"; else echo "$! $(cut -d' ' -f22 "/proc/$!/stat")" >"$one/process"; fi
  [[ $(who one) == "$one" ]] || out="It does not answer"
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
while read -r pid since; do if alive "$pid" "$since"; then out="$pid still runs"; fi; done <started
say "no VM is left" "$out"
exit "$failed"
