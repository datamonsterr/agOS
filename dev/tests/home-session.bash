# shellcheck shell=bash disable=SC2154
# Shared helpers for home user services (H10) and profile steps (H14) VM tests.
# shellcheck source=dev/tests/switch.bash
. dev/tests/switch.bash

prepare_session() { # BODY [MACHINE_SERVICES_CSV] [EXTRA_FILES_CSV]
  local body=$1 msvcs=${2:-} files=${3:-}
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/session_test.blood" <<EOF
$body

pub fn test_services() -> Vec<Service> { [$msvcs] }
pub fn test_files() -> Vec<File> { [$files] }
EOF
  sed -i '0,/open_ports: .*/s//open_ports: [], services: test_services(), files: test_files(), home: test_home()/' "$try/config/machines.blood"
}

apply_session() { # BODY [MACHINE_SERVICES_CSV] [EXTRA_FILES_CSV]
  prepare_session "$@" && apply "$try"
}

apply_session_limit() { # LIMIT BODY [MACHINE_SERVICES_CSV] [EXTRA_FILES_CSV]
  local limit=$1
  shift
  prepare_session "$@" || return
  tar -C "$try" -c workspace.blood config schema compose |
    in_vm "rm -rf agos && mkdir agos && tar -C agos -xm && timeout $limit agos apply agos/config </dev/null"
}

check_vm() { # MARKER SCRIPT
  local marker=$1 out
  out=$(in_vm "$2" </dev/null 2>&1) || { printf '%s\n' "$out"; return 1; }
  grep -Fxq "$marker" <<<"$out" || { echo "missing marker $marker in output:"; printf '%s\n' "$out"; return 1; }
}

user_svc_body() { # EXTRA_ENV [EXTRA_SERVICES] [STEPS]
  local h5=$1 more=${2:-} steps=${3:-}
  cat <<EOF
namespace fleet

pub fn test_home() -> Home {
    let h = empty_home()
    h.shell.env = [$h5]
    h.services = [$more]
    h.steps = [$steps]
    h
}
EOF
}

user_pids() { # UNIT...
  in_vm "systemctl --user show -P MainPID $* | grep . | paste -sd' '" </dev/null
}

reload_count() {
  local val
  val=$(in_vm '
    set -eu
    rc=$(systemctl --user show -P ReloadCount 2>/dev/null || true)
    if [[ $rc =~ ^[0-9]+$ ]]; then
      echo "$rc"
      exit 0
    fi
    mgr=$(systemctl show -P MainPID user@1000.service)
    [[ $mgr =~ ^[1-9][0-9]*$ ]] || { echo "no user@1000 MainPID: $mgr" >&2; exit 1; }
    out=$(journalctl --user -b _PID="$mgr" -o cat --no-pager)
    grep -cFx "Reloading..." <<<"$out" || true
  ' </dev/null) || return
  [[ $val =~ ^[0-9]+$ ]] || { echo "invalid reload count: [$val]" >&2; return 1; }
  echo "$val"
}

boot_probe_service() { # WAIT_SCRIPT
  # During apply or undo the SSH login is already there. Only wait at boot, before that login.
  local wait_script=$1
  cat <<EOF
Service {
        name: "boot-probe"
        user: .Root
        run: "sessions=0; while read -r sid _; do [ -n \"\$\$sid\" ] || continue; cls=\$\$(loginctl show-session -P Class \"\$\$sid\" 2>/dev/null || true); [ \"\$\$cls\" = user ] && sessions=\$\$((sessions + 1)); done < <(loginctl list-sessions --no-legend); user=\$\$(systemctl show -P ActiveState user@1000.service || true); extra=; if [ \"\$\$sessions\" = 0 ]; then $wait_script; fi; printf \"sessions=%s\\nuser=%s\\n%s\\n\" \"\$\$sessions\" \"\$\$user\" \"\$\$extra\" >probe"
        more: "[Unit]\nBefore=sshd.service\nAfter=user@1000.service\n[Service]\nType=oneshot\nRemainAfterExit=yes\nRestart=no\n"
    }
EOF
}
