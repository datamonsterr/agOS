# shellcheck shell=bash disable=SC2034,SC2154
# Certificates trusted everywhere, inside and outside a box (U16).
builds=(dev-openssl)
# shellcheck source=dev/tests/everywhere.bash
. dev/tests/everywhere.bash

# Generate a self-signed CA cert and key on the host using built dev-openssl,
# copy them to /tmp/ew-tls on the VM, and start an HTTPS server that returns
# "TLS_OK_42" for /ok and serves a valid minimal dumb-HTTP git repo at /repo.git.
tls_server_start() {
  local openssl_bin=${built[0]}/bin/openssl
  local certs=$state/tls
  rm -rf "$certs"
  mkdir -p "$certs"
  cat >"$certs/ext.cnf" <<'CNF'
[req]
distinguished_name=dn
[dn]
[v3_req]
basicConstraints=critical,CA:TRUE
keyUsage=critical,keyCertSign,cRLSign,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
subjectAltName=IP:127.0.0.1,DNS:localhost,DNS:host.containers.internal,DNS:ew-tls.test
CNF
  "$openssl_bin" req -x509 -newkey rsa:2048 -nodes -days 1 \
    -subj "/CN=ew-tls.test" \
    -keyout "$certs/ca.key" \
    -out "$certs/ca.crt" \
    -extensions v3_req -config "$certs/ext.cnf" \
    >/dev/null 2>&1 || return 1

  tar -C "$certs" -c ca.crt ca.key | in_vm 'rm -rf /tmp/ew-tls && mkdir -p /tmp/ew-tls && tar -C /tmp/ew-tls -xm' || return 1
  rm -rf "$certs"

  in_vm 'bash -se' <<'SH'
set -euo pipefail
mkdir -p /tmp/ew-tls/repo.git/info /tmp/ew-tls/www
printf 'TLS_OK_%d\n' "$((6 * 7))" >/tmp/ew-tls/www/ok

git init --bare -q /tmp/ew-tls/repo.git
git -C /tmp/ew-tls/repo.git config http.receivepack false
git -C /tmp/ew-tls/repo.git update-server-info

cat >/tmp/ew-tls/server.py <<'PY'
import http.server, os, ssl, sys

os.chdir("/tmp/ew-tls")
class H(http.server.SimpleHTTPRequestHandler):
    def translate_path(self, path):
        clean = path.split("?", 1)[0]
        if clean == "/ok":
            return "/tmp/ew-tls/www/ok"
        return super().translate_path(clean)
    def log_message(self, *_):
        pass

srv = http.server.ThreadingHTTPServer(("0.0.0.0", 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("/tmp/ew-tls/ca.crt", "/tmp/ew-tls/ca.key")
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
with open("/tmp/ew-tls/port", "w") as f:
    f.write(str(srv.server_port))
print(f"PORT={srv.server_port}", flush=True)
srv.serve_forever()
PY
systemctl --user stop ew-tls-server.service >/dev/null 2>&1 || true
systemctl --user reset-failed ew-tls-server.service >/dev/null 2>&1 || true
systemd-run --user --quiet --collect --unit=ew-tls-server -p StandardOutput=file:/tmp/ew-tls/server.log -p StandardError=file:/tmp/ew-tls/server.log -- python3 /tmp/ew-tls/server.py
for _ in $(seq 1 50); do
  if [[ -s /tmp/ew-tls/port ]]; then break; fi
  sleep 0.1
done
systemctl --user is-active --quiet ew-tls-server.service || { echo "TLS server is not active"; cat /tmp/ew-tls/server.log 2>/dev/null || true; exit 1; }
[[ -s /tmp/ew-tls/port ]] || { echo "TLS server did not start"; cat /tmp/ew-tls/server.log 2>/dev/null || true; exit 1; }
printf 'TLS_PORT=%s\nTLS_READY\n' "$(cat /tmp/ew-tls/port)"
SH
}

tls_server_stop() {
  in_vm 'systemctl --user stop ew-tls-server.service >/dev/null 2>&1 || true; systemctl --user reset-failed ew-tls-server.service >/dev/null 2>&1 || true; rm -rf /tmp/ew-tls' </dev/null || true
}

# Check all 5 clients (curl, git, python, node, chromium) against the HTTPS test server.
# MODE is "trust" or "refuse"; WHERE is "host" or "box".
tls_check_client() { # MODE WHERE TLS_PORT CLIENT
  local mode=$1 where=$2 tls_port=$3 client=$4 host=127.0.0.1 cmd out rc=0
  [[ $where == host ]] || host=host.containers.internal
  local url="https://$host:$tls_port/ok"
  local git_url="https://$host:$tls_port/repo.git"
  case $client in
    curl) cmd="curl -fsS --max-time 5 $url" ;;
    git) cmd="git ls-remote $git_url" ;;
    python) cmd="python3 -c 'import urllib.request; print(urllib.request.urlopen(\"$url\", timeout=5).read().decode().strip())'" ;;
    node) cmd="node -e 'fetch(\"$url\").then(r=>r.text()).then(t=>console.log(t.trim())).catch(e=>{console.error(e);process.exit(1)})'" ;;
    chromium)
      if [[ $where == host ]]; then
        cmd="chromium --headless --no-sandbox --disable-gpu --dump-dom --timeout=10000 $url"
      else
        cmd="env AGOS_CDP_PORT=0 chromium --headless --disable-gpu --dump-dom --timeout=10000 $url"
      fi
      ;;
  esac
  if [[ $where == box ]]; then
    out=$(in_vm "agos box run --name tlsbox -- $cmd </dev/null" </dev/null 2>&1) || rc=$?
  else
    out=$(in_vm "$cmd" </dev/null 2>&1) || rc=$?
  fi
  if [[ $mode == trust ]]; then
    if ((rc != 0)); then
      echo "FAIL($where/$client): expected trust, got exit $rc:"
      printf '%s\n' "$out"
      return 1
    fi
    if [[ $client == git ]]; then
      return 0
    fi
    if ! grep -q "TLS_OK_42" <<<"$out"; then
      echo "FAIL($where/$client): missing TLS_OK_42:"
      printf '%s\n' "$out"
      return 1
    fi
  else
    if ((rc == 0)); then
      if [[ $client == chromium ]] && ! grep -q "TLS_OK_42" <<<"$out"; then
        return 0
      fi
      echo "FAIL($where/$client): expected certificate refusal, but succeeded:"
      printf '%s\n' "$out"
      return 1
    fi
    if ! grep -qiE 'cert|ssl|tls|unable to verify|self[- ]signed|trust|authority|ERR_CERT|unknown issuer' <<<"$out"; then
      echo "FAIL($where/$client): failed without TLS error (exit $rc):"
      printf '%s\n' "$out"
      return 1
    fi
  fi
}

