# shellcheck shell=bash disable=SC2034,SC2154
# Rootless Podman Docker-API socket (DOCKER_HOST) and Compose compatibility. dev/vm runs this.
builds=()
# shellcheck source=dev/tests/trace.bash
. dev/tests/trace.bash

docker_host_in_all_sessions() {
  local want='unix:///run/user/1000/podman/podman.sock'
  local nonlogin login user_mgr root_val
  nonlogin=$(in_vm 'printf "%s" "${DOCKER_HOST:-}"')
  login=$(in_vm 'bash -lc "printf \"%s\" \"\${DOCKER_HOST:-}\""')
  user_mgr=$(in_vm 'systemctl --user show-environment | sed -n "s/^DOCKER_HOST=//p"')
  root_val=$(in_vm 'sudo -n sh -c "printf \"%s\" \"\${DOCKER_HOST:-}\""')
  echo "non-login=[$nonlogin] login=[$login] systemd-user=[$user_mgr] root=[$root_val]"
  [[ $nonlogin == "$want" && $login == "$want" && $user_mgr == "$want" && -z $root_val ]] || return 1
  # Socket is live and listening.
  in_vm 'test -S /run/user/1000/podman/podman.sock && systemctl --user is-active --quiet podman.socket'
}

socket_activated_idle() {
  # Wait briefly in case a previous check triggered podman.service (default timeout is 5 s).
  in_vm 'for i in $(seq 1 20); do
      systemctl --user is-active --quiet podman.service || break
      sleep 0.5
    done
    st=$(systemctl --user is-active podman.service || true)
    echo "podman.service=$st"
    [[ $st == inactive ]] || exit 1
    ! pgrep -u agent -x podman >/dev/null'
}

docker_api_and_bind_mount() {
  as_agent '
    shell_root=$(sed -nE "s/^SHELL_ROOT='\''?([^'\''\" ]+).*/\1/p" "$(type -P agos-check)")
    [[ -d $shell_root/bin ]] || { echo "SHELL_ROOT not found: $shell_root"; exit 1; }
    tar -C "$shell_root" -c bin | podman import - agos-docker-test:latest >/dev/null
    work=$(mktemp -d "$PWD/.docker-api-XXXXXX")
    trap "rm -rf \"$work\"; podman rmi -f agos-docker-test:latest >/dev/null 2>&1 || true" EXIT
    mkdir "$work/bind"
    WORK="$work" python3 - <<"PY"
import http.client, json, os, socket, urllib.parse

docker_host = os.environ["DOCKER_HOST"]
assert docker_host.startswith("unix://"), docker_host
sock_path = urllib.parse.urlparse(docker_host).path
work = os.environ["WORK"]

class UnixConn(http.client.HTTPConnection):
    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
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
    "Cmd": ["/bin/sh", "-c", "echo api-ok; echo owned > /data/file"],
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
    owner=$(stat -c "%u:%g" "$work/bind/file")
    echo "bind-mount owner=$owner"
    [[ $owner == "1000:100" ]]'
}

ryuk_socket_mount() {
  as_agent '
    shell_root=$(sed -nE "s/^SHELL_ROOT='\''?([^'\''\" ]+).*/\1/p" "$(type -P agos-check)")
    curl_bin=$(readlink -f "$(type -P curl)")
    tar -C "$shell_root" -c bin | podman import - agos-ryuk-test:latest >/dev/null
    trap "podman rmi -f agos-ryuk-test:latest >/dev/null 2>&1 || true" EXIT
    sock=${DOCKER_HOST#unix://}
    out=$(podman run --rm -v "$sock:/var/run/docker.sock" -v /nix/store:/nix/store:ro \
      agos-ryuk-test:latest /bin/sh -c "$curl_bin -fsS --unix-socket /var/run/docker.sock http://localhost/_ping")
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
      (cd "$work" && docker compose down -t 0) >/dev/null 2>&1 || true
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
    docker compose up -d --wait
    grep -qx compose-ok data/out
    grep -qx worker-ok data/worker
    for f in data/out data/worker; do
      owner=$(stat -c "%u:%g" "$f")
      echo "$f owner=$owner"
      [[ $owner == "1000:100" ]]
    done
    docker compose down -t 0'
}

podman_reset_preserves_box() {
  as_agent '
    agos box run -- touch /tmp/docker-compat-mark
    agos box run --detach -- xterm
    trap "agos box rm >/dev/null 2>&1 || true" EXIT
    podman system reset --force
    agos box run -- sh -c "ls /tmp/docker-compat-mark && pgrep -l xterm"
    systemctl --user is-active --quiet podman.socket
    out=$(curl -fsS --unix-socket "${DOCKER_HOST#unix://}" http://localhost/_ping)
    echo "post-reset-ping=$out"
    [[ $out == OK ]]'
}

tests() {
  make_project
  expect - "podman.service is not running at boot (socket-activated)" socket_activated_idle
  expect - "DOCKER_HOST points to the rootless podman socket in all sessions" docker_host_in_all_sessions
  expect - "Docker HTTP API and bind-mount ownership work without root" docker_api_and_bind_mount
  expect - "socket bind-mount works for Ryuk-style containers" ryuk_socket_mount
  expect - "docker compose runs a local multi-service stack as agent" compose_local_stack
  expect - "podman.service exits cleanly after idle timeout" socket_activated_idle
  expect - "podman system reset preserves running boxes and socket" podman_reset_preserves_box
}
