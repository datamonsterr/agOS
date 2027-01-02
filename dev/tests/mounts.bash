# shellcheck shell=bash disable=SC2034,SC2154
try=$state/try

storage_config() {
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
}

config_mounts() { # PARTS [PACKAGES]
  storage_config || return
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn mount_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, parts: mount_parts()/' "$try/config/machines.blood"
  if [[ -n ${2:-} ]]; then
    sed -i "0,/packages: .*/s//packages: $2/" "$try/config/machines.blood"
  fi
  apply "$try"
}

remote_bash() {
  in_vm 'f=$(mktemp /tmp/agos-mounts.XXXXXX) && cat >"$f" && sudo bash -euo pipefail "$f" </dev/null; r=$?; rm -f "$f"; exit "$r"'
}

tool_path() {
  local d dirs=()
  for d in "${built[0]}"/*; do
    [[ -d $d/bin ]] && dirs+=("$d/bin")
    [[ -d $d/sbin ]] && dirs+=("$d/sbin")
  done
  local IFS=:
  echo "${dirs[*]}:/run/current-system/sw/bin"
}

wait_mount_snippet() {
  cat <<'EOF'
wait_mount() {
  local dir=$1 secs=${2:-15} i unit
  for ((i = 0; i < secs * 5; i++)); do
    if mountpoint -q "$dir"; then return 0; fi
    sleep 0.2
  done
  unit=$(systemd-escape --path --suffix=mount "$dir")
  echo "not mounted after ${secs}s: $dir"
  systemctl status --no-pager "$unit" || true
  journalctl --no-pager -n 20 -u "$unit" || true
  return 1
}
EOF
}

refuses_replacement() { # TARGET PREVIOUS-SYSTEM
  if config_mounts "" >"$state/foreign" 2>&1; then echo "removed a foreign mount"; return 1; fi
  grep -Fq "$1" "$state/foreign" || return
  if in_vm 'sudo agos undo' </dev/null >"$state/foreign" 2>&1; then echo "undid a foreign mount"; return 1; fi
  grep -Fq "$1" "$state/foreign" && [[ $(in_vm readlink /run/current-system) == "$2" ]] || return 1
}
