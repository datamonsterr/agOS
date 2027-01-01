#!/usr/bin/env bash
# dev/compare refuses only what is slower in every round, each with new VMs, and leaves no VM behind. The VMs
# are replaced by files: "edits" has what each edit of a start prints, one line for each start.
set -euo pipefail
cd "$(dirname "$0")/.."
# Nothing from outside may change what this tests.
unset "${!AGOS_@}" PAIRS
root=$PWD dir=$(realpath "$(mktemp -d)")
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir"/{dev,.agos/base/dev,ours/other,named}
# An older dev/vm has its files in this folder. Ours never does, so it stays empty to the end.
export AGOS_STATE=$dir/named
cp dev/compare "$dir/dev/"
cd "$dir"
cat >dev/vm <<'END'
#!/usr/bin/env bash
#   dev/vm edit
[[ ${1:-} != state ]] || { echo "$PWD/ours"; exit; }
# The other version starts and edits, and only our dev/vm stops.
[[ $PWD != */.agos/base || ${1:-} != @(off|down) ]] || echo "$1" >>"$AGOS_STATE/downs-by-itself"
if [[ $PWD == */.agos/base ]]; then cd "$AGOS_STATE"; elif [[ ${1:-} == down && ${2:-} == other ]]; then cd ours/other; else cd ours; fi
case ${1:-loop} in
  edit)
    echo edit >>turns
    now=$(sed -n "$(wc -l <starts) p" edits | cut -d' ' -f"$(wc -l <turns)")
    # The worst way to fail: with a time that looks good.
    [[ $now != fails ]] || { echo 100; exit 1; }
    [[ $now != two-lines ]] || now=$'120\n100 50'
    echo "$now"
    ;;
  loop)
    [[ ! -s running ]] || exit 0
    # A start that hangs says its number, so that the test can look for it.
    [[ $(<boot) != hangs ]] || { echo $$ >hangs; exec sleep 300; }
    sleep "$(<boot)"
    echo start >>starts
    : >turns
    [[ $(sed -n "$(wc -l <starts) p" edits) != no-start ]] && echo yes >running
    ;;
  off) : >running ;;
  down) [[ ! -s boot || $(<boot) == 0 ]] || sleep 0.3; : >running; echo down >>downs ;;
esac
END
chmod +x dev/vm
cp dev/vm .agos/base/dev/
ours=ours base=ours/other failed=0
say() { # NAME PROBLEM
  if [[ -z $2 ]]; then echo "ok: $1"; else echo "wrong: $1. $2:"; sed 's/^/  /' log; failed=1; fi
}
prepare() { # OLD-EDITS NEW-EDITS: "/" is between two starts
  local folder
  for folder in "$ours" "$base"; do : | tee "$folder/starts" "$folder/turns" "$folder/running" "$folder/downs-by-itself" >"$folder/downs"; echo 0 >"$folder/boot"; done
  tr / '\n' <<<"$1" >"$base/edits"
  tr / '\n' <<<"$2" >"$ours/edits"
}
compare() { # NAME PAIRS STATUS STARTS CHANGES OLD-EDITS NEW-EDITS
  local status=0 out=
  prepare "$6" "$7"
  PAIRS=$2 dev/compare >log 2>&1 || status=$?
  case $3 in
    broken) ((status != 0 && status != 3)) || out="Broken is not slow, and the status was $status" ;;
    *) ((status == $3)) || out="Wanted the status $3 and not $status" ;;
  esac
  [[ $(wc -l <"$ours/starts") == "$4" && $(wc -l <"$base/starts") == "$4" ]] || out="Wanted $4 starts of each VM"
  [[ $(sed -n 's/^change: \(.*\) %.*/\1/p' log | sed 's/\.0$//' | paste -sd' ') == "$5" ]] || out="Wanted the changes '$5'"
  [[ ! -s $base/downs-by-itself ]] || out="The dev/vm of the other version stopped its VM, and not ours"
  [[ ! -s $ours/downs ]] || out="It deleted the folder of our VM, where a test may run"
  [[ ! -s $base/running ]] || out="The other VM still runs"
  say "$1" "$out"
}
same="100 100 100 100" slow="120 120 120 120"
compare "as fast, so one round is enough" "3 4" 0 1 "0" "$same" "$same"
compare "exactly 10% slower is allowed" "3 4" 0 1 "10" "$same" "110 110 110"
compare "a little more than 10% is not" "3" 3 1 "10.1" "1500 1500 1500" "1651 1651 1651"
compare "a little faster" "3" 0 1 "-0.5" "1000 1000 1000" "995 995 995"
compare "slow once, then not" "3 4" 0 2 "20 0" "$same/$same" "$slow/$same"
compare "slow in each round" "3 4" 3 2 "20 20" "$same/$same" "$slow/$slow"
compare "the slow pairs of the first round do not count in the second" "3 4" 0 2 "20 0" "$same/$same" "$slow/100 100 120 120"
compare "and the fast ones do not save it" "5 3" 3 2 "20 20" "$same 100/$same" "100 100 120 120 120/100 120 120"
compare "one number gives no second chance" "3" 3 1 "20" "$same/$same" "$slow/$same"
compare "half of the pairs are slow" "4" 0 1 "0" "$same" "100 100 120 120"

