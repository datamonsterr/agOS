# shellcheck shell=bash disable=SC2154
try=$state/try

write_ew_config() { # PARTS [PACKAGES] [TIMEZONE]
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, parts: my_parts()/' "$try/config/machines.blood"
  if [[ -n ${2:-} ]]; then
    sed -i "0,/packages: .*/s//packages: $2/" "$try/config/machines.blood"
  fi
  if [[ -n ${3:-} ]]; then
    sed -i "0,/state_version: .*/s||&\n            timezone: \"$3\"|" "$try/config/machines.blood"
  fi
}

config_ew() { write_ew_config "$@" && apply "$try"; }

system() { in_vm readlink /run/current-system; }

blood_str() { # VALUE -> escaped Blood string literal (Blood uses $$ for literal $)
  jq -Rn --arg s "$1" '$s | gsub("\\$"; "$$")'
}

check_vm() { # MARKER SCRIPT
  local marker=$1 out
  out=$(in_vm "$2" </dev/null 2>&1) || { printf '%s\n' "$out"; return 1; }
  if ! grep -Fxq "$marker" <<<"$out"; then
    echo "missing marker $marker in output:"
    printf '%s\n' "$out"
    return 1
  fi
}

# Print KEY=VALUE with JSON string escaping so values with spaces, $, % or \ compare as exact lines.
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
  out=$(in_vm "sudo rm -f /var/lib/ew-reader/out && sudo systemctl start ew-reader.service && for _ in \$(seq 1 50); do if sudo grep -Fxq EW_DONE /var/lib/ew-reader/out 2>/dev/null; then break; fi; sleep 0.1; done && sudo cat /var/lib/ew-reader/out" </dev/null 2>&1) || { echo "service failed: $out"; return 1; }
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
