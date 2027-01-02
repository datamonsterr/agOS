# shellcheck shell=bash disable=SC2034,SC2154
# Containers as services (U11): digest pinning, local image ID, local registry pull,
# storage isolation, folders, quotes, PATH in env, secrets for non-root UID, ports,
# agos.slice memory accounting, SIGKILL recovery, SIGTERM-ignoring stop, unchanged PID,
# removal, undo, root prune/reset and VM restart.
builds=()
# shellcheck source=dev/tests/container.bash
. dev/tests/container.bash

DIGEST_V1=
DIGEST_V2=
DIGEST_NONROOT=
LOCAL_ID=

check_container_example() {
  write_ctr_config "" || return
  sed -n '/^## Containers$/,/^```$/p' docs/src/content/docs/reference/config-schema.md |
    sed '1,/^```blood$/d; $d' >"$try/config/example.blood" || return
  sed -i "s|parts: my_parts()|parts: databases(\"docker.io/library/mysql@$DIGEST_V1\", \"docker.io/library/mongo@$DIGEST_V2\", \"docker.io/library/influxdb@$DIGEST_NONROOT\")|" "$try/config/machines.blood" || return
  tar -C "$try" -c config | in_vm 'mkdir agos-example && tar -C agos-example -xm && agos evaluate agos-example/config' |
    jq -e '.[0].parts | [.[].services[].name] == ["mysql", "mongo", "influx"] and .[0].services[0].keys == ["mysql-root"]'
}

