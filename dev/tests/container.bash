# shellcheck shell=bash disable=SC2034,SC2154
# Shared fixtures for the container and image checks (U11).
try=$state/try
CTR_REG=127.0.0.1:5000
CTR_SILENT=127.0.0.1:5001
CTR_ROOT_STORE=/var/lib/agos/containers
CTR_RUN_STORE=/run/agos-containers
CTR_TMP_STORE=/run/agos-containers/libpod
CTR_DATA_DIR=/srv/agos-ctr-data
CTR_CFG_DIR=/srv/agos-ctr-cfg
CTR_QUOTED_DIR="/srv/agos ctr 'd'"
CTR_PORT_OPEN=8210
CTR_PORT_CLOSED=8211
CTR_PORT_LOCAL=8213
CTR_PORT_SECRET=8214
CTR_PORT_IGNORE=8215
CTR_APP_NOTE='a b $HOME "c"'
CTR_PY='py=$(if [[ -s /run/agos-ctr-python3 ]]; then cat /run/agos-ctr-python3; else readlink -f "$(command -v python3)"; fi)'

remote_bash() { # SCRIPT on stdin; runs from a temp file so commands cannot eat stdin
  in_vm 'f=$(mktemp /tmp/agos-ctr-test.XXXXXX) && cat >"$f" && sudo bash -euo pipefail "$f" </dev/null; r=$?; rm -f "$f"; exit "$r"'
}

write_ctr_config() { # PARTS [EXTRA_SERVICES]
  local extra=${2:-}
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
pub fn my_services() -> Vec<Service> { [$extra] }
EOF
  sed -i '0,/open_ports: .*/s//open_ports: [], services: my_services(), parts: my_parts()/' "$try/config/machines.blood"
}

apply_ctr_config() { write_ctr_config "$@" && apply "$try"; }

ctr_undo() {
  in_vm 's=${EPOCHREALTIME/./}; agos undo && echo "--    undo: $(((${EPOCHREALTIME/./} - s) / 1000)) ms"' </dev/null
}

ctr_part_app() { # DIGEST SALT
  cat <<EOF
container(
  "ctr-app",
  "$CTR_REG/test/app@$1",
  [Port { number: $CTR_PORT_OPEN }],
  ["/nix/store:/nix/store:ro", "$CTR_DATA_DIR:/data", "$CTR_CFG_DIR:/cfg:ro", "$CTR_QUOTED_DIR:/quoted:ro"],
  [
    EnvVar { name: "APP_SALT", value: "$2" },
    EnvVar { name: "APP_NOTE", value: "a b \$\$HOME \\"c\\"" },
    EnvVar { name: "PATH", value: "/nonexistent" },
  ],
  "serve $CTR_PORT_OPEN /data /cfg /quoted 'a b' \\"\$\$HOME\\" ; * '' 100%",
)
EOF
}

ctr_part_closed() { # DIGEST
  cat <<EOF
container(
  "ctr-closed",
  "$CTR_REG/test/app@$1",
  [],
  ["/nix/store:/nix/store:ro", "$CTR_DATA_DIR:/data", "$CTR_CFG_DIR:/cfg:ro"],
  [EnvVar { name: "APP_SALT", value: "closed" }],
  "serve $CTR_PORT_CLOSED /data /cfg",
)
EOF
}

ctr_part_local() { # IMAGE_ID
  cat <<EOF
container(
  "ctr-local",
  "$1",
  [],
  ["/nix/store:/nix/store:ro"],
  [EnvVar { name: "APP_SALT", value: "local-s1" }],
  "serve $CTR_PORT_LOCAL",
)
EOF
}

ctr_part_secret() { # DIGEST
  cat <<EOF
container(
  "ctr-secret",
  "$CTR_REG/test/app@$1",
  [],
  ["/nix/store:/nix/store:ro"],
  [EnvVar { name: "APP_SALT", value: "secret-s1" }],
  "serve $CTR_PORT_SECRET",
  ["demo.key"],
)
EOF
}

ctr_part_ignore() { # DIGEST
  cat <<EOF
container(
  "ctr-ignore",
  "$CTR_REG/test/app@$1",
  [],
  ["/nix/store:/nix/store:ro"],
  [EnvVar { name: "APP_SALT", value: "ignore-s1" }, EnvVar { name: "IGNORE_SIGTERM", value: "1" }],
  "serve $CTR_PORT_IGNORE",
)
EOF
}