# In the first pair the old version starts, and in the second one the new one.
for bad in fails 0 two-lines 1000000000000000000; do
  for turn in "$bad 120 120 120" "120 $bad 120 120"; do
    compare "'$bad' as a new time: $turn" "4 4" broken 1 "" "$same/$same" "$turn/$same"
    compare "'$bad' as an old time: $turn" "4 4" broken 1 "" "$turn/$same" "$same/$same"
    compare "'$bad' as a new time in the second round: $turn" "4 4 4" broken 2 "20" "$same/$same/$same" "$slow/$turn/$same"
    compare "'$bad' as an old time in the second round: $turn" "4 4 4" broken 2 "20" "$same/$turn/$same" "$slow/$slow/$same"
  done
done
compare "a wrong time stops it before the next edit" "4 4" broken 1 "" "0 $same" "$same"
[[ ! -s $ours/turns ]] || say "nothing runs after a wrong time" "Our VM had a turn"
# The first line still fits into the file, and the one with the result does not.
prepare "$same" "$same"
head -c $((1024 - 26)) /dev/zero >full
status=0
(trap '' XFSZ; ulimit -f 1; PAIRS=1 dev/compare >>full 2>log) || status=$?
out=
((status == 2)) || out="Wanted the status 2 and not $status"
[[ $(tail -c 26 full) == "before 100 ms, now 100 ms" ]] || out="It stopped before the result, so this shows nothing"
say "the disk is full when it prints the result" "$out"
compare "the other version does not start" "3 4" broken 1 "" "no-start" "$same"
compare "it does not start for the second round" "3 4 4" broken 2 "20" "$same/no-start/$same" "$slow/$same/$same"

# No round at all would be a pass.
for bad in " " 0 "5 0" x "*"; do
  prepare "$same" "$same"
  out=''
  if PAIRS=$bad dev/compare >log 2>&1; then out="It passed"; fi
  [[ ! -s $ours/starts ]] || out="It started a VM"
  say "PAIRS='$bad' is refused" "$out"
done

# The other version starts in the background. When we stop before it is there, it must not stay.
left() { # NAME COMMAND...
  local name=$1 out=
  shift
  if "$@" >log 2>&1; then out="It passed"; fi
  sleep 1.2
  [[ -s $base/starts ]] || out="The other VM never started, so this shows nothing"
  [[ ! -s $base/running ]] || out="The other VM still runs"
  say "$name" "$out"
}
prepare "$same" "no-start"; echo 1 >"$base/boot"
left "our VM does not start, and the other one is slow" dev/compare
prepare "$same" "$same"; echo 1 >"$base/boot"
left "somebody stops all of it" timeout 0.4 dev/compare
prepare "$same" "$same"; echo 1 >"$base/boot"
left "somebody stops only dev/compare" timeout --foreground 0.4 dev/compare
stop_twice() { # The first one starts the cleanup.
  local ours
  dev/compare &
  ours=$!
  sleep 0.4
  kill "$ours"
  for signal in TERM INT HUP; do sleep 0.3; kill -"$signal" "$ours"; done
  wait "$ours"
}
prepare "$same" "$same"; echo 1 >"$base/boot"
left "somebody stops it again during the cleanup" stop_twice
prepare "$same" "no-start"; echo hangs >"$base/boot"
out=
# The 100 s that it waits are over after some turns.
echo 'sleep() { command sleep "$@"; SECONDS=$((SECONDS + 20)); }' >hurry
BASH_ENV=$dir/hurry timeout -s KILL 5 dev/compare >log 2>&1 || (($? != 137)) || out="It waits for ever"
if kill -KILL "$(<"$base/hangs")" 2>/dev/null; then out="${out:-The start still runs}"; fi
[[ -s $base/downs ]] || out="${out:-The other VM was not stopped}"
say "the start of the other version hangs" "$out"