tls_check_all() { # MODE TLS_PORT
  local mode=$1 tls_port=$2 where client
  ew_rm_box tlsbox || return 1
  for where in host box; do
    for client in curl git python node chromium; do
      tls_check_client "$mode" "$where" "$tls_port" "$client" || return 1
    done
  done
}

u16_certificates_everywhere() {
  local start_out tls_port ca_pem cert_blood damaged_pem before
  start_out=$(tls_server_start) || { printf '%s\n' "$start_out"; return 1; }
  if ! grep -Fxq "TLS_READY" <<<"$start_out"; then
    echo "TLS server failed to report TLS_READY:"
    printf '%s\n' "$start_out"
    return 1
  fi
  tls_port=$(sed -n 's/^TLS_PORT=//p' <<<"$start_out")
  [[ $tls_port =~ ^[0-9]+$ ]] || { echo "invalid TLS port '$tls_port'"; printf '%s\n' "$start_out"; return 1; }
  trap 'tls_server_stop; ew_rm_box tlsbox; trap - RETURN' RETURN

  # Open the server port so the rootless box can reach host.containers.internal:$tls_port.
  config_ew "Part { open_ports: [$tls_port] }" || return

  # Before adding the certificate: every client inside and outside a box refuses the server.
  tls_check_all refuse "$tls_port" || return

  # Add the CA certificate.
  ca_pem=$(in_vm cat /tmp/ew-tls/ca.crt </dev/null) || return
  cert_blood=$(blood_str "$ca_pem")
  config_ew "Part { open_ports: [$tls_port], certificates: [$cert_blood] }" || return

  # Check env vars and chromium policy exist.
  in_vm 'bash -se' <<'SH' || return
set -euo pipefail
test -f /etc/chromium/policies/managed/agos-certificates.json
grep -q CACertificates /etc/chromium/policies/managed/agos-certificates.json
grep -q NODE_EXTRA_CA_CERTS /etc/set-environment
grep -q SSL_CERT_FILE /etc/set-environment
grep -q REQUESTS_CA_BUNDLE /etc/set-environment
echo CERTS_WIRED
SH

  # With the certificate: every client inside and outside a box trusts the server.
  tls_check_all trust "$tls_port" || return

  # A damaged certificate is refused before switching and nothing changes.
  before=$(system) || return
  [[ -n $before ]] || return
  damaged_pem=$(blood_str $'-----BEGIN CERTIFICATE-----\nNOT_VALID_BASE64!!!\n-----END CERTIFICATE-----\n')
  if config_ew "Part { open_ports: [$tls_port], certificates: [$damaged_pem] }" >"$state/refused" 2>&1; then
    echo "damaged certificate should have been refused"
    return 1
  fi
  if grep -q 'so this machine is back on' "$state/refused"; then
    echo "damaged certificate rolled back instead of refusing before switch:"
    cat "$state/refused"
    return 1
  fi
  [[ $(system) == "$before" ]] || { echo "system changed after damaged certificate"; return 1; }

  # After undo: every client inside and outside a new box refuses the server again.
  undo_within 1 || return
  tls_check_all refuse "$tls_port" || return
}

tests() {
  expect U16 "curl, git, Python, Node and Chromium trust the cert in and out of a box, refuse before and after undo, and refuse damaged certs" u16_certificates_everywhere
}
