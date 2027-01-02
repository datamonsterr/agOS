#!/usr/bin/env bash
# Which switches have to load the ports: each one that changes them, and no other. Systems are small folders here.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failed=0
base() { mkdir -p "$work/$1/agos"; echo "$1" >"$work/$1.ports"; ln -s "$work/$1.ports" "$work/$1/agos/ports"; }
on_base() { mkdir -p "$work/$1/agos"; ln -s "$work/$2/agos/ports" "$work/$1/agos/ports"; }
own() { mkdir -p "$work/$1/agos"; echo "$2" >"$work/$1/agos/ports"; echo "ports $2" >"$work/$1/agos/live"; }
base closed
base open
on_base closed-tools closed
own web 80
own web-tools 80
pair() { # NAME BASE4 BASE6
  mkdir -p "$work/$1/agos"
  ln -s "$work/$2.ports" "$work/$1/agos/ports4"
  ln -s "$work/$3.ports" "$work/$1/agos/ports6"
}
pair both open open
pair same open open
pair v4 open closed
pair v6 closed open
pair with-files open open
echo 'sysctl hash' >"$work/with-files/agos/live"
mkdir -p "$work/legacy/agos"
echo old >"$work/legacy/agos/ports"
# shellcheck source=/dev/null
. nix/agos/live.sh
switch() { # WANTED NEW OLD...
  local wanted=$1 out
  shift
  # Without a PATH, each process that it starts is an error.
  # shellcheck disable=SC2154 # live_diff fills it
  out=$(PATH='' live_diff "${@/#/$work/}" 2>&1 && echo "${changes[ports]+load}") || out+=" and it failed"
  if [[ $out == "$wanted" ]]; then echo "ok   $*"; else echo "FAIL $*: \"$out\", and not \"$wanted\""; failed=1; fi
}
switch load open closed
switch load closed-tools open
switch load open open closed
switch "" closed-tools closed
switch "" web-tools web
switch load web closed
switch load closed web
switch "" both same
switch "" both with-files
switch load both v4
switch load both v6
switch load both same v4
switch load both open
switch load open both
switch load legacy both
switch load both legacy

# --- Tests for U9 env live steps, lock verification, advisory query safety, and effective defaults ---
pids=()
cleanup_all() {
  local p
  for p in "${pids[@]+"${pids[@]}"}"; do kill "$p" 2>/dev/null || true; done
  rm -rf "$work"
}
trap cleanup_all EXIT

# 1. Lock descriptor verification (#2): AGOS_LOCKED=1 without an exclusive flock on FD 9 must not pass.
lockfile=$work/activate.lock otherfile=$work/other.lock
: >"$lockfile"
: >"$otherfile"
check_lock_case() {
  local want=$1 label=$2
  shift 2
  local got=1
  if "$@" 2>/dev/null; then got=0; fi
  if [[ $got == "$want" ]]; then echo "ok   lock:$label"; else echo "FAIL lock:$label: got $got, want $want"; failed=1; fi
}
check_lock_case 1 closed   bash -c '. nix/agos/live.sh; AGOS_LOCKED=1 has_activate_lock "$1"' _ "$lockfile"
check_lock_case 1 unlocked bash -c '. nix/agos/live.sh; exec 9>"$1"; AGOS_LOCKED=1 has_activate_lock "$1"' _ "$lockfile"
check_lock_case 1 shared   bash -c '. nix/agos/live.sh; exec 9>"$1"; flock -s 9; AGOS_LOCKED=1 has_activate_lock "$1"' _ "$lockfile"
check_lock_case 1 wrong    bash -c '. nix/agos/live.sh; exec 9>"$2"; flock 9; AGOS_LOCKED=1 has_activate_lock "$1"' _ "$lockfile" "$otherfile"
check_lock_case 0 held     bash -c '. nix/agos/live.sh; exec 9>"$1"; flock 9; AGOS_LOCKED=1 has_activate_lock "$1"' _ "$lockfile"