judge() { # NAME STATUS PAIRS
  local status=0
  printf '%b' "$3" | PATH=${tools:-}$PATH dev/compare judge >log 2>&1 || status=$?
  if ((status == $2)); then say "$1" ""; else say "$1" "Wanted the status $2 and not $status"; fi
}
judge "one slow moment does not decide" 0 '100 109\n100 90\n100 300\n'
judge "slower has its own status" 3 '100 111\n100 90\n100 300\n'
judge "nothing to judge" 2 ''
judge "a last line without its end counts" 3 '100 111\n100 100\n100 120'
# Nothing that breaks in the judge may look like a verdict.
for tool in sort sed; do
  mkdir "no-$tool"
  printf '#!/bin/sh\nexit 1\n' >"no-$tool/$tool"
  chmod +x "no-$tool/$tool"
  tools=$dir/no-$tool: judge "slower, and $tool is broken" 3 '100 111\n100 120\n'
  tools=$dir/no-$tool: judge "as fast, and $tool is broken" 0 '100 100\n100 100\n'
done
for bad in "0 100" "100 0" "100 " " 100" "-5 100" "100 -5" "1.5 100" "100 oops" "08 100" "100 100 100" "1000000000000000000 100" "100 1000000000"; do
  judge "'$bad' is not two times" 2 "100 100\n$bad\n100 100\n"
done

