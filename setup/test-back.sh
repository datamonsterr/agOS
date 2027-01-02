#!/usr/bin/env bash
# S5.1: going back does every step that it can, also when one of them fails or hangs. agos-guard gives it 25 s.
# The commands here are not real: each writes down that it ran, and one of them fails or hangs.
set -euo pipefail
cd "$(dirname "$0")/.."
unset "${!AGOS_@}"
dir=$(realpath "$(mktemp -d)")
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/commands"
cat >"$dir/commands/command" <<'STUB'
#!/usr/bin/env bash
# Its first words, without options and places: "systemctl stop", "switch-to-configuration test".
name=${0##*/}
for word; do [[ $word == -* || $word == */* ]] || { [[ $name != systemctl && $name != switch-to-configuration && $name != agos-home ]] || name+=" $word"; break; }; done
echo "$name" >>"$ROOT/ran"
[[ $name != "systemctl restart" ]] || echo "$*" >>"$ROOT/restarted"
if [[ $name == "$BAD" && $HOW == slow ]]; then
  [[ -z ${TEST_HUNG:-} ]] || : >"$TEST_HUNG"
  sleep 9
elif [[ $name == "$BAD" || $BAD == "every systemctl" && $name == systemctl* ]]; then
  if [[ $HOW != fails ]]; then
    [[ -z ${TEST_HUNG:-} ]] || : >"$TEST_HUNG"
    exec sleep 60
  fi
  echo "$name does not work" >&2
  exit 1
fi
case $name in
  nix-env)
    cd "$ROOT/nix/var/nix/profiles"
    case $3 in
      --switch-generation) ln -sfn "system-$4-link" system ;;
      --set)
        n=$(($(ls | grep -o "[0-9]*" | sort -n | tail -n 1) + 1))
        ln -s "$4" "system-$n-link" && ln -sfn "system-$n-link" system ;;
      --delete-generations) for n in "${@:4}"; do mv "system-$n-link" "$ROOT/gone"; done ;;
    esac ;;
  "switch-to-configuration boot")
    if [[ -e $ROOT/boot/loader ]]; then exec python3 -IS "${ROOT%/*}/builder" "$ROOT" "${0%/bin/*}"; fi
    echo "linux /kernel init=$ROOT/nix/var/nix/profiles/system/init" >"$ROOT/boot/grub/grub.cfg" ;;
  "systemctl list-units") echo "bad.service loaded active running" ;;
  "systemctl show")
    case "$*" in
      *ActiveState*two.service*) echo failed ;;
      *ActiveState*) echo active ;;
      *RefuseManualStop*) printf 'Type=simple\nRefuseManualStop=no\nRemainAfterExit=no\n' ;;
      *TriggeredBy*) echo two.socket ;;
      *Result*) echo service-start-limit-hit ;;
    esac ;;
  "switch-to-configuration test") ln -sfn "${0%/bin/*}" "$ROOT/run/current-system" ;;
esac
STUB
chmod +x "$dir/commands/command"
# The menu of UEFI: the last 20 systems, each with a name from its text and maybe a count of its starts, as in
# systemd-boot-builder.py. What writes loader.conf is from there.
{
  echo "import os, re, sys, hashlib; from pathlib import Path"
  sed -n '/^def write_loader_conf/,/^def get_bootspec/p' core/nixos/modules/system/boot/loader/systemd-boot/systemd-boot-builder.py | sed '$d'
  cat <<'PYTHON'
root, system = Path(sys.argv[1]), sys.argv[2]
LOADER_CONF, TIMEOUT, BOOT_COUNTING, EDITOR, REBOOT_FOR_BITLOCKER, CONSOLE_MODE = root / "boot/loader/loader.conf", 5, True, False, False, "keep"
links = sorted((root / "nix/var/nix/profiles").glob("system-*-link"), key=lambda p: int(p.name.split("-")[1]))[-20:]
default, keep, entries = None, set(), root / "boot/loader/entries"
for link in links:
    text = f"version {link.name}\noptions init={os.path.realpath(link)}/init quiet\n"
    name = "nixos-" + hashlib.sha256(text.encode()).hexdigest()
    old = [p.name for p in entries.iterdir() if re.fullmatch(name + r"(\+[0-9]+(-[0-9]+)?)?\.conf", p.name) and p.read_text() == text]
    if not old:
        (entries / f"{name}.conf").write_text(text)
    keep |= set(old or [f"{name}.conf"])
    if os.path.realpath(link) == system:
        default = f"{name}.conf"
write_loader_conf(default)
for path in entries.iterdir():
    if path.name not in keep:
        path.rename(root / "gone" / path.name)
PYTHON
} >"$dir/builder"
for name in systemctl nix-env sync agos-files agos-load-ports agos-check agos-guard unshare; do ln -s command "$dir/commands/$name"; done

# Everything that it reaches on a machine is below $root instead.
machine() { # ROOT BASE [LOADER]
  local root=$1 system n
  rm -rf "$root"
  mkdir -p "$root"/{run,home,boot,gone,nix/var/nix/profiles,etc/agos,base}
  touch "$root/etc/agos/version"
  for system in good bad; do
    # Nothing wants "quiet": a timer would start it.
    mkdir -p "$root/$system"/{etc,agos,bin,sw/bin,units/multi-user.target.wants,files}
    if [[ $2 != other ]]; then ln -s "$root/base" "$root/$system/base"; fi
    echo "$system" | tee "$root/$system"/{agos/{ports,home},etc/file,files/"$system",units/{both,quiet,$system}.service} >/dev/null
    printf '%s\n' "ports $system" "sysctl $system" "sshd $system" >"$root/$system/agos/live"
    for n in both "$system"; do ln -s "../$n.service" "$root/$system/units/multi-user.target.wants/"; done
    # Each system has its own linker, see agos-activate.
    for n in agos/setup-etc bin/switch-to-configuration sw/bin/agos-home; do ln -s "$dir/commands/command" "$root/$system/$n"; done
  done
  # The same links in the home folder, and the settings of a program that only the bad one changes.
  if [[ $2 == settings ]]; then echo links | tee "$root"/{good,bad}/agos/home >/dev/null; mkdir -p "$root/bad/home/merge"; fi
  # The bad one changes four services of the base. One of them failed since, and took its socket with it. It also has a
  # hook for a service that ends.
  if [[ $2 == dropins ]]; then
    for n in one two three four; do
      for system in good bad; do mkdir -p "$root/$system/etc/systemd/system"; echo "$n" >"$root/$system/etc/systemd/system/$n.service"; done
      mkdir "$root/bad/units/$n.service.d" && echo "$n" >"$root/bad/units/$n.service.d/zz-agos.conf"
    done
    echo hook >"$root/bad/units/agos-failed@bad.service"
  fi
  ln -s "$root/good" "$root/nix/var/nix/profiles/system-1-link"
  ln -s "$root/bad" "$root/nix/var/nix/profiles/system-2-link"
  ln -s system-2-link "$root/nix/var/nix/profiles/system"
  ln -s "$root/bad" "$root/run/current-system"
  if [[ ${3:-grub} == grub ]]; then
    mkdir "$root/boot/grub"
    echo "init=$root/nix/var/nix/profiles/system/init" >"$root/boot/grub/grub.cfg"
  else
    mkdir -p "$root/boot/loader/entries"
    python3 -IS "$dir/builder" "$root" "$root/bad"
  fi
  echo "$root/bad" >"$root/run/agos-live"
  # shellcheck disable=SC2016
  {
    cat <<'PRELUDE'
set -euo pipefail
timeout() {
  local mark=$ROOT/hung.$BASHPID.$EPOCHREALTIME status=0
  TEST_HUNG=$mark command timeout "$@" || status=$?
  ((status != 124)) || [[ -e $mark ]] || echo "$*" >>"$ROOT/starved"
  return "$status"
}
PRELUDE
    { cat nix/agos/live.sh 2>/dev/null || true; cat nix/agos/activate.sh; } |
      sed -E "/EUID == 0/d; s#python3 -IS \"[$]LIVE_FILES\"#agos-files#; s#(^|[^A-Za-z0-9_}/.])/(run|etc|boot|home|nix/var)/#\1$root/\2/#g; s#/\.agos-remote/#$root&#g; s#~agent/#$root/home/agent/#g"
  } >"$root/activate"
}
apply() { # ROOT SYSTEM BAD: what fails
  status=0
  ROOT=$1 BAD=$3 HOW=fails AGOS_LOCKED=1 PATH=$dir/commands:$PATH timeout 25 bash "$1/activate" "$1/$2" >"$1/said" 2>&1 9>"$1/lock" || status=$?
}
# A busy computer shows only here: this was cut off, or one step had no time. Without a command that hangs, no step needs 8 s.
back() { # ROOT BAD HOW
  local start=$EPOCHREALTIME most=8 took
  case $3 in hangs) most=20 ;; slow) most=25 ;; esac
  status=0
  rm -f "$1/starved"
  ROOT=$1 BAD=$2 HOW=$3 AGOS_LOCKED=1 AGOS_MENU=1 PATH=$dir/commands:$PATH timeout 25 bash "$1/activate" --back "$1/good" >"$1/said" 2>&1 9>"$1/lock" || status=$?
  took=$(((${EPOCHREALTIME/./} - ${start/./}) / 1000000))
  if ((status == 124 || status == 137)); then late=${late:-it was cut off after $took s}
  elif [[ -s $1/starved ]]; then late=${late:-a step timed out: $(head -n 1 "$1/starved")}
  elif ((took >= most)); then late=${late:-going back took $took s, and it has $most s}
  fi
}
wrong() { # TEXT
  echo "wrong: $1" | tee -a "$list"
  failed=1
}
# Runs a case beside the others. Only one that had no time runs once more at the end, alone, and then that counts. One that
# is wrong in time fails at once: who needs a busy computer to be wrong is wrong on one.
beside() { # COMMAND...
  local late='' out list
  out=$(mktemp "$dir/out.XXXX") list=$out.wrong
  if "$@" >"$out" 2>&1 && [[ -z $late ]]; then cat "$out"; return; fi
  if [[ -n $late ]]; then
    printf '%q ' "$late" "$@" >"$out.again"
    return
  fi
  cat "$out"
  cat "$list" >>"$dir/wrong"
  return 1
}
# What agos-guard thinks.
arrived() { # ROOT
  python3 -B - "$1" <<'PYTHON'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("guard", "nix/agos/guard.py")
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)
root = sys.argv[1]
for name in ("CURRENT", "DEFAULT", "LIVE", "NO_HOME", "GRUB", "LOADER"):
    setattr(g, name, Path(f"{root}{getattr(g, name)}"))
sys.exit(not g.arrived(f"{root}/good"))
PYTHON
}
is() { [[ $(realpath "$1") == "$2" ]]; }
one() { # BASE HOW BAD
  local root="$dir/$1-$2-${3// /-}" status wrong='' missing keeps=' nix-env sync switch-to-configuration boot '
  machine "$root" "$1"
  back "$root" "$3" "$2"
  grep -qs "sshd\.service" "$root/restarted" || wrong+=" sshd does not start again with its old settings."
  [[ $3 == "switch-to-configuration test" ]] || is "$root/run/current-system" "$root/good" || wrong+=" the good system does not run."
  [[ $keeps == *" $3 "* ]] || is "$root/nix/var/nix/profiles/system" "$root/good" || wrong+=" the good system is not the default."
  # What depends on a step that did not work cannot follow: nobody makes a system the default that has no start.
  missing=$(comm -23 "$dir/$1-all" <(sort -u "$root/ran") | paste -sd,)
  [[ -z $missing || $keeps == *" $3 "* && ,$missing, =~ ^(,nix-env|,sync)*,$ ]] || wrong+=" these steps are missing: $missing."
  if [[ $3 == agos-home* ]]; then
    # A link in the way in the home folder is no reason to go back again. The next switch still has to do it.
    ((status == 0)) || wrong+=" it failed."
    arrived "$root" || wrong+=" agos-guard would think that it was cut off."
    : >"$root/ran"
    back "$root" none works
    grep -q "^agos-home" "$root/ran" || wrong+=" the next switch does not repair the home folder."
  elif [[ $3 != *" reset-failed" ]]; then
    ((status != 0)) || wrong+=" it says that everything worked."
    # Also after the second attempt, when the link and the default are right already.
    [[ $2 == hangs ]] || back "$root" "$3" "$2"
    # Without "sync", all is there, and only a power cut in the next seconds can take it away.
    ((status == 0)) || [[ $3 == sync ]] || ! arrived "$root" || wrong+=" agos-guard would think that it is done."
    back "$root" none works
    arrived "$root" || wrong+=" agos-guard would not see that the next one is done."
  fi
  if [[ -z $wrong ]]; then echo "ok: $3 $2, $1 base"; return; fi
  wrong "$3 $2, $1 base:$wrong"
  sed 's/^/  /' "$root/said"
  return 1
}

failed=0 jobs=() late='' list=$dir/wrong
for base in same other dropins; do
  root=$dir/$base
  machine "$root" "$base"
  back "$root" none works
  sort -u "$root/ran" >"$dir/$base-all"
  if ((status)) || ! grep -q agos-files "$root/ran" || ! grep -q "sshd\.service" "$root/restarted" || ! is "$root/run/current-system" "$root/good" || ! is "$root/nix/var/nix/profiles/system" "$root/good"; then
    wrong "it does not go back at all, $base base"
    cat "$root/said"
    exit 1
  fi
done
for base in same other dropins; do
  while read -r bad; do
    for how in fails hangs; do beside one "$base" "$how" "$bad" & jobs+=($!); done
  done <"$dir/$base-all"
done
# systemd answers nothing at all. The new link comes in the time that agos-guard gives the first attempt.
silent() {
  local root=$dir/silent waiting
  machine "$root" dropins
  back "$root" "every systemctl" hangs &
  waiting=$!
  sleep 19
  if is "$root/run/current-system" "$root/good"; then echo "ok: systemd does not answer"; wait "$waiting"; return; fi
  late="the good system is not live after 19 s"
  wrong "systemd does not answer, and after 19 s the good system is not live"
  wait "$waiting"
  return 1
}
beside silent & jobs+=($!)
# An agent takes the settings of a program from the config: they go back too, and cannot use up the time.
cp "$dir/same-all" "$dir/settings-all"
for how in fails hangs; do beside one settings "$how" "agos-home link" & jobs+=($!); done
# What the menu can look like. Afterwards it starts the good system.
p=nix/var/nix/profiles
menu() { # NAME LOADER COMMANDS, in the folder of the machine
  local root=$dir/menu-${1// /-} n
  machine "$root" other "$2"
  (cd "$root" && eval "$3")
  back "$root" none works
  n=$(readlink "$root/$p/system")
  if ((status == 0)) && arrived "$root" && [[ -z $(find "$root/boot" -name '*.tmp') ]]; then echo "ok: $1 ($n)"; return; fi
  wrong "$1 ($n)"
  sed 's/^/  /' "$root/said"
  return 1
}
# Writing the menu takes longer than a step has in the first attempt. In a later one, agos-guard gives each step more.
slow_menu() { # SECONDS
  local root=$dir/slow-$1 got=8
  machine "$root" other
  AGOS_STEP=$1 back "$root" "switch-to-configuration boot" slow
  ! arrived "$root" || got=13
  if ((got == $1)); then echo "ok: a menu that takes 9 s, with $1 s for it"; return; fi
  wrong "a menu that takes 9 s, with $1 s for it"
  sed 's/^/  /' "$root/said"
  return 1
}
for step in 8 13; do beside slow_menu "$step" & jobs+=($!); done
# The power went after the menu got the bad system, and before the profile had it.
beside menu "GRUB is ahead" grub "ln -sfn system-1-link $p/system; echo \"linux /kernel init=\$root/bad/init quiet\" >boot/grub/grub.cfg" & jobs+=($!)
beside menu "UEFI is ahead" systemd-boot "ln -sfn system-1-link $p/system" & jobs+=($!)
beside menu "GRUB has an empty menu" grub "ln -sfn system-1-link $p/system; : >boot/grub/grub.cfg" & jobs+=($!)
beside menu "GRUB has a menu that was cut" grub "ln -sfn system-1-link $p/system; echo 'linux /kernel init=/nix/va' >boot/grub/grub.cfg" & jobs+=($!)
beside menu "UEFI has an empty menu" systemd-boot "ln -sfn system-1-link $p/system; : >boot/loader/loader.conf" & jobs+=($!)
beside menu "UEFI has an entry that was cut" systemd-boot "ln -sfn system-1-link $p/system; for f in boot/loader/entries/*; do echo title >\$f; done" & jobs+=($!)
beside menu "the power went while loader.conf was written" systemd-boot "touch boot/loader/loader.tmp boot/loader/entries/nixos-x.confabc.tmp" & jobs+=($!)
beside menu "the good entry has no starts left" systemd-boot "f=\$(grep -l init=\$root/good/ boot/loader/entries/*); mv \$f \${f%.conf}+0-3.conf" & jobs+=($!)
beside menu "an entry of the profile has no starts left" systemd-boot "f=\$(grep -l init=\$root/good/ boot/loader/entries/*); sed -i s#init=\$root/good/#init=\$root/$p/system/# \$f; mv \$f \${f%.conf}+0-3.conf" & jobs+=($!)
beside menu "the good entry still has starts" systemd-boot "f=\$(grep -l init=\$root/good/ boot/loader/entries/*); mv \$f \${f%.conf}+2-1.conf" & jobs+=($!)
# The good system is not in the menu any more. The next undo still goes to the one before it, which has number 1.
many="ln -sfn ../../../../base $p/system-1-link; mv $p/system-2-link gone; ln -s \$root/good $p/system-3-link
  for n in {4..30}; do ln -s \$root/bad $p/system-\$n-link; done; ln -sfn system-30-link $p/system"
many_changes() { # LOADER
  local root=$dir/menu-more-than-20-changes,-$1 now before
  menu "more than 20 changes, $1" "$1" "$many; [[ $1 == grub ]] || python3 -IS $dir/builder \$root \$root/bad" || return
  # See --undo in activate.sh.
  now=$(readlink "$root/$p/system" | grep -o '[0-9]*')
  before=$(find "$root/$p" -name 'system-*-link' | grep -o '[0-9]*-link$' | grep -o '[0-9]*' | sort -n | while read -r n; do ((n >= now)) || echo "$n"; done | tail -n 1)
  [[ $before == 1 ]] || { wrong "the next undo goes to $before, $1"; return 1; }
}
for loader in grub systemd-boot; do beside many_changes "$loader" & jobs+=($!); done
for job in "${jobs[@]}"; do wait "$job" || failed=1; done
for again in "$dir"/out.*.again; do
  [[ -e $again ]] || break
  eval "case=($(<"$again"))"
  late=''
  # shellcheck disable=SC2154
  echo "--  once more, alone: ${case[*]:1:4}. Beside the others, ${case[0]}"
  "${case[@]:1}" || failed=1
  [[ -z $late ]] || wrong "also alone, $late: ${case[*]:1:4}"
done
# /run is full: no file there can change.
root=$dir/full
machine "$root" same
touch "$root/run/agos-activate.log"
chmod a-w "$root"/run/agos-{live,activate.log}
back "$root" none works
if is "$root/run/current-system" "$root/good" && grep -q "systemctl restart" "$root/ran" && is "$root/$p/system" "$root/good"; then echo "ok: /run is full"; else
  wrong "a full /run stops the way back"
  cat "$root/said"
  failed=1
fi
# An unkillable shared-lock holder cannot block emergency --back --unlocked.
root=$dir/unlocked
machine "$root" same
(exec 8>"$root/run/agos-activate.lock"; flock -s 8; ROOT=$root BAD=none HOW=works AGOS_MENU=1 PATH=$dir/commands:$PATH timeout 15 bash "$root/activate" --back "$root/good" --unlocked >"$root/said" 2>&1)
if is "$root/run/current-system" "$root/good" && grep -q "continuing rollback without the switch lock" "$root/said"; then echo "ok: --back --unlocked proceeds past a stuck lock"; else
  wrong "--back --unlocked was blocked by a held lock"
  cat "$root/said"
  failed=1
fi
# The guard refuses a change. That says nothing about the release, so the updater must try it again: 3.
root=$dir/refuses
machine "$root" same
apply "$root" good agos-guard
if ((status == 3)) && is "$root/run/current-system" "$root/bad" && grep -q "nothing has changed" "$root/said"; then echo "ok: the guard refuses, and nothing changes"; else
  wrong "the guard refuses, and it ends with $status"
  cat "$root/said"
  failed=1
fi
# systemd refuses the units before the switch. With a trial of them, the guard would take back the change before this one too.
root=$dir/units
machine "$root" same
apply "$root" good unshare
if ((status == 1)) && is "$root/run/current-system" "$root/bad" && grep -q "cannot load" "$root/said" && ! grep -qx agos-guard "$root/ran"; then echo "ok: units that cannot load begin no trial"; else
  wrong "units that cannot load, and it ends with $status"
  cat "$root/said" "$root/ran"
  failed=1
fi
# The guard went back, and the good system could not become the default. Then a change is refused. The default is what
# locked us out, so nobody goes there. Without the guard, the default is the last one that passed its check.
for who in guard nobody; do
  root=$dir/refused-after-$who
  machine "$root" same
  cp -a "$root/good" "$root/next"
  ln -s "$dir/commands/command" "$root/next/sw/bin/agos-check"
  ln -sfn "$root/good" "$root/run/current-system"
  echo "$root/good" >"$root/run/agos-live"
  mkdir -p "$root/nix/var/agos-guard"
  if [[ $who == guard ]]; then want=good; printf '{"good": "%s", "want": "%s"}' "$root/good" "$root/good" >"$root/nix/var/agos-guard/trial.json"; else want=bad; fi
  apply "$root" next agos-check
  if ((status == 1)) && is "$root/run/current-system" "$root/$want" && grep -q "so this machine is back on $root/$want" "$root/said"; then echo "ok: a refused change goes back to the $want system, after $who"; else
    wrong "a refused change goes to $(realpath "$root/run/current-system") and ends with $status, after $who"
    cat "$root/said"
    failed=1
  fi
done
# An install over SSH that is not confirmed: no change may write a new menu, because this one has the way back to the
# installer. Going back may: somebody had reached this system, and now nobody can.
unconfirmed() { # NAME BASE COMMANDS
  root=$dir/unconfirmed-${1// /-}
  machine "$root" "$2"
  mkdir "$root/.agos-remote"
  touch "$root/.agos-remote/confirm"
  (cd "$root" && eval "$3")
  cp "$root/boot/grub/grub.cfg" "$root/menu"
}
for how in "another base" "a menu that starts something else"; do
  if [[ $how == "another base" ]]; then unconfirmed "$how" other true; else unconfirmed "$how" same 'echo "linux /kernel init=$root/bad/init" >boot/grub/grub.cfg'; fi
  apply "$root" good none
  if ((status == 3)) && is "$root/run/current-system" "$root/bad" && cmp -s "$root/boot/grub/grub.cfg" "$root/menu" && [[ ! -s $root/ran ]]; then echo "ok: unconfirmed, $how: nothing changes"; else
    wrong "unconfirmed, $how: it ends with $status"
    cat "$root/said"
    failed=1
  fi
done
unconfirmed "and nobody can log in" other true
back "$root" none works
if ((status == 0)) && arrived "$root"; then echo "ok: unconfirmed, and nobody can log in: it goes back"; else
  wrong "unconfirmed, and nobody can log in: it ends with $status"
  cat "$root/said"
  failed=1
fi
# So that no step is forgotten when somebody gives it another name here.
for step in "systemctl stop" "systemctl daemon-reload" "systemctl try-restart" agos-load-ports setup-etc "agos-home link" nix-env; do
  grep -qx "$step" "$dir/same-all" || wrong "this test does not see the step \"$step\""
done
grep -qx "systemctl show" "$dir/dropins-all" || wrong 'this test does not see the step "systemctl show"'
# Once more at the end: CI shows only the last lines.
[[ ! -s $dir/wrong ]] || sed 's/^/again: /' "$dir/wrong"
exit "$failed"