# 2. live_folders must not run env after sshd (#4): activate.sh reloads once before live_folders and queries after restarts.
mkdir -p "$work/stub"
cat >"$work/stub/record.py" <<'PY'
import sys
print("STEPS:" + sys.argv[2])
PY
changes=(["sshd"]=1 ["env"]=1)
steps_out=$(LIVE_FILES="$work/stub/record.py" live_folders apply "$work/open" "$work/closed" 2>&1) || true
if [[ $steps_out == "STEPS:sshd" ]]; then echo "ok   order:live_folders-excludes-env"
else echo "FAIL order:live_folders-excludes-env: got '$steps_out'"; failed=1; fi

# 3. Advisory query failure with partial canary output must never fail apply/back or leak values (#3).
mk_env_sys() { # DIR JSON [HAS_CONF=1]
  local dir=$work/$1 json=$2 conf=${3:-1}
  mkdir -p "$dir/home/shell" "$dir/files/systemd/system.conf.d"
  printf '%s\n' "$json" >"$dir/home/shell/box.json"
  if [[ $conf == 1 ]]; then echo '[Manager]' >"$dir/files/systemd/system.conf.d/50-agos-env.conf"
  else rm -f "$dir/files/systemd/system.conf.d/50-agos-env.conf"; fi
}
mk_env_sys ew1 '{"EW_PLAIN":"one"}'
mk_env_sys ew2 '{"EW_PLAIN":"two"}'
mkdir -p "$work/bin-fail"
cat >"$work/bin-fail/systemctl" <<'SH'
#!/usr/bin/env bash
if [[ ${1:-} == show ]]; then
  printf 'Id=secret.service\nMainPID=1\nEnvironment=SECRET_CANARY=top-secret-value\n'
  exit 1
fi
exit 0
SH
chmod +x "$work/bin-fail/systemctl"
for mode in apply back; do
  status=0
  out=$(PATH="$work/bin-fail:$PATH" python3 -IS nix/agos/live.py "$mode" env "$work/ew2" "$work/ew1" 2>&1) || status=$?
  if ((status == 0)) && [[ $out != *SECRET_CANARY* && $out != *top-secret-value* && $out == *agos-files:* ]]; then
    echo "ok   advisory-fail:$mode"
  else
    echo "FAIL advisory-fail:$mode: status=$status out='$out'"
    failed=1
  fi
done

# 4. Stale warnings match effective values: 2-gen stale X despite overridden Y, and removing LANG respects base en_US.UTF-8 (SF1).
env -i X=1 Y=own sleep 60 & pid_2gen=$!; pids+=("$pid_2gen")
env -i LANG=en_US.UTF-8 sleep 60 & pid_base_lang=$!; pids+=("$pid_base_lang")
env -i LANG=vi_VN.UTF-8 sleep 60 & pid_vi_lang=$!; pids+=("$pid_vi_lang")
mkdir -p "$work/bin-eff"
cat >"$work/bin-eff/systemctl" <<SH
#!/usr/bin/env bash
case \${1:-} in
  show-environment)
    printf 'LANG=en_US.UTF-8\nPATH=/run/current-system/sw/bin\n'
    ;;
  show)
    printf 'Id=two-gen.service\nMainPID=%s\nEnvironment=Y=own\n\n' "$pid_2gen"
    printf 'Id=base-lang.service\nMainPID=%s\nEnvironment=\n\n' "$pid_base_lang"
    printf 'Id=vi-lang.service\nMainPID=%s\nEnvironment=\n\n' "$pid_vi_lang"
    ;;
esac
SH
chmod +x "$work/bin-eff/systemctl"
mk_env_sys gen2 '{"X":"2","Y":"1"}'
mk_env_sys gen3 '{"X":"2","Y":"2"}'
out_2gen=$(PATH="$work/bin-eff:$PATH" python3 -IS nix/agos/live.py apply env "$work/gen3" "$work/gen2" 2>&1) || true
if [[ $out_2gen == *two-gen.service* ]]; then echo "ok   effective:two-gen-stale"
else echo "FAIL effective:two-gen-stale: out='$out_2gen'"; failed=1; fi