# The real dev/vm. A test in it has its files in the same folder as the VM, also when a new VM does not start.
folder_of() { # WORKTREE
  local sum
  sum=$(cksum <<<"$1")
  echo "$AGOS_VMS/agos-vm-$EUID-${sum%% *}"
}
export AGOS_VMS=$dir/vms AGOS_FREE_MB=0
state=$(folder_of "$dir/vm")
mkdir -p vm/{dev/tests,boxes,core,nix,schema,compose,config,generated,bin} "$state"
cp "$root/dev/vm" vm/dev/
cp "$root/schema/live-settings.json" vm/schema/
cd vm
touch flake.nix flake.lock blood-toolchain.json version.txt schema/a.blood workspace.blood
echo 'packages: []' >config/machines.blood
echo '[{"packages": ["a"]}]' >generated/fleet.json
printf '#!/bin/sh\necho 1\n' >dev/goals
mkdir -p system/bin
# It hangs, and gives no sign of its own.
printf '#!/bin/sh\ntouch "$NIX_DISK_IMAGE"\necho "-m 2048 ,size=2048M," >memory\necho "$QEMU_KERNEL_PARAMS" >params\necho $$ >hangs\necho $$ >>"%s"\nset -- $QEMU_OPTS\n[ "$1" != -pidfile ] || echo $$ >"$2"\nexec sleep 300\n' "$dir/started" >system/bin/run-test-vm
printf '#!/bin/sh\nprintf "%%s\\n" "%s" "%s" "%s"\n' "$PWD/system" "$PWD/flake.nix" "$PWD/system" >bin/nix
printf '#!/bin/sh\nexit 1\n' >bin/ssh
# As root, dev/vm starts the VM as another user, who must reach this folder. There may be no KVM here.
chmod 711 "$dir"
printf '#!/bin/sh\necho 1000\n' >bin/stat
chmod +x dev/* bin/* system/bin/*
touch "$state"/{out,start} ../started
chmod 666 ../started
pwd >"$state/path"
# The VM of a folder that is gone. Only in our own place: this test must not touch a real VM.
mkdir -p "../vms/agos-vm-$EUID-1"
echo "$dir/gone" >"../vms/agos-vm-$EUID-1/path"
# It waits 90 s for a VM. This makes them short. With the pause in "cd", what it starts next begins later than
# the VM itself, so it must not write down the wrong one of both.
cat >pauses <<'END'
cd() { builtin cd "$@" && command sleep 0.05; }
sleep() { command sleep 0.2; SECONDS=$((SECONDS + 10)); }
END
out=
if BASH_ENV=$PWD/pauses PATH=$PWD/bin:$PATH dev/vm >../log 2>&1; then out="It passed"; fi
cd ..
grep -q '^FAIL S1.1  the VM did not start' log || out="It failed for another reason"
[[ -e $state/out && -e $state/start ]] || out="It deleted the files of the test that runs"
[[ ! -e $state/disk.qcow2 ]] || out="Its disk is still there"
[[ -s $state/hangs ]] || out="The VM never started, so this shows nothing"
if kill -KILL "$(<"$state/hangs")" 2>/dev/null; then out="It still runs"; fi
[[ ! -e vms/agos-vm-$EUID-1 ]] || out="It looked for the VMs of deleted folders in the real place"
say "a VM that does not start takes only its disk along" "$out"

# The number of a VM that ended can belong to somebody else. "off" and "down" leave them alone.
foreign() { # NAME WHO: a function that starts it in the background, and writes the files of the VM
  local command out folder
  for command in off down orphans; do
    out='' folder=$state
    [[ $command != orphans ]] || folder=$dir/vms/agos-vm-$EUID-2
    mkdir -p "$folder"
    echo "$dir/vm" >"$folder/path"
    "$2" "$folder"
    if [[ $command == orphans ]]; then
      echo "$dir/gone" >"$folder/path"
      (cd vm && dev/vm down) >log 2>&1
      [[ ! -e $folder ]] || out="It did not look at this folder"
    else
      (cd vm && dev/vm "$command") >log 2>&1
    fi
    kill "$!" 2>/dev/null || out="It stopped somebody else"
    wait "$!" 2>/dev/null || true
    say "$1, $command" "$out"
  done
}
# Each has its own session, because a broken dev/vm ends all of it, and that would be this test and its caller.
old_file() { setsid sleep 300 & echo $! >"$1/pid"; }
new_file() { setsid sleep 300 & echo "$! 1" >"$1/process"; }
no_time() { setsid sleep 300 & echo "$!" >"$1/process"; }
same_environment() { QEMU_OPTS="-pidfile $1/pid" setsid sleep 300 & }
# Not "sleep" with another name: where all of coreutils is one program, it looks at its name.
named_like_it() { setsid bash -c 'exec -a "$0" bash -c "while :; do sleep 0.1; done"' "qemu -pidfile $1/pid" & echo $! >"$1/pid"; }
foreign "the old file has the number of somebody else" old_file
foreign "the file has the number of somebody else" new_file
foreign "the file has no time" no_time
foreign "somebody has the environment of the VM" same_environment
foreign "somebody has almost the name of the VM" named_like_it

# An older dev/vm started it, in this folder.
mkdir -p "$state"
echo "$dir/vm" >"$state/path"
cat >qemu-old <<'END'
#!/usr/bin/env bash
while :; do sleep 0.1; done
END
setsid bash -c 'exec -a qemu-old bash qemu-old -pidfile "$0"' "$state/pid" &
echo $! >"$state/pid"
sleep 0.2
out=
(cd vm && dev/vm off) >log 2>&1
if kill -KILL "$!" 2>/dev/null; then out="It still runs"; fi
say "the VM of an older dev/vm stops" "$out"

# Both files are there. What ends the VM must not go on with the other one, and leave a helper of the first.
setsid bash -c '(trap "" TERM; echo $BASHPID >helper; exec sleep 300) & wait' &
sleep 0.2
echo "$! $(cut -d' ' -f22 "/proc/$!/stat")" >"$state/process"
setsid bash -c 'exec -a qemu-old bash qemu-old -pidfile "$0"' "$state/pid" &
echo $! >"$state/pid"
sleep 0.2
out=
(cd vm && dev/vm off) >log 2>&1
if kill -KILL "$(<helper)" 2>/dev/null; then out="A helper of the VM still runs"; fi
kill -KILL "$!" 2>/dev/null || true
wait "$!" 2>/dev/null || true
say "the files of an older and of a new VM" "$out"

# "down" ends the VM of the other version too, which is inside our folder, and nothing beside it.
fake() { # FOLDER WORKTREE: a VM that runs there
  mkdir -p "$1"
  echo "$2" >"$1/path"
  setsid sleep 300 &
  echo "$! $(cut -d' ' -f22 "/proc/$!/stat")" >"$1/process"
}
alive() { kill -0 "$(cut -d' ' -f1 "$1")" 2>/dev/null; }
end() {
  kill -KILL "$(cut -d' ' -f1 "$1")" 2>/dev/null || true
  wait "$(cut -d' ' -f1 "$1")" 2>/dev/null || true
}
mkdir -p vm/.agos/base vm2
cp dev/compare vm/dev/
cp -r vm/{dev,boxes,core,nix,schema,compose,config,generated,*.*} vm/.agos/base/
both() { # Our VM and the one of the other version
  fake "$state" "$dir/vm"
  fake "$state/other" "$dir/vm/.agos/base"
  cp "$state/process" first
  cp "$state/other/process" inner
}
both
fake "$state-base" "$dir/vm2"
mkdir -p "$state-copy"
touch "$state-copy/mine"
out=
(cd vm && dev/vm down) >log 2>&1 || out="It failed"
if alive first || alive inner; then out="It left a VM"; fi
[[ ! -e $state ]] || out="Its folder is still there"
say "down ends both VMs" "$out"
out=
[[ -e $state-base/path ]] && alive "$state-base/process" || out="It is gone"
say "down leaves the VM of a worktree with a name like ours" "$out"
out=
[[ -e $state-copy/mine ]] || out="It is gone"
say "down leaves a folder with a name like ours" "$out"
end first; end inner; end "$state-base/process"

for folder in vm vm/.agos/base; do
  both
  out='' command="down other"
  [[ $folder == vm ]] || command=down
  # shellcheck disable=SC2086
  (cd "$folder" && dev/vm $command) >log 2>&1 || out="It failed"
  if alive inner; then out="It still runs"; fi
  [[ ! -e $state/other ]] || out="Its folder is still there"
  alive first && [[ -e $state/path ]] || out="Our VM is gone"
  say "$command in $folder ends only the VM of the other version" "$out"
  end first; end inner
done

# A new VM for a test. It stops at the build, which comes after that.
both
mkdir -p no-nix
printf '#!/bin/sh\nexit 1\n' >no-nix/nix
# The real lock can belong to a test that runs this one.
printf '#!/bin/sh\n' >no-nix/flock
chmod +x no-nix/*
echo 'tests() { :; }' >vm/dev/tests/none.sh
out=
if (cd vm && PATH=$dir/no-nix:$PATH dev/vm test none) >log 2>&1; then out="It passed"; fi
grep -q '^FAIL -     build' log || out="It failed for another reason"
if alive first || alive inner; then out="It left a VM"; fi
say "dev/vm test ends both VMs first" "$out"
end first; end inner

# This setting of an older dev/vm could name the folder of anybody. Here even one that says it is ours.
both
fake theirs "$dir/vm"
cp theirs/process third
out=
for command in state off down; do
  (cd vm && AGOS_STATE=$dir/theirs dev/vm "$command") >log 2>&1 || out="$command failed"
  [[ $command != state || $(<log) == "$state" ]] || out="state names another folder"
  [[ $command != off ]] || ! alive first || out="off left our VM"
done
[[ ! -e $state ]] || out="down left our folder"
[[ -e theirs/path ]] && alive third || out="It took the folder that AGOS_STATE names"
say "AGOS_STATE from outside changes nothing" "$out"
end first; end inner; end third

# The real dev/compare too, and an SSH that always answers.
# No SSH answers yet.
out=
if (cd vm && BASH_ENV=$PWD/pauses PATH=$PWD/bin:$PATH PAIRS=1 dev/compare) >log 2>&1 </dev/null; then out="It passed"; fi
grep -q '^FAIL -     the VM did not start' log || out="It failed for another reason"
if grep -h '^FAIL S1.1' log vm/.agos/vm-loop vm/.agos/compare.log; then out="It says that S1.1 failed"; fi
say "a VM that does not start in dev/compare says nothing about S1.1" "$out"
(cd vm && dev/vm down) >log 2>&1
printf '#!/bin/sh\ncat >/dev/null\n' >vm/bin/ssh
left_over() { local pid; while read -r pid; do ! kill -0 "$pid" 2>/dev/null || echo "$pid"; done <started; }
real_compare() { # NAME
  local out='' status=0
  : >started
  (cd vm && PATH=$PWD/bin:$PATH PAIRS=1 dev/compare) >log 2>&1 </dev/null || status=$?
  ((status == 0 || status == 3)) && grep -q ^change: log || out="It broke with $status"
  [[ $(wc -l <started) == 2 ]] || out="Wanted two VMs"
  [[ $(left_over | wc -l) == 1 ]] || out="Wanted that only our VM still runs, and not $(left_over | wc -l) of them"
  (cd vm && dev/vm down) >>log 2>&1 || out="down failed"
  [[ -z $(left_over) ]] || out="${out:-A VM is left after down}"
  say "$1" "$out"
  left_over | xargs -r kill -KILL
}
real_compare "dev/compare with the real dev/vm"
# As if each start took 60 s.
cat >slow-start <<'END'
ssh() { [[ ${*: -1} != true ]] || total=$((total - 60000000)); cat >/dev/null; }
END
BASH_ENV=$dir/slow-start real_compare "a start of more than 45 s does not refuse a change"
out=
if grep '^ok   S1.1' vm/.agos/vm-loop >log; then out="It did"; fi
say "and it does not count as S1.1" "$out"

# After a switch to an older branch, its dev/vm must find the VM that ours started. This is how the one of 0.2.0
# does it. Not all of that file: it looks for more VMs in the real place.
cat >old-down <<'END'
set -euo pipefail
state=$1
running() { [[ -e $state/pid ]] && kill -0 "$(<"$state/pid")" 2>/dev/null; }
halt() {
  local pid session
  if running; then
    pid=$(<"$state/pid")
    session=$(ps -o sid= -p "$pid" | tr -d ' ')
    kill "$pid"
    for ((i = 0; i < 50; i++)); do running || break; sleep 0.1; done
    pkill -KILL --session "$session" || true
  fi
}
halt
rm -rf "$state"
END
start_ours() { : >started; (cd vm && QEMU_OPTS="-pidfile $dir/from-outside" PATH=$PWD/bin:$PATH dev/vm) >log 2>&1 </dev/null; }
out=
start_ours || out="It did not start"
[[ $(left_over | wc -l) == 1 ]] || out="Wanted one VM"
bash old-down "$state" >>log 2>&1 || out="It failed"
[[ -z $(left_over) ]] || out="The VM still runs"
[[ ! -e $state ]] || out="Its folder is still there"
say "an older dev/vm stops the VM of this one" "$out"
left_over | xargs -r kill -KILL
out=
[[ ! -e from-outside ]] || out="It used them"
say "QEMU_OPTS from outside are not used" "$out"
# The old one believes the number in this file, also when somebody else has it now.
out=
start_ours || out="It did not start"
[[ -s $state/pid ]] || out="There was no file, so this shows nothing"
(cd vm && dev/vm off) >log 2>&1 || out="off failed"
[[ -z $(left_over) ]] || out="The VM still runs"
[[ ! -e $state/pid ]] || out="Its number is still there"
say "off leaves no number for an older dev/vm" "$out"
left_over | xargs -r kill -KILL

# "off" keeps the disk for "on", and "on" does not wait for an answer.
ours() { (cd vm && PATH=$PWD/bin:$PATH dev/vm "$@") >log 2>&1 </dev/null; }
one_runs() { # STARTS
  local i
  # The VM itself says it a moment after "on".
  for ((i = 0; i < 50; i++)); do (($(wc -l <started) < $1)) || break; sleep 0.1; done
  [[ $(wc -l <started) == "$1" ]] || out="Wanted $1 starts, and not $(wc -l <started)"
  [[ $(left_over | wc -l) == 1 ]] || out="Wanted one VM, and not $(left_over | wc -l)"
}
out=
start_ours || out="It did not start"
echo mine >"$state/disk.qcow2"
ours off || out="off failed"
[[ -z $(left_over) ]] || out="off left the VM"
[[ $(cat "$state/disk.qcow2") == mine ]] || out="off took the disk"
printf '#!/bin/sh\nexit 1\n' >vm/bin/ssh
timeout 5 bash -c 'cd vm && PATH=$PWD/bin:$PATH dev/vm on' >log 2>&1 </dev/null || out="on waits for an answer"
[[ -s $state/process && $(cut -d' ' -f22 "/proc/$(cut -d' ' -f1 "$state/process")/stat") == "$(cut -d' ' -f2 "$state/process")" ]] || out="on did not write down its VM"
printf '#!/bin/sh\ncat >/dev/null\n' >vm/bin/ssh
one_runs 2
[[ $(cat "$state/disk.qcow2") == mine ]] || out="${out:-on took another disk}"
grep -q '^init=/nix/var/nix/profiles/system/init$' "$state/params" || out="on does not start the default system"
say "off keeps the disk, and on starts it again" "$out"
out=
# The start is slow to write down its VM. "on" must not end before that, or "off" would not know it.
echo 'cd() { builtin cd "$@" && { [[ $1 != "${state:-}" ]] || command sleep 0.5; }; }' >slow-cd
BASH_ENV=$dir/slow-cd ours on || out="on failed"
ours off || out="off failed"
sleep 1
[[ -z $(left_over) ]] || out="The VM still runs"
say "off right after on finds the VM" "$out"
out=
start_ours || out="It did not start"
one_runs 1
[[ $(<"$state/disk.qcow2") != mine ]] || out="It has the old disk"
say "after off, the next dev/vm starts a new VM" "$out"
out=
AGOS_VM_MB=4096 ours restart || out="restart failed"
one_runs 2
[[ $(<"$state/memory") == "-m 4096 ,size=4096M," ]] || out="It has another memory: $(<"$state/memory")"
ours restart || out="restart failed"
one_runs 3
[[ $(<"$state/memory") == "-m 2048 ,size=2048M," ]] || out="It keeps the memory: $(<"$state/memory")"
say "restart ends the VM first, and can give it more memory" "$out"
out=
ours port || out="port failed"
[[ $(<log) == $((20000 + $(cksum <<<"$dir/vm" | cut -d' ' -f1) % 20000)) ]] || out="It is another one"
say "the port is the one of this folder" "$out"
# A lock that the caller has open. Ours is file 8, and the one of somebody else has any number.
out=
for command in restart on; do
  (exec 8>lock8 12>lock12; flock 8; flock 12; ours "$command") || out="$command failed"
  for lock in lock8 lock12; do flock -n "$lock" true || out="The VM of $command holds $lock"; done
done
say "the VM holds no lock of the caller" "$out"
ours down || say "down after all of it" "It failed"
[[ -z $(left_over) ]] || say "down after all of it" "A VM is left"
left_over | xargs -r kill -KILL
out=
if ours on; then out="It passed"; fi
grep -q '^There is no VM' log || out="It failed for another reason"
say "on without a VM" "$out"

fake "vms/agos-vm-$EUID-3/other" "$dir/vm/.agos/base"
echo "$dir/gone" >"vms/agos-vm-$EUID-3/path"
cp "vms/agos-vm-$EUID-3/other/process" inner
fake "vms/agos-vm-$EUID-4" "$dir/vm2"
: >"vms/agos-vm-$EUID-4/path"
out=
(cd vm && dev/vm down) >log 2>&1 || out="It failed"
if alive inner; then out="The inner VM still runs"; fi
[[ ! -e vms/agos-vm-$EUID-3 ]] || out="Its folder is still there"
say "the inner VM of a deleted worktree" "$out"
out=
[[ -e vms/agos-vm-$EUID-4/path ]] && alive "vms/agos-vm-$EUID-4/process" || out="It is gone"
say "a VM that is just writing down its worktree is not lost" "$out"
end inner

end "vms/agos-vm-$EUID-4/process"

# The name of the folder is a checksum, and two worktrees can have the same one.
both
echo "$dir/vm2" >"$state/path"
out=
for folder in vm vm/.agos/base; do
  for command in state off "down other" down; do
    # shellcheck disable=SC2086
    if (cd "$folder" && dev/vm $command) >log 2>&1; then out="$command in $folder took it"; fi
  done
done
[[ -e $state/path && -e $state/other/path ]] || out="It is gone"
alive first && alive inner || out="Its VM is gone"
say "the folder of another worktree with the same checksum is refused" "$out"
end first; end inner
rm -rf "$state"
# An older dev/vm wrote no "path".
both
rm "$state/path"
out=
(cd vm && dev/vm down) >log 2>&1 || out="It failed"
if alive first || alive inner || [[ -e $state ]]; then out="It is still there"; fi
say "a folder without a path is ours" "$out"
end first; end inner

# Nothing can end this VM.
cat >cannot <<'END'
kill() { :; }
pkill() { :; }
sleep() { :; }
END
fake "$state" "$dir/vm"
out=
if (cd vm && BASH_ENV=$dir/cannot dev/vm down) >log 2>&1; then out="It passed"; fi
[[ -e $state/process ]] || out="It deleted the folder of a VM that runs"
say "a VM that does not end keeps its folder" "$out"
end "$state/process"
out=$(ls -A named)
say "nothing used the folder that AGOS_STATE names" "$out"
exit "$failed"
