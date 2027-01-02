# shellcheck shell=bash disable=SC2034,SC2154
# Running services, crash recovery, offline undo and reboot (U11).
# shellcheck source=dev/tests/container.bash
. dev/tests/container.bash

check_container_runs_stack() {
  local parts
  parts="$(ctr_part_app "$DIGEST_V1" "salt-a"), $(ctr_part_closed "$DIGEST_V1"), $(ctr_part_local "$LOCAL_ID"), $(ctr_part_secret "$DIGEST_NONROOT"), $(ctr_part_ignore "$DIGEST_V1")"
  apply_ctr_config "$parts" || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v1 salt-a seed-from-host quoted-ok-42 || return
  ctr_check_env 127.0.0.1 "$CTR_PORT_OPEN" "$CTR_APP_NOTE" /nonexistent || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_LOCAL" local local-s1 || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_IGNORE" v1 ignore-s1
}

check_container_folders() {
  ctr_check_folders 127.0.0.1 "$CTR_PORT_OPEN"
}

check_container_secret() {
  ctr_check_secret ctr-secret 127.0.0.1 "$CTR_PORT_SECRET"
}

check_restore_missing_image() {
  # Reproduce a boot without the image. Restart=always will retry the failed start.
  in_vm "sudo systemctl stop ctr-secret &&
    sudo podman --root $CTR_ROOT_STORE rmi $CTR_REG/test/app@$DIGEST_NONROOT &&
    { sudo podman --root $CTR_ROOT_STORE image exists $CTR_REG/test/app@$DIGEST_NONROOT; test \$? = 1; } &&
    ! sudo systemctl start ctr-secret" || return
  in_vm 'agos apply agos/config' || return
  in_vm "sudo podman --root $CTR_ROOT_STORE image exists $CTR_REG/test/app@$DIGEST_NONROOT" || {
    echo "FAIL: reapplying the live config left the image missing"
    return 1
  }
  ctr_check_info host 127.0.0.1 "$CTR_PORT_SECRET" v1-nr secret-s1
}

check_container_ports() {
  # Open port is reachable from external namespace ctrns.
  ctr_check_info ctrns 192.0.2.1 "$CTR_PORT_OPEN" v1 salt-a seed-from-host quoted-ok-42 || return
  # Closed port answers on 127.0.0.1 and is blocked from ctrns.
  ctr_check_info host 127.0.0.1 "$CTR_PORT_CLOSED" v1 closed seed-from-host || return
  ctr_http_expect_closed ctrns 192.0.2.1 "$CTR_PORT_CLOSED" /info
}

check_container_memory_in_agos_slice() {
  ctr_check_memory_slice ctr-app 127.0.0.1 "$CTR_PORT_OPEN"
}

check_sigkill_recovery() {
  local before after
  ctr_check_sigkill_recovery ctr-app 127.0.0.1 "$CTR_PORT_OPEN" v1 || return
  before=$(in_vm "sudo podman --root $CTR_ROOT_STORE volume ls -q") || return
  ctr_check_sigkill_recovery ctr-secret 127.0.0.1 "$CTR_PORT_SECRET" v1-nr || return
  after=$(in_vm "sudo podman --root $CTR_ROOT_STORE volume ls -q") || return
  # Only ctr-secret declares a VOLUME. Each start should leave just its own.
  [[ -n $before && -n $after && $after != "$before" && $after != *$'\n'* ]] || {
    echo "expected one new anonymous volume after recovery, got '$after' (was '$before')"
    return 1
  }
  check_container_secret
}

check_existing_image_no_registry() {
  local parts
  ctr_clear_reg_log || return
  parts="$(ctr_part_app "$DIGEST_V1" "salt-b"), $(ctr_part_closed "$DIGEST_V1"), $(ctr_part_local "$LOCAL_ID"), $(ctr_part_secret "$DIGEST_NONROOT"), $(ctr_part_ignore "$DIGEST_V1")"
  apply_ctr_config "$parts" || return
  ctr_assert_reg_empty || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v1 salt-b seed-from-host quoted-ok-42
}

check_second_image_keeps_unchanged_and_undo() {
  local before_closed after_closed parts
  before_closed=$(ctr_main_pid ctr-closed) || return
  [[ $before_closed =~ ^[0-9]+$ && $before_closed -gt 0 ]] || { echo "FAIL: ctr-closed MainPID='$before_closed'"; return 1; }
  parts="$(ctr_part_app "$DIGEST_V2" "salt-v2"), $(ctr_part_closed "$DIGEST_V1"), $(ctr_part_local "$LOCAL_ID"), $(ctr_part_secret "$DIGEST_NONROOT"), $(ctr_part_ignore "$DIGEST_V1")"
  apply_ctr_config "$parts" || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v2 salt-v2 seed-from-host quoted-ok-42 || return
  after_closed=$(ctr_main_pid ctr-closed) || return
  [[ $after_closed == "$before_closed" ]] || {
    echo "FAIL: unchanged ctr-closed restarted ($before_closed -> $after_closed)"
    return 1
  }
  ctr_clear_reg_log || return
  ctr_undo || return
  ctr_assert_reg_empty || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v1 salt-b seed-from-host quoted-ok-42
}

