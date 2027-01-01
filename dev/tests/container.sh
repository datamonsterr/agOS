# shellcheck shell=bash disable=SC2034,SC2154
# Containers as services (U11): digest pinning, local registry pull, storage isolation,
# folders, ports, agos.slice memory accounting, SIGKILL recovery, undo, prune and restart.
builds=()
# shellcheck source=dev/tests/container.bash
. dev/tests/container.bash

DIGEST_V1=
DIGEST_V2=

check_tag_only_refused() {
  local before out rc=0
  before=$(in_vm readlink /run/current-system) || return
  out=$(apply_ctr_config "container(\"ctr-tag\", \"$CTR_REG/test/app:v1\")" 2>&1) || rc=$?
  if ((rc == 0)); then
    echo "FAIL: tag-only image was accepted by agos apply"
    return 1
  fi
  if [[ $out == *"$CTR_REG/test/app"* && $out == *"$DIGEST_V1"* ]]; then
    :
  else
    echo "FAIL: refusal did not print image name and current digest $DIGEST_V1:"
    tail -n 20 <<<"$out"
    return 1
  fi
  if [[ $out == *'so this machine is back on'* ]]; then
    echo "FAIL: tag-only image triggered a switch rollback instead of being refused before switching"
    return 1
  fi
  [[ $(in_vm readlink /run/current-system) == "$before" ]] || {
    echo "FAIL: current-system changed after refused tag-only image"
    return 1
  }
}

check_container_runs_v1() {
  apply_ctr_config "$(ctr_part_v1 "$DIGEST_V1" "salt-a"), $(ctr_part_closed "$DIGEST_V1")" || return
  ctr_check_unit ctr-app root "$CTR_ROOT_STORE" || return
  ctr_check_unit ctr-closed root "$CTR_ROOT_STORE" || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v1 salt-a seed-from-host
}

check_container_folders() {
  ctr_check_folders 127.0.0.1 "$CTR_PORT_OPEN"
}

check_container_ports() {
  # Open port is reachable from external namespace ctrns.
  ctr_check_info ctrns 192.0.2.1 "$CTR_PORT_OPEN" v1 salt-a seed-from-host || return
  # Unpublished container port answers on 127.0.0.1 and is closed from ctrns.
  ctr_check_info host 127.0.0.1 "$CTR_PORT_CLOSED" v1 closed seed-from-host || return
  ctr_http_expect_closed ctrns 192.0.2.1 "$CTR_PORT_CLOSED" /info
}

check_container_memory_in_agos_slice() {
  ctr_check_memory_slice ctr-app 127.0.0.1 "$CTR_PORT_OPEN"
}

check_sigkill_recovery() {
  ctr_check_sigkill_recovery ctr-app 127.0.0.1 "$CTR_PORT_OPEN" v1
}

check_existing_image_no_registry() {
  ctr_clear_reg_log || return
  apply_ctr_config "$(ctr_part_v1 "$DIGEST_V1" "salt-b"), $(ctr_part_closed "$DIGEST_V1")" || return
  ctr_assert_reg_empty || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v1 salt-b seed-from-host
}