setup_ctr_env() {
  local out
  out=$(remote_bash 2>&1 <<'EOF'
py=$(readlink -f "$(command -v python3 || true)" || true)
[[ -n $py && -x $py ]] || { echo "missing python3 in sudo PATH=$PATH"; exit 1; }
echo "$py" >/run/agos-ctr-python3

shell_root=$(sed -nE 's/.*SHELL_ROOT=["'\'']?([^"'\'' ]+).*/\1/p' "$(command -v agos-check)" | head -n 1)
[[ -n $shell_root && -d $shell_root/bin ]] || { echo "missing SHELL_ROOT in agos-check (got '$shell_root')"; exit 1; }
echo "$shell_root" >/run/agos-ctr-shell-root

# Network namespace for external firewall probes.
ip netns del ctrns 2>/dev/null || true
ip link del ctr0 2>/dev/null || true
ip netns add ctrns
ip link add ctr0 type veth peer name ctrn netns ctrns
ip addr add 192.0.2.1/24 dev ctr0
ip link set ctr0 up
ip -n ctrns link set lo up
ip -n ctrns addr add 192.0.2.2/24 dev ctrn
ip -n ctrns link set ctrn up
ip -n ctrns route add default via 192.0.2.1

# Folder fixtures for rw, ro, and quoted bind mounts.
rm -rf /srv/agos-ctr-data /srv/agos-ctr-cfg "/srv/agos ctr 'd'"
mkdir -p /srv/agos-ctr-data /srv/agos-ctr-cfg "/srv/agos ctr 'd'"
chmod 0777 /srv/agos-ctr-data
printf 'seed-from-host\n' >/srv/agos-ctr-cfg/seed
chmod 0644 /srv/agos-ctr-cfg/seed
printf 'quoted-ok-42\n' >"/srv/agos ctr 'd'/marker"
chmod 0644 "/srv/agos ctr 'd'/marker"

# Minimal OCI / Docker Registry v2 server + silent TCP acceptor.
cat >/run/agos-ctr-registry.py <<'PY'
import hashlib, http.server, os, socket, socketserver, sys, threading, time, urllib.parse, uuid

def run_registry(port, root, log_path):
    blobs = os.path.join(root, "blobs")
    uploads = os.path.join(root, "uploads")
    manifests = os.path.join(root, "manifests")
    tags = os.path.join(root, "tags")
    for d in (blobs, uploads, manifests, tags):
        os.makedirs(d, exist_ok=True)
    lock = threading.Lock()

    def log_req(method, path):
        with lock:
            with open(log_path, "a") as f:
                f.write(f"{method} {path}\n")
                f.flush()

    def resolve_manifest(repo, ref):
        if ref.startswith("sha256:"):
            digest = ref
        else:
            tp = os.path.join(tags, repo.replace("/", "_"), ref)
            if not os.path.isfile(tp):
                return None, None, None
            digest = open(tp).read().strip()
        mp = os.path.join(manifests, digest.replace(":", "_"))
        ct_path = mp + ".ct"
        if not os.path.isfile(mp):
            return None, None, None
        ct = open(ct_path).read().strip() if os.path.isfile(ct_path) else "application/vnd.oci.image.manifest.v1+json"
        return digest, ct, open(mp, "rb").read()

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def log_message(self, *args):
            pass
        def _send(self, code, body=b"", headers=None):
            self.send_response(code)
            self.send_header("Docker-Distribution-Api-Version", "registry/2.0")
            if headers:
                for k, v in headers.items():
                    self.send_header(k, str(v))
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            if body and self.command != "HEAD":
                if self.path.startswith("/v2/test/slow/blobs/") and len(body) > 65536:
                    for i in range(0, len(body), 8192):
                        self.wfile.write(body[i:i+8192])
                        time.sleep(0.25)
                else:
                    self.wfile.write(body)
        def _read_body(self):
            te = self.headers.get("Transfer-Encoding", "").lower()
            if "chunked" in te:
                parts = []
                while True:
                    line = self.rfile.readline().strip()
                    n = int(line, 16)
                    if n == 0:
                        self.rfile.readline()
                        break
                    parts.append(self.rfile.read(n))
                    self.rfile.readline()
                return b"".join(parts)
            cl = self.headers.get("Content-Length")
            return self.rfile.read(int(cl)) if cl else b""
        def _parse(self):
            u = urllib.parse.urlsplit(self.path)
            qs = urllib.parse.parse_qs(u.query)
            return u.path, qs
        def do_HEAD(self):
            self._handle(head=True)
        def do_GET(self):
            self._handle(head=False)
        def do_POST(self):
            path, qs = self._parse()
            log_req("POST", path)
            if path.startswith("/v2/") and path.endswith("/blobs/uploads/"):
                repo = path[4:-len("/blobs/uploads/")]
                if "digest" in qs:
                    data = self._read_body()
                    dg = qs["digest"][0]
                    bp = os.path.join(blobs, dg.replace(":", "_"))
                    open(bp, "wb").write(data)
                    self._send(201, headers={"Docker-Content-Digest": dg, "Location": f"/v2/{repo}/blobs/{dg}"})
                    return
                uid = str(uuid.uuid4())
                open(os.path.join(uploads, uid), "wb").close()
                self._send(202, headers={"Location": f"/v2/{repo}/blobs/uploads/{uid}", "Docker-Upload-UUID": uid, "Range": "0-0"})
                return
            self._send(404)
        def do_PATCH(self):
            path, _ = self._parse()
            log_req("PATCH", path)
            if "/blobs/uploads/" in path:
                uid = path.rsplit("/", 1)[1]
                up = os.path.join(uploads, uid)
                if not os.path.isfile(up):
                    self._send(404)
                    return
                data = self._read_body()
                with open(up, "ab") as f:
                    f.write(data)
                sz = os.path.getsize(up)
                repo = path[4:].split("/blobs/uploads/")[0]
                self._send(202, headers={"Location": f"/v2/{repo}/blobs/uploads/{uid}", "Docker-Upload-UUID": uid, "Range": f"0-{max(sz-1,0)}"})
                return
            self._send(404)
        def do_PUT(self):
            path, qs = self._parse()
            log_req("PUT", path)
            if "/blobs/uploads/" in path:
                uid = path.rsplit("/", 1)[1]
                up = os.path.join(uploads, uid)
                if not os.path.isfile(up):
                    self._send(404)
                    return
                data = self._read_body()
                if data:
                    with open(up, "ab") as f:
                        f.write(data)
                raw = open(up, "rb").read()
                actual = "sha256:" + hashlib.sha256(raw).hexdigest()
                dg = qs.get("digest", [actual])[0]
                if dg != actual:
                    self._send(400, b"digest mismatch")
                    return
                bp = os.path.join(blobs, dg.replace(":", "_"))
                os.replace(up, bp)
                repo = path[4:].split("/blobs/uploads/")[0]
                self._send(201, headers={"Docker-Content-Digest": dg, "Location": f"/v2/{repo}/blobs/{dg}"})
                return
            if "/manifests/" in path:
                repo, ref = path[4:].split("/manifests/", 1)
                data = self._read_body()
                dg = "sha256:" + hashlib.sha256(data).hexdigest()
                mp = os.path.join(manifests, dg.replace(":", "_"))
                open(mp, "wb").write(data)
                ct = self.headers.get("Content-Type", "application/vnd.oci.image.manifest.v1+json")
                open(mp + ".ct", "w").write(ct)
                if not ref.startswith("sha256:"):
                    td = os.path.join(tags, repo.replace("/", "_"))
                    os.makedirs(td, exist_ok=True)
                    open(os.path.join(td, ref), "w").write(dg)
                self._send(201, headers={"Docker-Content-Digest": dg, "Location": f"/v2/{repo}/manifests/{dg}"})
                return
            self._send(404)
        def do_DELETE(self):
            path, _ = self._parse()
            log_req("DELETE", path)
            if "/blobs/uploads/" in path:
                uid = path.rsplit("/", 1)[1]
                up = os.path.join(uploads, uid)
                if os.path.exists(up):
                    os.remove(up)
                self._send(204)
                return
            self._send(404)
        def _handle(self, head):
            path, _ = self._parse()
            log_req("HEAD" if head else "GET", path)
            if path in ("/v2", "/v2/"):
                self._send(200)
                return
            if "/blobs/" in path:
                _, dg = path[4:].split("/blobs/", 1)
                bp = os.path.join(blobs, dg.replace(":", "_"))
                if not os.path.isfile(bp):
                    self._send(404)
                    return
                data = open(bp, "rb").read()
                self._send(200, b"" if head else data, {"Docker-Content-Digest": dg, "Content-Type": "application/octet-stream"})
                return
            if "/manifests/" in path:
                repo, ref = path[4:].split("/manifests/", 1)
                dg, ct, data = resolve_manifest(repo, ref)
                if data is None:
                    self._send(404)
                    return
                self._send(200, b"" if head else data, {"Docker-Content-Digest": dg, "Content-Type": ct})
                return
            self._send(404)

    class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True
        allow_reuse_address = True

    srv = Server(("127.0.0.1", port), Handler)
    srv.serve_forever()

def run_silent(port, log_path):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", port))
    s.listen(16)
    while True:
        c, _ = s.accept()
        with open(log_path, "a") as f:
            f.write("connect\n")
            f.flush()
        def hold(sock):
            try:
                sock.recv(1024)
            except OSError:
                pass
            time.sleep(60)
            sock.close()
        threading.Thread(target=hold, args=(c,), daemon=True).start()

mode = sys.argv[1]
if mode == "registry":
    run_registry(int(sys.argv[2]), sys.argv[3], sys.argv[4])
elif mode == "silent":
    run_silent(int(sys.argv[2]), sys.argv[3])
PY

# Tiny HTTP server packaged inside the test images.
cat >/run/agos-ctr-app.py <<'PY'
import http.server, json, os, signal, socketserver, sys

ver = os.environ.get("APP_VERSION", "unknown")
salt = os.environ.get("APP_SALT", "")
ignore_term = os.environ.get("IGNORE_SIGTERM", "") == "1"
if ignore_term:
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
else:
    signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
held = []

def main():
    args = sys.argv[1:]
    port = int(args[1]) if len(args) > 1 else 8210
    data_dir = args[2] if len(args) > 2 else ""
    cfg_dir = args[3] if len(args) > 3 else ""
    quoted_dir = args[4] if len(args) > 4 else ""

    class H(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass
        def do_GET(self):
            if self.path == "/info":
                body = json.dumps({
                    "version": ver,
                    "salt": salt,
                    "computed": 6 * 7,
                    "pid": os.getpid(),
                    "uid": os.getuid(),
                    "cwd": os.getcwd(),
                    "argv": args,
                    "data_files": sorted(os.listdir(data_dir)) if data_dir and os.path.isdir(data_dir) else [],
                    "cfg_seed": open(os.path.join(cfg_dir, "seed")).read().strip() if cfg_dir and os.path.isfile(os.path.join(cfg_dir, "seed")) else "",
                    "quoted_marker": open(os.path.join(quoted_dir, "marker")).read().strip() if quoted_dir and os.path.isfile(os.path.join(quoted_dir, "marker")) else "",
                }).encode()
            elif self.path == "/env":
                body = json.dumps(dict(os.environ)).encode()
            elif self.path.startswith("/secret/"):
                name = self.path[len("/secret/"):]
                p = os.path.join("/run/secrets", name)
                if "/" in name:
                    self.send_response(400); self.end_headers(); return
                try:
                    body = open(p, "rb").read()
                except FileNotFoundError:
                    self.send_response(404); self.end_headers(); return
                except PermissionError as e:
                    body = f"EACCES:{e}\n".encode()
                    self.send_response(403)
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    return
            elif self.path.startswith("/read/"):
                name = self.path[len("/read/"):]
                p = os.path.join(data_dir, name)
                if not data_dir or "/" in name or not os.path.isfile(p):
                    self.send_response(404); self.end_headers(); return
                body = open(p, "rb").read()
            elif self.path.startswith("/write/"):
                name = self.path[len("/write/"):]
                if not data_dir or "/" in name:
                    self.send_response(400); self.end_headers(); return
                open(os.path.join(data_dir, name), "w").write(f"{ver}:{salt}:{os.getpid()}\n")
                body = b"wrote\n"
            elif self.path == "/try-ro":
                if not cfg_dir:
                    self.send_response(400); self.end_headers(); return
                try:
                    open(os.path.join(cfg_dir, "should-fail"), "w").write("no")
                    body = b"WRITABLE\n"
                except OSError as e:
                    body = f"RO:{e.errno}\n".encode()
            elif self.path.startswith("/alloc/"):
                mb = int(self.path[len("/alloc/"):])
                held.append(bytearray(b"A" * (mb * 1024 * 1024)))
                body = f"alloc:{mb}:{len(held)}\n".encode()
            elif self.path == "/free":
                held.clear()
                body = b"freed\n"
            else:
                self.send_response(404); self.end_headers(); return
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True
        allow_reuse_address = True

    S(("0.0.0.0", port), H).serve_forever()

if __name__ == "__main__":
    main()
PY

# Podman 6.2.1 uses HTTPS even for 127.0.0.1 and localhost unless marked insecure.
mkdir -p /etc/containers/registries.conf.d
cat >/etc/containers/registries.conf.d/90-agos-test-registry.conf <<'TOML'
[[registry]]
location = "127.0.0.1:5000"
insecure = true

[[registry]]
location = "127.0.0.1:5001"
insecure = true
TOML

# Write secret canary for USER 999 secret mount test.
mkdir -p /run/agos/keys
chmod 0700 /run/agos/keys
canary="ctr-secret-$RANDOM-$(date +%s%N)"
printf '%s' "$canary" >/run/agos/keys/demo.key.new
chmod 0600 /run/agos/keys/demo.key.new
mv -fT /run/agos/keys/demo.key.new /run/agos/keys/demo.key

# Start local registry and silent registry as transient units.
systemctl stop agos-ctr-reg agos-ctr-silent 2>/dev/null || true
systemctl reset-failed agos-ctr-reg agos-ctr-silent 2>/dev/null || true
rm -rf /run/agos-ctr-reg /run/agos-ctr-reg.log /run/agos-ctr-silent.log
mkdir -p /run/agos-ctr-reg
: >/run/agos-ctr-reg.log
: >/run/agos-ctr-silent.log
systemd-run --quiet --unit=agos-ctr-reg "$py" /run/agos-ctr-registry.py registry 5000 /run/agos-ctr-reg /run/agos-ctr-reg.log
systemd-run --quiet --unit=agos-ctr-silent "$py" /run/agos-ctr-registry.py silent 5001 /run/agos-ctr-silent.log

timeout 5 bash -c 'until "$1" -c "import urllib.request; urllib.request.urlopen(\"http://127.0.0.1:5000/v2/\", timeout=1)" >/dev/null 2>&1; do sleep 0.1; done' _ "$py" || {
  echo "registry did not start"
  journalctl -u agos-ctr-reg --no-pager -n 20 || true
  exit 1
}

# Build v1, v2, and v1-nonroot (USER 999) in a scratch Podman store and push to 127.0.0.1:5000.
build_store=$(mktemp -d /run/agos-ctr-build.XXXXXX)
build_run=$(mktemp -d /run/agos-ctr-buildrun.XXXXXX)
build_tmp=$(mktemp -d /run/agos-ctr-buildtmp.XXXXXX)
stage=$(mktemp -d /run/agos-ctr-stage.XXXXXX)
trap 'rm -rf "$build_store" "$build_run" "$build_tmp" "$stage"' EXIT

mkdir -p "$stage/bin" "$stage/app" "$stage/data" "$stage/cfg" "$stage/quoted" "$stage/run/secrets"
cp -a "$shell_root/bin/." "$stage/bin/"
cp /run/agos-ctr-app.py "$stage/app/server.py"
chmod 755 "$stage/app/server.py"

for ver in v1 v2; do
  # Give the slow registry a real layer that the local import below cannot supply.
  head -c 1048576 /dev/urandom >"$stage/app/layer"
  tar -C "$stage" -c bin app data cfg quoted run |
    podman --root "$build_store" --runroot "$build_run" --tmpdir "$build_tmp" import \
      --change "ENV APP_VERSION=$ver" \
      --change "ENTRYPOINT [\"$py\", \"/app/server.py\"]" \
      - "127.0.0.1:5000/test/app:$ver" >/dev/null
  podman --root "$build_store" --runroot "$build_run" --tmpdir "$build_tmp" push --digestfile "/run/agos-ctr-$ver.digest" "127.0.0.1:5000/test/app:$ver" </dev/null >/dev/null
done

tar -C "$stage" -c bin app data cfg quoted run |
  podman --root "$build_store" --runroot "$build_run" --tmpdir "$build_tmp" import \
    --change "USER 999" \
    --change "VOLUME /scratch" \
    --change "ENV APP_VERSION=v1-nr" \
    --change "ENTRYPOINT [\"$py\", \"/app/server.py\"]" \
    - "127.0.0.1:5000/test/app:v1-nr" >/dev/null
podman --root "$build_store" --runroot "$build_run" --tmpdir "$build_tmp" push --digestfile /run/agos-ctr-nonroot.digest "127.0.0.1:5000/test/app:v1-nr" </dev/null >/dev/null

# Import a local-only image directly into /var/lib/agos/containers (never pushed to any registry).
mkdir -p /var/lib/agos/containers /run/agos-containers/libpod
local_id=$(tar -C "$stage" -c bin app data cfg quoted run |
  podman --root /var/lib/agos/containers --runroot /run/agos-containers --tmpdir /run/agos-containers/libpod import \
    --change "ENV APP_VERSION=local" \
    --change "ENTRYPOINT [\"$py\", \"/app/server.py\"]" \
    - agos-local-only:1)
local_id=${local_id#sha256:}
[[ $local_id =~ ^[0-9a-f]{64}$ ]] || { echo "invalid local image id: '$local_id'"; exit 1; }
printf '%s' "$local_id" >/run/agos-ctr-local.id

[[ $(</run/agos-ctr-v1.digest) == sha256:* && $(</run/agos-ctr-v2.digest) == sha256:* && $(</run/agos-ctr-nonroot.digest) == sha256:* ]] || {
  echo "missing pushed digests"; exit 1;
}
[[ $(</run/agos-ctr-v1.digest) != "$(</run/agos-ctr-v2.digest)" ]] || { echo "v1 and v2 digests must differ"; exit 1; }
echo agos-ctr-reg-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ctr-reg-ok <<<"$out"
}

ctr_http_get() { # NS(host|ctrns) HOST PORT PATH
  local ns=$1 host=$2 port=$3 path=$4
  remote_bash <<EOF
$CTR_PY
if [[ $ns == host ]]; then
  "\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=2).read().decode(), end='')" "http://$host:$port$path"
else
  ip netns exec "$ns" "\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=2).read().decode(), end='')" "http://$host:$port$path"
fi
EOF
}

ctr_http_expect_closed() { # NS HOST PORT PATH
  local ns=$1 host=$2 port=$3 path=$4
  remote_bash <<EOF
$CTR_PY
set +e
if [[ $ns == host ]]; then
  out=\$("\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=1).read().decode())" "http://$host:$port$path" 2>&1)
  rc=\$?
else
  out=\$(ip netns exec "$ns" "\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=1).read().decode())" "http://$host:$port$path" 2>&1)
  rc=\$?
fi
set -e
if ((rc == 0)); then
  echo "FAIL: port $host:$port$path answered from $ns when expected closed: \$out"
  exit 1
fi
if [[ \$out != *timed\ out* && \$out != *TimeoutError* && \$out != *Connection\ refused* && \$out != *ConnectionRefusedError* ]]; then
  echo "FAIL: probe failed with unexpected error instead of drop/refuse: rc=\$rc out=\$out"
  exit 1
fi
echo closed-ok
EOF
}

ctr_check_info() { # NS HOST PORT WANT_VERSION WANT_SALT [WANT_SEED] [WANT_QUOTED]
  local ns=$1 host=$2 port=$3 want_ver=$4 want_salt=$5 want_seed=${6:-} want_quoted=${7:-} out
  out=$(remote_bash 2>&1 <<EOF
$CTR_PY
deadline=\$((SECONDS + 10))
body=
while true; do
  if [[ $ns == host ]]; then
    if body=\$("\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=2).read().decode(), end='')" "http://$host:$port/info" 2>/tmp/ctr-info.err); then
      break
    fi
  else
    if body=\$(ip netns exec "$ns" "\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=2).read().decode(), end='')" "http://$host:$port/info" 2>/tmp/ctr-info.err); then
      break
    fi
  fi
  ((SECONDS < deadline)) || { echo "FAIL: http://$host:$port/info did not answer within 10 s:"; cat /tmp/ctr-info.err; exit 1; }
  sleep 0.2
done
"\$py" - "$want_ver" "$want_salt" "$want_seed" "$want_quoted" "\$body" <<'PY'
import json, sys
want_ver, want_salt, want_seed, want_quoted, raw = sys.argv[1:6]
body = json.loads(raw)
assert body.get("version") == want_ver, f"version got {body.get('version')!r}, want {want_ver!r}"
assert body.get("salt") == want_salt, f"salt got {body.get('salt')!r}, want {want_salt!r}"
assert body.get("computed") == 42, f"computed got {body.get('computed')!r}, want 42"
assert isinstance(body.get("pid"), int) and body["pid"] > 0, f"bad pid {body.get('pid')!r}"
if want_seed:
    assert body.get("cfg_seed") == want_seed, f"cfg_seed got {body.get('cfg_seed')!r}, want {want_seed!r}"
if want_quoted:
    assert body.get("quoted_marker") == want_quoted, f"quoted_marker got {body.get('quoted_marker')!r}, want {want_quoted!r}"
    assert body["argv"][5:] == ["a b", "\$HOME", ";", "*", "", "100%"], "container command arguments changed"
print("info-ok")
PY
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx info-ok <<<"$out"
}

ctr_check_env() { # HOST PORT WANT_NOTE WANT_PATH
  local host=$1 port=$2 want_note=$3 want_path=$4 out
  out=$(remote_bash 2>&1 <<EOF
$CTR_PY
raw=\$("\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=2).read().decode(), end='')" "http://$host:$port/env")
"\$py" - "\$raw" <<'PY'
import json, sys
env = json.loads(sys.argv[1])
want_note = ${want_note@Q}
want_path = ${want_path@Q}
assert env.get("APP_NOTE") == want_note, f"APP_NOTE got {env.get('APP_NOTE')!r}, want {want_note!r}"
path_parts = env.get("PATH", "").split(":")
assert want_path in path_parts, f"PATH {env.get('PATH')!r} missing {want_path!r}"
print("env-ok")
PY
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx env-ok <<<"$out"
}

ctr_check_folders() { # HOST PORT
  local host=$1 port=$2 out
  out=$(remote_bash 2>&1 <<EOF
$CTR_PY
marker="host-\$(date +%s%N)"
printf '%s\n' "\$marker" >"$CTR_DATA_DIR/from-host"
got=\$("\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=2).read().decode().strip())" "http://$host:$port/read/from-host")
[[ \$got == "\$marker" ]] || { echo "FAIL: container read '\$got' from /data/from-host, want '\$marker'"; exit 1; }

wrote=\$("\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=2).read().decode().strip())" "http://$host:$port/write/from-ctr")
[[ \$wrote == wrote ]] || { echo "FAIL: container /write/from-ctr returned '\$wrote'"; exit 1; }
[[ -s "$CTR_DATA_DIR/from-ctr" ]] || { echo "FAIL: $CTR_DATA_DIR/from-ctr missing on host"; exit 1; }

ro=\$("\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=2).read().decode().strip())" "http://$host:$port/try-ro")
[[ \$ro == RO:30 ]] || { echo "FAIL: read-only /cfg write returned '\$ro' (want RO:30 / EROFS)"; exit 1; }
if [[ -e "$CTR_CFG_DIR/should-fail" ]]; then
  echo "FAIL: container wrote into read-only $CTR_CFG_DIR"
  exit 1
fi
echo folders-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx folders-ok <<<"$out"
}

ctr_check_memory_slice() { # SERVICE HOST PORT
  local svc=$1 host=$2 port=$3 out
  out=$(remote_bash 2>&1 <<EOF
$CTR_PY
cid=\$(podman --root "$CTR_ROOT_STORE" inspect -f '{{.State.Pid}}' "$svc" </dev/null)
[[ -n \$cid && \$cid -gt 0 ]] || { echo "FAIL: container $svc PID='\$cid'"; exit 1; }
cg=\$(<"/proc/\$cid/cgroup")
[[ \$cg == *"/agos.slice/"* ]] || { echo "FAIL: container $svc pid \$cid cgroup is '\$cg' (want /agos.slice/)"; exit 1; }
if [[ \$cg == *"/machine.slice/"* ]]; then
  echo "FAIL: container $svc pid \$cid is in machine.slice: '\$cg'"
  exit 1
fi
before_agos=\$(systemctl show -P MemoryCurrent agos.slice)
before_mach=\$(systemctl show -P MemoryCurrent machine.slice)
[[ \$before_agos =~ ^[0-9]+$ ]] || { echo "FAIL: agos.slice MemoryCurrent='\$before_agos'"; exit 1; }
[[ \$before_mach =~ ^[0-9]+$ ]] || before_mach=0
"\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=5).read().decode().strip())" "http://$host:$port/alloc/32" >/dev/null
after_agos=\$(systemctl show -P MemoryCurrent agos.slice)
after_mach=\$(systemctl show -P MemoryCurrent machine.slice)
[[ \$after_mach =~ ^[0-9]+$ ]] || after_mach=0
"\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=5).read().decode().strip())" "http://$host:$port/free" >/dev/null || true
delta_agos=\$((after_agos - before_agos))
delta_mach=\$((after_mach - before_mach))
echo "--    memory delta: agos.slice=\$delta_agos B machine.slice=\$delta_mach B"
((delta_agos >= 20 * 1024 * 1024)) || { echo "FAIL: agos.slice grew by only \$delta_agos B after 32 MB alloc"; exit 1; }
((delta_mach < 20 * 1024 * 1024)) || { echo "FAIL: machine.slice grew by \$delta_mach B after 32 MB alloc"; exit 1; }
echo mem-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx mem-ok <<<"$out"
}

ctr_check_sigkill_recovery() { # SERVICE HOST PORT WANT_VERSION
  local svc=$1 host=$2 port=$3 want_ver=$4 out
  out=$(remote_bash 2>&1 <<EOF
$CTR_PY
get_field() {
  "\$py" -c "import json, sys, urllib.request; print(json.loads(urllib.request.urlopen(sys.argv[1], timeout=1).read())[sys.argv[2]])" "http://$host:$port/info" "\$1"
}
wait_http() {
  local deadline=\$((SECONDS + 10))
  while ((SECONDS < deadline)); do
    if get_field version >/dev/null 2>&1; then return 0; fi
    sleep 0.2
  done
  return 1
}
wait_new_main_pid() {
  local old=\$1 deadline=\$((SECONDS + 15)) p
  while ((SECONDS < deadline)); do
    p=\$(systemctl show -P MainPID "$svc.service" 2>/dev/null || echo 0)
    if [[ \$p =~ ^[0-9]+$ && \$p -gt 0 && \$p != "\$old" ]] && [[ \$(systemctl is-active "$svc.service" 2>/dev/null || true) == active ]]; then
      echo "\$p"
      return 0
    fi
    sleep 0.2
  done
  return 1
}
# The wait before a restart grows with each failure, to more than wait_http allows. Start at the first one.
systemctl reset-failed "$svc.service"
# 1. SIGKILL conmon (systemd MainPID with --sdnotify=conmon).
conmon1=\$(systemctl show -P MainPID "$svc.service")
[[ \$conmon1 =~ ^[0-9]+$ && \$conmon1 -gt 0 ]] || { echo "FAIL: $svc.service MainPID='\$conmon1'"; exit 1; }
state_conmon=\$(podman --root "$CTR_ROOT_STORE" inspect -f '{{.State.ConmonPid}}' "$svc" </dev/null 2>/dev/null || echo 0)
[[ \$conmon1 == "\$state_conmon" ]] || { echo "FAIL: MainPID (\$conmon1) != State.ConmonPid (\$state_conmon)"; exit 1; }
kill -9 "\$conmon1"
conmon2=\$(wait_new_main_pid "\$conmon1") || {
  echo "FAIL: $svc.service did not restart after SIGKILL conmon (pid=\$conmon1)"
  journalctl -u "$svc.service" -n 20 --no-pager || true
  exit 1
}
wait_http || { echo "FAIL: $svc did not answer after SIGKILL conmon"; journalctl -u "$svc.service" -n 20 --no-pager || true; exit 1; }
got_ver=\$(get_field version)
[[ \$got_ver == "$want_ver" ]] || { echo "FAIL: wrong version '\$got_ver' after SIGKILL conmon (want '$want_ver')"; exit 1; }

# 2. SIGKILL the container's program (.State.Pid).
app_pid=\$(podman --root "$CTR_ROOT_STORE" inspect -f '{{.State.Pid}}' "$svc" </dev/null 2>/dev/null || echo 0)
[[ \$app_pid =~ ^[0-9]+$ && \$app_pid -gt 0 && \$app_pid != "\$conmon2" ]] || {
  echo "FAIL: bad app PID '\$app_pid' (conmon=\$conmon2)"
  exit 1
}
kill -9 "\$app_pid"
conmon3=\$(wait_new_main_pid "\$conmon2") || {
  echo "FAIL: $svc.service did not restart after SIGKILL app (pid=\$app_pid conmon=\$conmon2)"
  journalctl -u "$svc.service" -n 20 --no-pager || true
  exit 1
}
wait_http || { echo "FAIL: $svc did not answer after SIGKILL app"; journalctl -u "$svc.service" -n 20 --no-pager || true; exit 1; }
got_ver=\$(get_field version)
[[ \$got_ver == "$want_ver" ]] || { echo "FAIL: wrong version '\$got_ver' after SIGKILL app (want '$want_ver')"; exit 1; }
echo "--    sigkill recovery: conmon \$conmon1 -> \$conmon2 -> \$conmon3 (app killed \$app_pid)"
echo sigkill-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx sigkill-ok <<<"$out"
}

ctr_check_secret() { # SERVICE HOST PORT
  local svc=$1 host=$2 port=$3 out
  out=$(remote_bash 2>&1 <<EOF
$CTR_PY
canary=\$(</run/agos/keys/demo.key)
[[ -n \$canary ]] || { echo "FAIL: missing demo.key"; exit 1; }
deadline=\$((SECONDS + 10))
got=
while true; do
  if got=\$("\$py" -c "import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=2).read().decode(), end='')" "http://$host:$port/secret/demo.key" 2>/tmp/ctr-secret.err); then
    break
  fi
  ((SECONDS < deadline)) || { echo "FAIL: http://$host:$port/secret/demo.key did not answer:"; cat /tmp/ctr-secret.err; exit 1; }
  sleep 0.2
done
[[ \$got == "\$canary" ]] || { echo "FAIL: container secret mismatch"; exit 1; }
uid=\$("\$py" -c "import json, sys, urllib.request; print(json.loads(urllib.request.urlopen(sys.argv[1], timeout=2).read())['uid'])" "http://$host:$port/info")
[[ \$uid == 999 ]] || { echo "FAIL: secret container uid got '\$uid', want 999"; exit 1; }
mode=\$(stat -c '%U:%G:%a' "/run/$svc")
[[ \$mode == root:root:700 ]] || { echo "FAIL: /run/$svc mode got '\$mode', want root:root:700"; exit 1; }
if runuser -u agent -- cat "/run/$svc/demo.key" >/dev/null 2>&1 || runuser -u agent -- cat "/run/$svc/secrets/demo.key" >/dev/null 2>&1; then
  echo "FAIL: agent could read secret under /run/$svc"
  exit 1
fi
unit=\$(<"/run/current-system/units/$svc.service")
info=\$(podman --root "$CTR_ROOT_STORE" inspect "$svc" </dev/null)
log=\$(journalctl -b -u "$svc.service" --no-pager)
if [[ \$unit == *"\$canary"* || \$info == *"\$canary"* || \$log == *"\$canary"* ]]; then
  echo "FAIL: key found in the unit, podman inspect or service journal"
  exit 1
fi
if ! jq -e 'any(.[0].Mounts[]; .Destination == "/run/secrets" and .RW == false)' <<<"\$info"; then
  echo "FAIL: missing read-only /run/secrets mount"
  exit 1
fi
echo secret-ok
EOF
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx secret-ok <<<"$out"
}

ctr_clear_reg_log() {
  remote_bash <<'EOF'
: >/run/agos-ctr-reg.log
: >/run/agos-ctr-silent.log
EOF
}

ctr_assert_reg_empty() {
  local log
  log=$(remote_bash <<'EOF'
cat /run/agos-ctr-reg.log
EOF
)
  if [[ -n $log ]]; then
    echo "FAIL: registry was queried when image should already exist:"
    echo "$log"
    return 1
  fi
}

ctr_main_pid() { # SERVICE
  in_vm systemctl show -P MainPID "$1.service"
}

ctr_read_file() { # v1|v2|nonroot|local
  if [[ $1 == local ]]; then
    in_vm sudo cat /run/agos-ctr-local.id
  else
    in_vm "sudo cat /run/agos-ctr-$1.digest"
  fi
}

prepare_containers() {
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
}