check_tag_only_refused() {
  local before out rc=0
  before=$(in_vm readlink /run/current-system) || return
  out=$(apply_ctr_config "container(\"ctr-tag\", \"$CTR_REG/test/app:v1\")" 2>&1) || rc=$?
  if ((rc == 0)); then
    echo "FAIL: tag-only image was accepted by agos apply"
    return 1
  fi
  if [[ $out == *"$CTR_REG/test/app@$DIGEST_V1"* ]]; then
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

check_missing_local_id_refused() {
  local before missing_id out rc=0
  before=$(in_vm readlink /run/current-system) || return
  missing_id="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  out=$(apply_ctr_config "container(\"ctr-noid\", \"$missing_id\")" 2>&1) || rc=$?
  if ((rc == 0)); then
    echo "FAIL: missing local image ID was accepted by agos apply"
    return 1
  fi
  if [[ $out == *"$missing_id"* ]]; then
    :
  else
    echo "FAIL: refusal did not name missing image ID $missing_id:"
    tail -n 20 <<<"$out"
    return 1
  fi
  if [[ $out == *'so this machine is back on'* ]]; then
    echo "FAIL: missing local image ID triggered a rollback instead of refusing before switching"
    return 1
  fi
  [[ $(in_vm readlink /run/current-system) == "$before" ]] || {
    echo "FAIL: current-system changed after refused missing local image ID"
    return 1
  }
}

check_missing_and_silent_registry() {
  local before bad_digest out rc=0
  before=$(in_vm readlink /run/current-system) || return
  bad_digest="sha256:0000000000000000000000000000000000000000000000000000000000000000"
  # 1. Good registry missing digest: exits with 3, names the image, keeps system.
  write_ctr_config "container(\"ctr-miss\", \"$CTR_REG/test/missing@$bad_digest\")" || return
  tar -C "$try" -c config | in_vm 'rm -rf agos-miss && mkdir agos-miss && tar -C agos-miss -xm' || return
  out=$(in_vm "agos apply agos-miss/config </dev/null" 2>&1) || rc=$?
  if ((rc != 3)); then
    echo "FAIL: missing image on good registry exited with $rc (want 3):"
    tail -n 20 <<<"$out"
    return 1
  fi
  if [[ $out == *"$CTR_REG/test/missing@$bad_digest"* ]]; then
    :
  else
    echo "FAIL: exit-3 message did not name missing image:"
    tail -n 20 <<<"$out"
    return 1
  fi
  [[ $(in_vm readlink /run/current-system) == "$before" ]] || {
    echo "FAIL: current-system changed after missing image on good registry"
    return 1
  }

  # 2. Silent registry: wait for a real TCP connect before checking the activate lock.
  ctr_clear_reg_log || return
  write_ctr_config "container(\"ctr-silent\", \"$CTR_SILENT/test/missing@$bad_digest\")" || return
  tar -C "$try" -c config | in_vm 'rm -rf agos-silent && mkdir agos-silent && tar -C agos-silent -xm' || return
  # The owner runs agos as agent. Its sudo and the pull must both see the terminal interrupt.
  in_vm 'python3 -' <<'PYTHON' || return
import os, pathlib, pty, subprocess, time

pid, fd = pty.fork()
if not pid:
    os.execlp("agos", "agos", "apply", "agos-silent/config")
pull = r"[p]odman.* pull .*127.0.0.1:5001/test/missing@"
try:
    deadline = time.monotonic() + 20
    while "connect" not in pathlib.Path("/run/agos-ctr-silent.log").read_text():
        assert time.monotonic() < deadline and not os.waitpid(pid, os.WNOHANG)[0], "no registry connection"
        time.sleep(0.05)
    subprocess.run(["sudo", "flock", "-n", "/run/agos-activate.lock", "true"], check=True)
    subprocess.run(["sudo", "pgrep", "-f", pull], check=True, stdout=subprocess.DEVNULL)
    start = time.monotonic()
    os.write(fd, b"\x03")
    while True:
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            assert status != 0, "Ctrl-C reported success"
            break
        assert time.monotonic() - start < 2, "agos apply still running 2 s after Ctrl-C"
        time.sleep(0.02)
    assert subprocess.run(["sudo", "pgrep", "-f", pull]).returncode == 1, "pull survived Ctrl-C"
    print(f"--    Ctrl-C through sudo stopped apply and pull in {time.monotonic() - start:.2f} s")
finally:
    os.close(fd)
    subprocess.run(["sudo", "pkill", "-f", pull])
PYTHON
  [[ $(in_vm readlink /run/current-system) == "$before" ]] || {
    echo "FAIL: current-system changed after silent registry attempt"
    return 1
  }
}

check_interrupted_pulls() {
  local before
  before=$(in_vm readlink /run/current-system) || return
  write_ctr_config "container(\"ctr-slow\", \"$CTR_REG/test/slow@$DIGEST_V1\")" || return
  tar -C "$try" -c config | in_vm 'mkdir agos-slow && tar -C agos-slow -xm && agos-evaluate --with-source agos-slow/config >slow.json' || return
  in_vm 'sudo python3 -' <<'PYTHON' || return
import os, pathlib, signal, subprocess, time

root = pathlib.Path("/var/lib/agos/image-pulls")
pulls = []

def partial():
    files = set()
    for d in (root, pathlib.Path("/var/tmp")):
        for f in d.glob("**/container_images_storage*/*"):
            try:
                if f.stat().st_size >= 8192:
                    files.add(f)
            except FileNotFoundError:
                pass  # The next apply may already be removing this layer.
    return files

def start():
    old = partial()
    with open("slow.json") as config:
        p = subprocess.Popen(["agos-apply", "--evaluated"], stdin=config, stderr=subprocess.PIPE, start_new_session=True)
    pulls.append(p)
    end = time.monotonic() + 10
    while not (new := partial() - old):
        assert p.poll() is None and time.monotonic() < end, "no layer being downloaded"
        time.sleep(0.05)
    return p, next(iter(new))

def expire(p, layer):
    # Fire the real timer early, while the registry is still sending data.
    timer = subprocess.check_output(["pgrep", "-a", "-s", str(p.pid), "-x", "timeout"])
    subprocess.run(["pkill", "-ALRM", "-s", str(p.pid), "-x", "timeout"], check=True)
    err = p.communicate(timeout=8)[1].decode()
    assert not layer.exists(), f"timeout left a partial layer at {layer}"
    assert p.returncode == 3 and b" 1h " in timer and "1 h" in err, err

try:
    a, first = start()
    b, second = start()
    assert first.exists(), "the second apply removed the first download"
    os.killpg(a.pid, signal.SIGKILL)
    a.wait(timeout=2)
    expire(b, second)
    assert first.exists(), "SIGKILL did not leave a partial layer to collect"
    c, third = start()
    assert not first.exists(), "next apply left the killed download on disk"
    assert root in third.parents, third
    expire(c, third)
    assert not list(root.iterdir()) and not partial(), "temporary downloads survived"
finally:
    for p in pulls:
        if p.poll() is None:
            os.killpg(p.pid, signal.SIGKILL)
            p.wait()
PYTHON
  [[ $(in_vm readlink /run/current-system) == "$before" ]]
}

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
  ctr_check_sigkill_recovery ctr-app 127.0.0.1 "$CTR_PORT_OPEN" v1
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
  if ! setup_ctr_env; then
    echo "FAIL -     setup container test registry and images"
    failed=1
    return 1
  fi
  DIGEST_V1=$(ctr_read_file v1) || true
  DIGEST_V2=$(ctr_read_file v2) || true
  DIGEST_NONROOT=$(ctr_read_file nonroot) || true
  LOCAL_ID=$(ctr_read_file local) || true
  if [[ -z $DIGEST_V1 || -z $DIGEST_V2 || -z $DIGEST_NONROOT || -z $LOCAL_ID ]]; then
    echo "FAIL -     missing built image digests or local ID (v1='$DIGEST_V1' v2='$DIGEST_V2' nr='$DIGEST_NONROOT' id='$LOCAL_ID')"
    failed=1
    return 1
  fi
  echo "--    built images: v1=$DIGEST_V1 v2=$DIGEST_V2 nonroot=$DIGEST_NONROOT local=$LOCAL_ID"
  expect - "the reference example evaluates to three database services" check_container_example
  expect - "tag-only image is refused and prints current digest" check_tag_only_refused
  expect - "missing local image ID is refused before switching" check_missing_local_id_refused
  expect - "missing image exits 3, a silent registry leaves the lock free and Ctrl-C stops the pull" check_missing_and_silent_registry
  expect - "concurrent pulls keep their own layers and clean up after timeout and SIGKILL" check_interrupted_pulls
  expect - "apply pulls missing images and runs containers with env, PATH, quotes and local ID" check_container_runs_stack
  expect - "container reads and writes its folder and refuses writes to :ro folder" check_container_folders
  expect - "non-root container reads secret key from /run/secrets without leaking it" check_container_secret
  expect - "reapplying the live config restores a missing image and its service" check_restore_missing_image
  expect - "container port is closed from outside unless opened in ports" check_container_ports
  expect - "container memory counts in agos.slice and not machine.slice" check_container_memory_in_agos_slice
  expect - "SIGKILL of conmon and then the app restarts the container" check_sigkill_recovery
  expect - "existing image asks no registry" check_existing_image_no_registry
  expect - "second image leaves unchanged container PID alone and undo restores first without registry" check_second_image_keeps_unchanged_and_undo
  expect - "stopping a SIGTERM-ignoring container finishes under 20 s and removes it" check_stop_ignores_sigterm_and_remove
  expect - "root podman prune -af and reset -f keep container running and undo working" check_root_prune_and_reset_safe
  expect - "container and its synced folder survive a VM restart" check_survives_restart
  expect U11 "container image runs as a service with recovery, secrets, isolation and undo" expect_u11
}
