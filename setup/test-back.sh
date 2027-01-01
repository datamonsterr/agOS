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
if [[ $name == "$BAD" ]]; then
  [[ $HOW == fails ]] || exec sleep 60
  echo "$name does not work" >&2
  exit 1
fi
case $name in
  nix-env) ln -sfn "system-1-link" "$ROOT/nix/var/nix/profiles/system" ;;
  "systemctl list-units") echo "bad.service loaded active running" ;;
  "switch-to-configuration test") ln -sfn "${0%/bin/*}" "$ROOT/run/current-system" ;;
esac
STUB
chmod +x "$dir/commands/command"
for name in systemctl nix-env sync agos-load-ports agos-check agos-guard; do ln -s command "$dir/commands/$name"; done

# Everything that it reaches on a machine is below $root instead.
machine() { # ROOT BASE
  local root=$1 system n
  mkdir -p "$root"/{run,home,boot/grub,nix/var/nix/profiles,etc/agos,base}
  touch "$root/etc/agos/version"
  echo "init=$root/nix/var/nix/profiles/system/init" >"$root/boot/grub/grub.cfg"
  for system in good bad; do
    # Nothing wants "quiet": a timer would start it.
    mkdir -p "$root/$system"/{etc,agos,bin,sw/bin,units/multi-user.target.wants,files}
    if [[ $2 != other ]]; then ln -s "$root/base" "$root/$system/base"; fi
    echo "$system" | tee "$root/$system"/{agos/{ports,home},etc/file,files/"$system",units/{both,quiet,$system}.service} >/dev/null
    echo "ports $system" >"$root/$system/agos/live"
    for n in both "$system"; do ln -s "../$n.service" "$root/$system/units/multi-user.target.wants/"; done
    # Each system has its own linker, see agos-activate.
    for n in agos/setup-etc bin/switch-to-configuration sw/bin/agos-home; do ln -s "$dir/commands/command" "$root/$system/$n"; done
  done
  # The same links in the home folder, and the settings of a program that only the bad one changes.
  if [[ $2 == settings ]]; then echo links | tee "$root"/{good,bad}/agos/home >/dev/null; mkdir -p "$root/bad/home/merge"; fi
  ln -s "$root/good" "$root/nix/var/nix/profiles/system-1-link"
  ln -s "$root/bad" "$root/nix/var/nix/profiles/system-2-link"
  ln -s system-2-link "$root/nix/var/nix/profiles/system"
  ln -s "$root/bad" "$root/run/current-system"
  echo "$root/bad" >"$root/run/agos-live"
  # shellcheck disable=SC2016
  { echo 'set -euo pipefail'; cat nix/agos/live.sh 2>/dev/null || true; cat nix/agos/activate.sh; } |
    sed -E "/EUID == 0/d; s#~agent/#$root/home/agent/#g; s#(^|[^A-Za-z0-9_}/.])/(run|etc|boot|home|nix/var)/#\1$root/\2/#g" >"$root/activate"
}
back() { # ROOT BAD HOW
  local start=$EPOCHREALTIME
  status=0
  ROOT=$1 BAD=$2 HOW=$3 AGOS_LOCKED=1 PATH=$dir/commands:$PATH timeout 25 bash "$1/activate" --back "$1/good" >"$1/said" 2>&1 9>"$1/lock" || status=$?
  seconds=$(((${EPOCHREALTIME/./} - ${start/./}) / 1000000))
}
is() { [[ $(realpath "$1") == "$2" ]]; }
one() { # BASE HOW BAD
  local root="$dir/$1-$2-${3// /-}" status seconds wrong='' missing keeps=' nix-env sync switch-to-configuration boot '
  machine "$root" "$1"
  back "$root" "$3" "$2"
  ((seconds < 20)) || wrong+=" it took $seconds s."
  [[ $3 == "switch-to-configuration test" ]] || is "$root/run/current-system" "$root/good" || wrong+=" the good system does not run."
  [[ $keeps == *" $3 "* ]] || is "$root/nix/var/nix/profiles/system" "$root/good" || wrong+=" the good system is not the default."
  # What depends on a step that did not work cannot follow: nobody makes a system the default that has no start.
  missing=$(comm -23 "$dir/$1-all" <(sort -u "$root/ran") | paste -sd,)
  [[ -z $missing || $keeps == *" $3 "* && ,$missing, =~ ^(,nix-env|,sync)*,$ ]] || wrong+=" these steps are missing: $missing."
  if [[ $3 == agos-home* ]]; then
    # A link in the way in the home folder is no reason to go back again. The next switch still has to do it.
    ((status == 0)) || wrong+=" it failed."
    [[ $(tail -n 2 "$root/run/agos-live" | sort | uniq -c | xargs) == "2 $root/good" ]] || wrong+=" agos-guard would think that it was cut off."
    : >"$root/ran"
    back "$root" none works
    grep -q "^agos-home" "$root/ran" || wrong+=" the next switch does not repair the home folder."
  elif [[ $3 != *" reset-failed" ]]; then
    ((status != 0)) || wrong+=" it says that everything worked."
  fi
  if [[ -z $wrong ]]; then echo "ok: $3 $2, $1 base"; return; fi
  echo "wrong: $3 $2, $1 base:$wrong"
  sed 's/^/  /' "$root/said"
  return 1
}

failed=0 jobs=()
for base in same other; do
  root=$dir/$base
  machine "$root" "$base"
  back "$root" none works
  sort -u "$root/ran" >"$dir/$base-all"
  if ((status)) || ! is "$root/run/current-system" "$root/good" || ! is "$root/nix/var/nix/profiles/system" "$root/good"; then
    echo "wrong: it does not go back at all, $base base"
    cat "$root/said"
    exit 1
  fi
  while read -r bad; do
    for how in fails hangs; do one "$base" "$how" "$bad" & jobs+=($!); done
  done <"$dir/$base-all"
done
# An agent takes the settings of a program from the config: they go back too, and cannot use up the time.
cp "$dir/same-all" "$dir/settings-all"
for how in fails hangs; do one settings "$how" "agos-home link" & jobs+=($!); done
# The power went after GRUB got the bad system by its own path, and before the profile had it.
for loader in grub systemd-boot; do
  root=$dir/menu-$loader
  machine "$root" other
  ln -sfn system-1-link "$root/nix/var/nix/profiles/system"
  if [[ $loader == grub ]]; then echo "linux /kernel init=$root/bad/init quiet" >"$root/boot/grub/grub.cfg"; else
    rm "$root/boot/grub/grub.cfg"
    mkdir -p "$root/boot/loader/entries"
    printf 'timeout 5\npreferred nixos-abc.conf\ndefault nixos-*\n' >"$root/boot/loader/loader.conf"
    echo "options init=$root/good/init" >"$root/boot/loader/entries/nixos-aaa.conf"
    echo "options init=$root/bad/init quiet" >"$root/boot/loader/entries/nixos-abc+2-1.conf"
  fi
  back "$root" none works
  if grep -qx "switch-to-configuration boot" "$root/ran"; then echo "ok: the menu is written again, $loader"; else
    echo "wrong: the next start is of the bad system, $loader"
    failed=1
  fi
done
# So that no step is forgotten when somebody gives it another name here.
for step in "systemctl stop" "systemctl daemon-reload" "systemctl try-restart" agos-load-ports setup-etc "agos-home link" nix-env; do
  grep -qx "$step" "$dir/same-all" || { echo "wrong: this test does not see the step \"$step\""; failed=1; }
done
for job in "${jobs[@]}"; do wait "$job" || failed=1; done
exit "$failed"