check_silent_registry_no_lock() {
  local before bad_digest rc=0 out
  before=$(in_vm readlink /run/current-system) || return
  bad_digest="sha256:0000000000000000000000000000000000000000000000000000000000000000"
  ctr_clear_reg_log || return
  write_ctr_config "container(\"ctr-silent\", \"$CTR_SILENT/test/missing@$bad_digest\")" || return
  tar -C "$try" -c config | in_vm 'rm -rf agos-silent && mkdir agos-silent && tar -C agos-silent -xm' || return
  out=$(in_vm '
    timeout 25 agos apply agos-silent/config </dev/null >/tmp/silent-apply.log 2>&1 &
    ap=$!
    sleep 2
    if sudo flock -n /run/agos-activate.lock true; then
      echo lock-free
    else
      echo lock-held
    fi
    wait "$ap" || echo apply-failed
    cat /tmp/silent-apply.log | tail -n 10
  ' 2>&1) || rc=$?
  echo "$out"
  grep -qx lock-free <<<"$out" || { echo "FAIL: silent registry held /run/agos-activate.lock"; return 1; }
  grep -qx apply-failed <<<"$out" || { echo "FAIL: missing image from silent registry did not fail"; return 1; }
  [[ $(in_vm readlink /run/current-system) == "$before" ]]
  ((rc == 0))
}

check_second_image_and_undo() {
  apply_ctr_config "$(ctr_part_v1 "$DIGEST_V2" "salt-v2"), $(ctr_part_closed "$DIGEST_V1")" || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v2 salt-v2 seed-from-host || return
  ctr_clear_reg_log || return
  in_vm agos undo </dev/null || return
  ctr_assert_reg_empty || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v1 salt-b seed-from-host
}

check_root_prune_safe() {
  apply_ctr_config "$(ctr_part_v1 "$DIGEST_V2" "salt-v2"), $(ctr_part_closed "$DIGEST_V1")" || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v2 salt-v2 seed-from-host || return
  local out
  out=$(remote_bash 2>&1 <<'EOF'
shell_root=$(</run/agos-ctr-shell-root)
tar -C "$shell_root" -c bin | podman import - agos-prune-dummy:latest </dev/null >/dev/null
podman image exists agos-prune-dummy:latest </dev/null || { echo "FAIL: dummy image missing before prune"; exit 1; }
podman system prune -af </dev/null >/dev/null
if podman image exists agos-prune-dummy:latest </dev/null; then
  echo "FAIL: podman system prune -af did not remove dummy image from default root store"
  exit 1
fi
echo prune-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx prune-ok <<<"$out" || return 1
  ctr_clear_reg_log || return
  in_vm agos undo </dev/null || return
  ctr_assert_reg_empty || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v1 salt-b seed-from-host
}

check_agent_storage_isolated() {
  apply_ctr_config "$(ctr_part_v1 "$DIGEST_V1" "salt-b"), $(ctr_part_agent "$DIGEST_V1" "agent-s1")" || return
  ctr_check_unit ctr-agent agent "" || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_AGENT" v1 agent-s1 || return
  local out
  out=$(remote_bash 2>&1 <<EOF
shell_root=\$(</run/agos-ctr-shell-root)
runuser -l agent -c "tar -C '\$shell_root' -c bin | podman import - agos-agent-dummy:latest >/dev/null" </dev/null
if runuser -l agent -c "podman image exists $CTR_REG/test/app@$DIGEST_V1" </dev/null; then
  echo "FAIL: agent container image leaked into agent default rootless storage"
  exit 1
fi
runuser -l agent -c "podman system prune -af >/dev/null" </dev/null
if runuser -l agent -c "podman image exists agos-agent-dummy:latest" </dev/null; then
  echo "FAIL: agent prune did not delete dummy image"
  exit 1
fi
echo agent-prune-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agent-prune-ok <<<"$out" || return 1
  ctr_check_info host 127.0.0.1 "$CTR_PORT_AGENT" v1 agent-s1
}

check_survives_restart() {
  local marker
  marker=$(remote_bash <<EOF
m="restart-\$(date +%s%N)"
printf '%s\n' "\$m" >"$CTR_DATA_DIR/persisted"
echo "\$m"
EOF
) || return
  halt
  up "$(<"$state/vm")" || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v1 salt-b seed-from-host || return
  local got
  got=$(ctr_http_get host 127.0.0.1 "$CTR_PORT_OPEN" /read/persisted) || return
  [[ $got == "$marker" ]] || { echo "FAIL: persisted marker got '$got', want '$marker'"; return 1; }
}

expect_u11() { ((failed == 0)); }

tests() {
  setup_ctr_env
  DIGEST_V1=$(ctr_read_digest v1) || true
  DIGEST_V2=$(ctr_read_digest v2) || true
  echo "--    built images: v1=$DIGEST_V1 v2=$DIGEST_V2"
  expect - "tag-only image is refused and prints current digest" check_tag_only_refused
  expect - "apply downloads missing image by digest and runs container with env and command" check_container_runs_v1
  expect - "container reads and writes its folder and refuses writes to :ro folder" check_container_folders
  expect - "container port is closed from outside unless opened in ports" check_container_ports
  expect - "container memory counts in agos.slice and not machine.slice" check_container_memory_in_agos_slice
  expect - "SIGKILL of podman and then conmon restarts container" check_sigkill_recovery
  expect - "existing image asks no registry" check_existing_image_no_registry
  expect - "silent registry does not hold the activate lock" check_silent_registry_no_lock
  expect - "second image runs and undo restores the first image without registry" check_second_image_and_undo
  expect - "root podman system prune -af leaves undo working" check_root_prune_safe
  expect - "agent container storage is isolated from agent podman prune" check_agent_storage_isolated
  expect - "container and its folder survive a VM restart" check_survives_restart
  expect U11 "container image runs as a service with recovery, isolation and undo" expect_u11
}
