# shellcheck shell=bash disable=SC2034,SC2154
# Rootless Docker commands, API socket (DOCKER_HOST) and Compose via Podman. dev/vm runs this.
builds=()
# shellcheck source=dev/tests/trace.bash
. dev/tests/trace.bash

docker_host_in_all_sessions() {
  local want='unix:///run/user/1000/podman/podman.sock'
  local nonlogin login user_mgr root_login root_gen envd_hits
  nonlogin=$(in_vm 'printf "%s" "${DOCKER_HOST:-}"')
  # Clear inherited DOCKER_HOST and NixOS profile guards so bash -lc proves login init independently.
  login=$(in_vm 'env -u DOCKER_HOST -u __ETC_PROFILE_SOURCED -u __ETC_PROFILE_DONE -u __NIXOS_SET_ENVIRONMENT_DONE bash -lc '\''printf "%s" "${DOCKER_HOST:-}"'\''')
  user_mgr=$(in_vm 'systemctl --user show-environment | sed -n "s/^DOCKER_HOST=//p"')
  # Root must not get DOCKER_HOST even with /etc/profile sourced and XDG_RUNTIME_DIR pointing at a live socket.
  root_login=$(in_vm 'sudo -n env -u DOCKER_HOST -u __ETC_PROFILE_SOURCED -u __ETC_PROFILE_DONE -u __NIXOS_SET_ENVIRONMENT_DONE XDG_RUNTIME_DIR=/run/user/1000 bash -lc '\''printf "%s" "${DOCKER_HOST:-}"'\''')
  root_gen=$(in_vm 'sudo -n env -u DOCKER_HOST XDG_RUNTIME_DIR=/run/user/1000 /etc/systemd/user-environment-generators/60-podman-docker-host')
  envd_hits=$(in_vm 'grep -rl "^DOCKER_HOST=" /etc/environment.d/ 2>/dev/null || true')
  echo "non-login=[$nonlogin] login=[$login] systemd-user=[$user_mgr] root-login=[$root_login] root-gen=[$root_gen] envd=[$envd_hits]"
  [[ $nonlogin == "$want" && $login == "$want" && $user_mgr == "$want" && -z $root_login && -z $root_gen && -z $envd_hits ]] || return 1
  # Socket is live and listening.
  in_vm 'test -S /run/user/1000/podman/podman.sock && systemctl --user is-active --quiet podman.socket'
}

not_started_at_boot() {
  in_vm '
    props=$(systemctl --user show -p ActiveState -p ExecMainStartTimestampMonotonic podman.service)
    echo "$props"
    grep -qx "ActiveState=inactive" <<<"$props" || exit 1
    grep -qx "ExecMainStartTimestampMonotonic=0" <<<"$props" || exit 1
    ! pgrep -u agent -x podman >/dev/null'
}

exits_after_idle() {
  # Wait briefly after previous API/Compose checks (default podman service timeout is 5 s).
  in_vm 'for i in $(seq 1 20); do
      systemctl --user is-active --quiet podman.service || break
      sleep 0.5
    done
    st=$(systemctl --user is-active podman.service || true)
    echo "podman.service=$st"
    [[ $st == inactive ]] || exit 1
    ! pgrep -u agent -x podman >/dev/null'
}

docker_cli_and_api() {
  as_agent '
    [[ $EUID == 1000 ]]
    shell_root=$(sed -nE "s/^SHELL_ROOT='\''?([^'\''\" ]+).*/\1/p" "$(type -P agos-check)")
    [[ -d $shell_root/bin ]] || { echo "SHELL_ROOT not found: $shell_root"; exit 1; }
    tar -C "$shell_root" -c bin | podman import - agos-docker-test:latest >/dev/null
    work=$(mktemp -d "$PWD/.docker-api-XXXXXX")
    trap "rm -rf \"$work\"; podman rmi -f agos-docker-test:latest >/dev/null 2>&1 || true" EXIT
    mkdir "$work/bind"
    WORK="$work" timeout 60 python3 - <<"PY"
import http.client, json, os, socket, urllib.parse

docker_host = os.environ["DOCKER_HOST"]
assert docker_host.startswith("unix://"), docker_host
sock_path = urllib.parse.urlparse(docker_host).path
work = os.environ["WORK"]

class UnixConn(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(sock_path)

def req(method, path, body=None):
    conn = UnixConn("localhost", timeout=30)
    headers = {}
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        headers["Content-Type"] = "application/json"
    conn.request(method, path, body=data, headers=headers)
    resp = conn.getresponse()
    payload = resp.read()
    conn.close()
    return resp.status, payload

status, ping = req("GET", "/_ping")
assert status == 200 and ping == b"OK", (status, ping)
status, ver = req("GET", "/version")
assert status == 200, (status, ver)
info = json.loads(ver)
print("api:", info.get("ApiVersion"), "engine:", info.get("Version"))

status, created = req("POST", "/containers/create", {
    "Image": "localhost/agos-docker-test:latest",
    "Cmd": ["/bin/sh", "-c", "echo api-ok; echo owned > /data/api"],
    "HostConfig": {"Binds": [f"{work}/bind:/data"]},
})
assert status == 201, (status, created)
cid = json.loads(created)["Id"]
try:
    assert req("POST", f"/containers/{cid}/start")[0] == 204
    status, waited = req("POST", f"/containers/{cid}/wait")
    assert status == 200 and json.loads(waited)["StatusCode"] == 0, (status, waited)
    status, logs = req("GET", f"/containers/{cid}/logs?stdout=true&stderr=true")
    assert status == 200 and b"api-ok" in logs, (status, logs)
finally:
    assert req("DELETE", f"/containers/{cid}?force=true")[0] in (200, 204)
PY
    image=$(timeout 30 docker images -q localhost/agos-docker-test:latest)
    [[ -n $image ]]
    timeout 30 docker run --rm -v "$work/bind:/data" "$image" /bin/sh -c "echo cli-ok > /data/cli"
    grep -qx cli-ok "$work/bind/cli"
    for file in "$work/bind/api" "$work/bind/cli"; do
      owner=$(stat -c "%u:%g" "$file")
      echo "$file owner=$owner"
      [[ $owner == "1000:100" ]]
    done'
}

ryuk_socket_mount() {
  as_agent '
    shell_root=$(sed -nE "s/^SHELL_ROOT='\''?([^'\''\" ]+).*/\1/p" "$(type -P agos-check)")
    curl_bin=$(readlink -f "$(type -P curl)")
    tar -C "$shell_root" -c bin | podman import - agos-ryuk-test:latest >/dev/null
    trap "podman rmi -f agos-ryuk-test:latest >/dev/null 2>&1 || true" EXIT
    sock=${DOCKER_HOST#unix://}
    out=$(timeout 30 podman run --rm -v "$sock:/var/run/docker.sock" -v /nix/store:/nix/store:ro \
      agos-ryuk-test:latest /bin/sh -c "$curl_bin --max-time 15 -fsS --unix-socket /var/run/docker.sock http://localhost/_ping")
    echo "ryuk-ping=$out"
    [[ $out == OK ]]'
}

compose_local_stack() {
  as_agent '
    docker compose version
    shell_root=$(sed -nE "s/^SHELL_ROOT='\''?([^'\''\" ]+).*/\1/p" "$(type -P agos-check)")
    tar -C "$shell_root" -c bin | podman import - agos-compose-test:latest >/dev/null
    work=$(mktemp -d "$PWD/.compose-test-XXXXXX")
    cleanup() {
      (cd "$work" && timeout 30 docker compose down -t 0) >/dev/null 2>&1 || true
      rm -rf "$work"
      podman rmi -f agos-compose-test:latest >/dev/null 2>&1 || true
    }
    trap cleanup EXIT
    mkdir "$work/data"
    cat >"$work/compose.yaml" <<YAML
services:
  app:
    image: localhost/agos-compose-test:latest
    stdin_open: true
    command: ["/bin/sh", "-c", "echo compose-ok > /data/out; read -r _"]
    volumes:
      - ./data:/data
    healthcheck:
      test: ["CMD", "/bin/sh", "-c", "[ -f /data/out ]"]
      interval: 1s
      timeout: 1s
      retries: 10
  worker:
    image: localhost/agos-compose-test:latest
    stdin_open: true
    command: ["/bin/sh", "-c", "echo worker-ok > /data/worker; read -r _"]
    volumes:
      - ./data:/data
    depends_on:
      app:
        condition: service_healthy
YAML
    cd "$work"
    timeout 60 docker compose up -d --wait
    for i in $(seq 1 20); do
      grep -qx compose-ok data/out 2>/dev/null && grep -qx worker-ok data/worker 2>/dev/null && break
      sleep 0.25
    done
    grep -qx compose-ok data/out
    grep -qx worker-ok data/worker
    for f in data/out data/worker; do
      owner=$(stat -c "%u:%g" "$f")
      echo "$f owner=$owner"
      [[ $owner == "1000:100" ]]
    done
    timeout 30 docker compose down -t 0'
}

podman_reset_preserves_box() {
  as_agent '
    agos box run -- touch /tmp/docker-compat-mark
    agos box run --detach -- xterm
    trap "agos box rm >/dev/null 2>&1 || true" EXIT
    podman system reset --force
    agos box run -- sh -c "ls /tmp/docker-compat-mark && pgrep -l xterm"
    systemctl --user is-active --quiet podman.socket
    out=$(curl --max-time 15 -fsS --unix-socket "${DOCKER_HOST#unix://}" http://localhost/_ping)
    echo "post-reset-ping=$out"
    [[ $out == OK ]]'
}

tests() {
  make_project
  expect U25 "podman.service was never started at boot (socket-activated)" not_started_at_boot
  expect U25 "DOCKER_HOST points to the rootless podman socket for agent only" docker_host_in_all_sessions
  expect U25 "docker images, docker run and the Docker HTTP API preserve bind-mount ownership without root" docker_cli_and_api
  expect U25 "socket bind-mount works for Ryuk-style containers" ryuk_socket_mount
  expect U25 "docker compose runs a local multi-service stack as agent" compose_local_stack
  expect U25 "podman.service exits cleanly after idle timeout" exits_after_idle
  expect U25 "podman system reset preserves running boxes and socket" podman_reset_preserves_box
}