mk_env_sys lang_vi '{"LANG":"vi_VN.UTF-8"}'
mk_env_sys lang_none '{}' 0
out_lang=$(PATH="$work/bin-eff:$PATH" python3 -IS nix/agos/live.py apply env "$work/lang_none" "$work/lang_vi" 2>&1) || true
if [[ $out_lang == *vi-lang.service* && $out_lang != *base-lang.service* ]]; then echo "ok   effective:remove-lang-base-default"
else echo "FAIL effective:remove-lang-base-default: out='$out_lang'"; failed=1; fi

# 5. An excluded value (UnsetEnvironment=X=never) hides only that value, and a bare name hides the variable.
env -i X=one sleep 60 & pid_x=$!; pids+=("$pid_x")
mkdir -p "$work/bin-unset"
cat >"$work/bin-unset/systemctl" <<SH
#!/usr/bin/env bash
[[ \$1 != show ]] || printf 'Id=%s.service\nMainPID=$pid_x\nUnsetEnvironment=%s\n\n' value X=never name X
SH
chmod +x "$work/bin-unset/systemctl"
mk_env_sys x1 '{"X":"one"}'
mk_env_sys x2 '{"X":"two"}'
out=$(PATH="$work/bin-unset:$PATH" python3 -IS nix/agos/live.py apply env "$work/x2" "$work/x1" 2>&1) || true
if [[ $out == *value.service* && $out != *name.service* ]]; then echo "ok   effective:unset-one-value"
else echo "FAIL effective:unset-one-value: out='$out'"; failed=1; fi

# 6. A cut of the switch during the check of the services leaves no lock behind and writes nothing later.
mkdir -p "$work/bin-slow"
printf '#!/usr/bin/env bash\ntouch "%s"\nsleep 2\nexit 1\n' "$work/asked" >"$work/bin-slow/systemctl"
chmod +x "$work/bin-slow/systemctl"
PATH="$work/bin-slow:$PATH" LIVE_FILES=nix/agos/live.py bash -c '
  . nix/agos/live.sh
  exec 9>"$1" {session_lock}>"$2"
  flock 9; flock "$session_lock"
  env_check_start apply "$3" "$4"
  env_check_report
' _ "$lockfile" "$otherfile" "$work/x2" "$work/x1" >"$work/cut.log" 2>&1 & switcher=$!
for _ in {1..100}; do [[ ! -e $work/asked ]] || break; sleep 0.05; done
kill -KILL "$switcher" 2>/dev/null || true
wait "$switcher" 2>/dev/null || true
if [[ -e $work/asked ]] && flock -n "$lockfile" true && flock -n "$otherfile" true && sleep 2.5 && [[ ! -s $work/cut.log ]]; then echo "ok   env-check:cut"
else echo "FAIL env-check:cut: a lock is held, or the log has: $(<"$work/cut.log")"; failed=1; fi

# 7. A frozen user manager refuses a changed variable before anything starts, also without user services.
mkdir -p "$work/bin-frozen" "$work/f1/home/shell" "$work/f2/home/shell"
echo A=1 >"$work/f1/home/shell/environment.conf"
echo A=2 >"$work/f2/home/shell/environment.conf"
printf '#!/bin/sh\necho 1000\n' >"$work/bin-frozen/id"
printf '#!/bin/sh\nexit 0\n' >"$work/bin-frozen/systemctl"
printf '#!/bin/sh\nexit 124\n' >"$work/bin-frozen/runuser"
chmod +x "$work/bin-frozen"/*
eval "$(sed -n '/^same_[a-z]*() {$/,/^}$/p' nix/agos/activate.sh)"
status=0
# shellcheck disable=SC2034 # prepare_session reads it
changes=(["env"]=1)
out=$(PATH="$work/bin-frozen:$PATH" prepare_session "$work/f2" '' "$work/f1" 2>&1) || status=$?
if ((status != 0)) && [[ $out == *"user manager failed or gave no answer"* ]]; then echo "ok   session:frozen-without-units"
else echo "FAIL session:frozen-without-units: status=$status out='$out'"; failed=1; fi

exit "$failed"
