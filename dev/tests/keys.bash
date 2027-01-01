# shellcheck shell=bash disable=SC2034,SC2154
# Shared helpers for dev/tests/keys*.sh. Only the VM gets these test values.
try=$state/try
steady='Service { name: "steady", run: "exec sleep infinity" }'
otherkey='Service { name: "otherkey", run: "cat \"$$CREDENTIALS_DIRECTORY/other.key\" >seen.tmp && mv -f seen.tmp seen; exec sleep infinity", keys: ["other.key"] }'
keysvc='Service { name: "keysvc", run: "cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen.tmp && mv -f seen.tmp seen; echo started >>runs; exec sleep infinity", keys: ["demo.key"], on_fail: "echo AGOS_HOOK_KEYSVC_MISSING" }'
keysock='Service { name: "keysock", run: "cat \"$$CREDENTIALS_DIRECTORY/demo.key\" >seen.tmp && mv -f seen.tmp seen; echo sock >>runs; exec sleep infinity", when: .OnConnect {}, open_ports: [18098], keys: ["demo.key"] }'

config_keys() { # SERVICES (Blood list items)
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_services() -> Vec<Service> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//open_ports: [], services: my_services()/' "$try/config/machines.blood"
  apply "$try"
}

require_keys_dir() {
  local owner_mode
  owner_mode=$(in_vm 'sudo test -d /run/agos/keys && sudo stat -c %U:%a /run/agos/keys') ||
    { echo "/run/agos/keys does not exist"; return 1; }
  [[ $owner_mode == root:700 ]] || { echo "/run/agos/keys is $owner_mode (want root:700)"; return 1; }
}

put_key() { # NAME VALUE
  printf '%s' "$2" | in_vm "sudo bash -c 'set -euo pipefail
    [[ -d /run/agos/keys ]] || { echo \"/run/agos/keys does not exist\"; exit 1; }
    tmp=\$(mktemp -p /run agos-key-XXXXXX)
    trap \"rm -f \\\$tmp\" EXIT
    cat >\"\$tmp\"
    chmod 0600 \"\$tmp\"
    mv -f \"\$tmp\" \"/run/agos/keys/$1\"'"
}

drop_key() { # NAME
  in_vm "sudo rm -f '/run/agos/keys/$1'"
}

never_started() { # UNIT...
  in_vm "for unit in $*; do
    ts=\$(systemctl show -P ExecMainStartTimestampMonotonic \"\$unit\") || exit 1
    [[ \$ts == 0 ]] || { echo \"\$unit ExecMainStartTimestampMonotonic=\$ts (expected 0)\"; exit 1; }
  done"
}

system() { in_vm readlink /run/current-system; }

check_names_pair() { # TEXT SERVICE KEY
  awk -v svc="$2" -v key="$3" '
    index($0, key) > 0 && ($0 ~ ("(^|[^A-Za-z0-9_-])" svc "(\\.(service|socket|path|timer))?([^A-Za-z0-9_-]|$)")) { found = 1 }
    END { exit found ? 0 : 1 }
  ' <<<"$1" || {
    echo "agos-check has no single line naming both $2 and $3:"
    echo "$1"
    return 1
  }
}

no_match_text() { # TEXT NEEDLE LABEL
  local rc=0
  grep -qF -- "$2" <<<"$1" || rc=$?
  case $rc in
    1) return 0 ;;
    0) echo "$3 unexpectedly contained $2"; return 1 ;;
    *) echo "grep failed with exit $rc checking $3"; return 1 ;;
  esac
}

wait_for_seen() { # SERVICE WANT TIMEOUT_SECS
  local svc=$1 want=$2 secs=$3
  in_vm "for ((i = 0; i < $((secs * 10)); i++)); do
      if sudo test -e '/var/lib/$svc/seen' && [[ \$(sudo cat '/var/lib/$svc/seen') == '$want' ]]; then exit 0; fi
      sleep 0.1
    done
    echo '$svc did not see $want within ${secs}s (has: '\$(sudo cat '/var/lib/$svc/seen' 2>/dev/null || echo missing)')'
    exit 1"
}

wait_for_state() { # UNIT STATE [PROPERTY]
  local unit=$1 want=$2 property=${3:-ActiveState}
  in_vm "for ((i = 0; i < 50; i++)); do
      got=\$(systemctl show -P '$property' '$unit') || exit 1
      [[ \$got != '$want' ]] || exit 0
      sleep 0.1
    done
    echo '$unit did not reach $property=$want (got: '\$got')'
    exit 1"
}

wait_for_file() { # PATH TIMEOUT_SECS
  local path=$1 secs=$2
  in_vm "for ((i = 0; i < $((secs * 10)); i++)); do
      if sudo test -s '$path'; then exit 0; fi
      sleep 0.1
    done
    echo '$path was not written within ${secs}s'
    exit 1"
}

wait_for_pid_change() { # UNIT OLD_PID TIMEOUT_SECS
  local unit=$1 old=$2 secs=$3
  in_vm "for ((i = 0; i < $((secs * 10)); i++)); do
      pid=\$(systemctl show -P MainPID '$unit') || exit 1
      if [[ \$pid -gt 0 && \$pid != '$old' ]]; then exit 0; fi
      sleep 0.1
    done
    echo '$unit PID did not change from $old within ${secs}s (now: '\$(systemctl show -P MainPID '$unit')')'
    exit 1"
}

check_unit_has_lines() { # UNIT LINE...
  local unit=$1 line text
  shift
  text=$(in_vm "systemctl cat '$unit'") || { echo "could not read $unit"; return 1; }
  for line in "$@"; do
    grep -qxF -- "$line" <<<"$text" || { echo "$unit lacks line: $line"; return 1; }
  done
}
