# shellcheck shell=bash disable=SC2034,SC2154
# Image names, missing images and interrupted registry downloads.
# shellcheck source=dev/tests/container.bash
. dev/tests/container.bash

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

check_sync_after_pull() {
  local first=$CTR_REG/test/app@$DIGEST_V1 second=$CTR_REG/test/app@$DIGEST_V2
  local missing=$CTR_REG/test/missing@sha256:0000000000000000000000000000000000000000000000000000000000000000
  write_ctr_config "Part { images: [\"$first\", \"$second\", \"$missing\"] }" || return
  tar -C "$try" -c config | in_vm 'mkdir agos-sync && tar -C agos-sync -xm && agos-evaluate --with-source agos-sync/config >sync.json' || return
  in_vm "sudo bash -se -- $first $second" <<'SH'
gate=$(mktemp -d)
trap 'rm -rf "$gate"' EXIT
cat >"$gate/watch" <<'BASH'
sync() {
  command sync "$@" || return
  if [[ $* == "-f /var/lib/agos/containers" ]]; then
    podman --root "$2" image exists "$first" || return
    if podman --root "$2" image exists "$second"; then echo both; else echo first; fi >>"$gate/log"
  fi
}
BASH
rc=0
BASH_ENV=$gate/watch gate=$gate first=$1 second=$2 agos-apply --evaluated <sync.json || rc=$?
[[ $rc == 3 ]]
podman --root /var/lib/agos/containers image exists "$2"
[[ -f $gate/log && $(<"$gate/log") == $'first\nboth' ]] || { echo "each image must be synced before the next pull"; exit 1; }
SH
}

check_container_state() {
  local dir=/var/lib/ctr-state metadata marker
  in_vm "sudo install -d -o 999 -g 999 -m 0700 $dir" || return
  apply_ctr_config "container(\"ctr-state\", \"$CTR_REG/test/app@$DIGEST_NONROOT\", [],
    [\"/nix/store:/nix/store:ro\", \"$dir:/data\"], [], \"serve 8212 /data\")" || return
  for marker in before after; do
    if [[ $marker == after ]]; then in_vm 'sudo systemctl restart ctr-state' || return; fi
    metadata=$(in_vm "sudo stat -c %u:%g:%a $dir") || return
    [[ $metadata == 999:999:700 ]] || { echo "$dir became $metadata $marker restart"; return 1; }
    ctr_check_info host 127.0.0.1 8212 v1-nr "" || return
    [[ $(ctr_http_get host 127.0.0.1 8212 "/write/$marker") == wrote ]] || return 1
    [[ $(in_vm "sudo stat -c %u $dir/$marker") == 999 ]] || return 1
  done
}

tests() {
  prepare_containers || return
  expect - "the reference example evaluates to three database services" check_container_example
  expect - "tag-only image is refused and prints current digest" check_tag_only_refused
  expect - "missing local image ID is refused before switching" check_missing_local_id_refused
  expect - "missing image exits 3, a silent registry leaves the lock free and Ctrl-C stops the pull" check_missing_and_silent_registry
  expect - "concurrent pulls keep their own layers and clean up after timeout and SIGKILL" check_interrupted_pulls
  expect - "each downloaded image is synced even if a later pull fails" check_sync_after_pull
  expect - "a non-root image can write /var/lib/NAME before and after restart with unchanged owner and mode" check_container_state
}
