# shellcheck shell=bash disable=SC2154
try=$state/try

write_ew_config() { # PARTS [PACKAGES] [TIMEZONE] [ENV_BLOOD] [PATH_BLOOD] [HOME_SVCS_BLOOD]
  local parts=$1 pkgs=${2:-} tz=${3:-} env_blood=${4:-} path_blood=${5:-} home_svcs=${6:-}
  local extras=""
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$parts] }
EOF
  extras=", parts: my_parts()"
  if [[ -n $env_blood || -n $path_blood || -n $home_svcs ]]; then
    cat >"$try/config/ew_home.blood" <<EOF
namespace fleet
pub fn ew_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: []
        commands: []
        start: []
        env: [$env_blood]
        path: [$path_blood]
        projects: []
    }
    h.services = [$home_svcs]
    h
}
EOF
    extras+=", home: ew_home()"
  fi
  sed -i "0,/open_ports: .*/s//&$extras/" "$try/config/machines.blood"
  if [[ -n $pkgs ]]; then
    sed -i "0,/packages: .*/s//packages: $pkgs/" "$try/config/machines.blood"
  fi
  if [[ -n $tz ]]; then
    sed -i "0,/state_version: .*/s||&\n            timezone: \"$tz\"|" "$try/config/machines.blood"
  fi
}

config_ew() { write_ew_config "$@" && apply "$try"; }

system() { in_vm readlink /run/current-system </dev/null; }

# shellcheck disable=SC2120
remote_bash() { # [sudo], script on stdin; runs from a temp file so commands cannot eat it
  local as=${1:-}
  in_vm "f=\$(mktemp /tmp/agos-ew-test.XXXXXX) && cat >\"\$f\" && ${as:+$as }bash -euo pipefail \"\$f\" </dev/null; r=\$?; rm -f \"\$f\"; exit \"\$r\""
}

blood_str() { # VALUE -> escaped Blood string literal (Blood uses $$ for literal $)
  jq -Rn --arg s "$1" '$s | gsub("\\$"; "$$")'
}

ew_id_failed=0

ew_track() { # CMD...
  "$@" || { ew_id_failed=1; return 1; }
}

id_ok() {
  if ((ew_id_failed != 0)); then
    echo "one or more earlier lines for this ID failed"
    return 1
  fi
}

# Print KEY=VALUE with JSON string escaping so values with spaces, quotes, #, $, %, \ or newlines compare as exact lines.
ew_probe_py='import json, os, sys
keys = sys.argv[1:]
for k in keys:
    v = os.environ.get(k)
    print(f"{k}={json.dumps(v)}")
print("EW_DONE")'

ew_expect_env() { # LABEL OUTPUT KEY=JSON_VAL...
  local label=$1 out=$2
  shift 2
  if ! grep -Fxq "EW_DONE" <<<"$out"; then
    echo "FAIL($label): probe did not finish (missing EW_DONE)"
    printf '%s\n' "$out"
    return 1
  fi
  local line
  for line in "$@"; do
    if ! grep -Fxq -- "$line" <<<"$out"; then
      echo "FAIL($label): expected exact line: $line"
      printf '%s\n' "$out"
      return 1
    fi
  done
}

# Check KEY=JSON_VAL pairs across all six environments:
# login shell, ssh command, sudo command, config service, user service, and a new box.
ew_check_table() { # EXPECT_ARGS... (each "KEY=JSON_VAL")
  local keys=() arg out
  for arg in "$@"; do keys+=("${arg%%=*}"); done
  local qkeys="" k
  for k in "${keys[@]}"; do qkeys+=" $(printf '%q' "$k")"; done
  local qpy
  qpy=$(printf '%q' "$ew_probe_py")
  local pycmd="python3 -c $qpy$qkeys"

  # 1. login shell (real PAM login via runuser -l)
  out=$(in_vm "sudo runuser -l agent -c $(printf '%q' "$pycmd")" </dev/null 2>&1) || { echo "login failed: $out"; return 1; }
  ew_expect_env "login" "$out" "$@" || return 1

  # 2. ssh machine command (non-login SSH)
  out=$(in_vm "$pycmd" </dev/null 2>&1) || { echo "ssh failed: $out"; return 1; }
  ew_expect_env "ssh" "$out" "$@" || return 1

  # 3. sudo command
  out=$(in_vm "sudo $pycmd" </dev/null 2>&1) || { echo "sudo failed: $out"; return 1; }
  ew_expect_env "sudo" "$out" "$@" || return 1

  # 4. service of the config (fresh start of OnDemand ew-reader)
  out=$(in_vm 'sudo rm -f /var/lib/ew-reader/out && sudo systemctl start ew-reader.service && for _ in $(seq 1 50); do if sudo grep -Fxq EW_DONE /var/lib/ew-reader/out 2>/dev/null; then break; fi; sleep 0.1; done && sudo cat /var/lib/ew-reader/out' </dev/null 2>&1) || { echo "service failed: $out"; return 1; }
  ew_expect_env "config-service" "$out" "$@" || return 1

  # 5. service of the user
  out=$(in_vm "systemd-run --user --quiet --wait --pipe --collect -- $pycmd" </dev/null 2>&1) || { echo "user-service failed: $out"; return 1; }
  ew_expect_env "user-service" "$out" "$@" || return 1

  # 6. new box
  out=$(in_vm "agos box rm --name ewbox >/dev/null 2>&1 || true; agos box run --name ewbox -- $pycmd </dev/null" </dev/null 2>&1) || { echo "box failed: $out"; return 1; }
  ew_expect_env "box" "$out" "$@" || return 1
}

# Remove an existing box if present.
ew_rm_box() { # NAME
  in_vm "agos box rm --name $1 >/dev/null 2>&1 || true" </dev/null
}

# Print the running MainPID of a unit, failing if empty or 0.
ew_main_pid() { # UNIT
  local pid
  pid=$(in_vm "systemctl show -P MainPID $1" </dev/null) || return 1
  [[ $pid =~ ^[1-9][0-9]*$ ]] || { echo "invalid MainPID '$pid' for $1" >&2; return 1; }
  echo "$pid"
}