check_stop_ignores_sigterm_and_remove() {
  local start elapsed parts out
  ctr_clear_reg_log || return
  start=$SECONDS
  # Move both ctr-app and ctr-closed to v2 (so nothing runs v1 during prune below) and remove ctr-ignore.
  parts="$(ctr_part_app "$DIGEST_V2" "salt-v2"), $(ctr_part_closed "$DIGEST_V2")"
  apply_ctr_config "$parts" || return
  elapsed=$((SECONDS - start))
  echo "--    stop SIGTERM-ignoring container + switch: ${elapsed} s"
  ((elapsed < 20)) || { echo "FAIL: switch stopping SIGTERM-ignoring container took ${elapsed} s (limit 20 s)"; return 1; }
  # v2 was fetched before the undo. It is no longer live, but is still on disk.
  ctr_assert_reg_empty || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v2 salt-v2 seed-from-host quoted-ok-42 || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_CLOSED" v2 closed seed-from-host || return
  out=$(remote_bash 2>&1 <<EOF
if podman --root "$CTR_ROOT_STORE" ps -a --format '{{.Names}}' </dev/null | grep -qx ctr-ignore; then
  echo "FAIL: removed container ctr-ignore still present in podman ps -a"
  exit 1
fi
if systemctl is-active --quiet ctr-ignore.service; then
  echo "FAIL: removed service ctr-ignore.service is still active"
  exit 1
fi
echo removed-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx removed-ok <<<"$out"
}

check_root_prune_and_reset_safe() {
  local before_pid after_pid out
  before_pid=$(ctr_main_pid ctr-app) || return
  [[ $before_pid =~ ^[0-9]+$ && $before_pid -gt 0 ]] || { echo "FAIL: ctr-app MainPID='$before_pid'"; return 1; }
  out=$(remote_bash 2>&1 <<'EOF'
shell_root=$(</run/agos-ctr-shell-root)
tar -C "$shell_root" -c bin | podman import - agos-prune-dummy:latest >/dev/null
podman image exists agos-prune-dummy:latest </dev/null || { echo "FAIL: dummy image missing before prune"; exit 1; }
podman system prune -af </dev/null >/dev/null
if podman image exists agos-prune-dummy:latest </dev/null; then
  echo "FAIL: podman system prune -af did not remove dummy image from default root store"
  exit 1
fi
podman system reset -f </dev/null >/dev/null
echo prune-reset-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx prune-reset-ok <<<"$out" || return 1
  after_pid=$(ctr_main_pid ctr-app) || return
  [[ $after_pid == "$before_pid" ]] || {
    echo "FAIL: root podman system reset changed ctr-app MainPID ($before_pid -> $after_pid)"
    return 1
  }
  ctr_clear_reg_log || return
  ctr_undo || return
  ctr_assert_reg_empty || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v1 salt-b seed-from-host quoted-ok-42
}

check_survives_restart() {
  local marker got
  marker=$(remote_bash <<EOF
m="restart-\$(date +%s%N)"
printf '%s\n' "\$m" >"$CTR_DATA_DIR/persisted"
sync
echo "\$m"
EOF
) || return
  halt
  up "$(<"$state/vm")" || return
  ctr_check_info host 127.0.0.1 "$CTR_PORT_OPEN" v1 salt-b seed-from-host quoted-ok-42 || return
  got=$(ctr_http_get host 127.0.0.1 "$CTR_PORT_OPEN" /read/persisted) || return
  [[ $got == "$marker" ]] || { echo "FAIL: persisted marker got '$got', want '$marker'"; return 1; }
}

expect_u11() { ((failed == 0)); }

tests() {
  prepare_containers || return
  expect - "apply pulls missing images and runs containers with env, PATH, quotes and local ID" check_container_runs_stack
  expect - "container reads and writes its folder and refuses writes to :ro folder" check_container_folders
  expect - "non-root container reads secret key from /run/secrets without leaking it" check_container_secret
  expect - "reapplying the live config restores a missing image and its service" check_restore_missing_image
  expect - "container port is closed from outside unless opened in ports" check_container_ports
  expect - "container memory counts in agos.slice and not machine.slice" check_container_memory_in_agos_slice
  expect - "SIGKILL of conmon and then the app restarts containers with and without keys" check_sigkill_recovery
  expect - "existing image asks no registry" check_existing_image_no_registry
  expect - "second image leaves unchanged container PID alone and undo restores first without registry" check_second_image_keeps_unchanged_and_undo
  expect - "stopping a SIGTERM-ignoring container finishes under 20 s and removes it" check_stop_ignores_sigterm_and_remove
  expect - "root podman prune -af and reset -f keep container running and undo working" check_root_prune_and_reset_safe
  expect - "container and its synced folder survive a VM restart" check_survives_restart
  expect U11 "container image runs as a service with recovery, secrets, isolation and undo" expect_u11
}
