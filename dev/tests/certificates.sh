# shellcheck shell=bash disable=SC2034,SC2154
# Certificates trusted everywhere, inside and outside a box (U16).
builds=(dev-openssl dev-python-requests)
# shellcheck source=dev/tests/everywhere.bash
. dev/tests/everywhere.bash

tls_port=""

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

  remote_bash <<'SH'
mkdir -p /tmp/ew-tls/www
printf 'TLS_OK_%d\n' "$((6 * 7))" >/tmp/ew-tls/www/ok

git init --bare -q /tmp/ew-tls/www/repo.git
git -C /tmp/ew-tls/www/repo.git config http.receivepack false
git -C /tmp/ew-tls/www/repo.git update-server-info

cat >/tmp/ew-tls/server.py <<'PY'
import http.server, os, ssl

os.chdir("/tmp/ew-tls/www")
class H(http.server.SimpleHTTPRequestHandler):
    extensions_map = {**http.server.SimpleHTTPRequestHandler.extensions_map, "": "text/plain"}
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

cert_probe_service() { # TLS_PORT
  local p=$1 py_req=${built[1]}/bin/python3 cmd
  local url="https://127.0.0.1:$p/ok"
  cmd=$(blood_str "sh -c '
out=/var/lib/ew-cert-probe/out
: >\"\$out\"
run_probe() {
  name=\$1
  shift
  if res=\$(\"\$@\" 2>&1); then
    printf \"%s=OK:%s\\n\" \"\$name\" \"\$(printf \"%s\" \"\$res\" | tr \"\\n\" \" \")\" >>\"\$out\"
  else
    printf \"%s=ERR:%s\\n\" \"\$name\" \"\$(printf \"%s\" \"\$res\" | tr \"\\n\" \" \")\" >>\"\$out\"
  fi
}
run_probe curl curl -fsS --max-time 5 \"$url\"
run_probe python python3 -c \"import sys, urllib.request; print(urllib.request.urlopen(sys.argv[1], timeout=5).read().decode().strip())\" \"$url\"
run_probe requests \"$py_req\" -c \"import requests, sys; print(requests.get(sys.argv[1], timeout=5).text.strip())\" \"$url\"
run_probe node node -e \"fetch(process.argv[1]).then(r=>r.text()).then(t=>console.log(t.trim())).catch(e=>{console.error(e);process.exit(1)})\" \"$url\"
echo CERT_PROBE_DONE >>\"\$out\"
'")
  cat <<EOF
Service {
  name: "ew-cert-probe"
  when: .OnDemand
  packages: ["curl", "python3", "nodejs"]
  run: $cmd
}
EOF
}

tls_check_client() { # MODE WHERE CLIENT
  local mode=$1 where=$2 client=$3 host=127.0.0.1 cmd out rc=0 py_req=${built[1]}/bin/python3
  [[ $where == host ]] || host=host.containers.internal
  local url="https://$host:$tls_port/ok"
  local git_url="https://$host:$tls_port/repo.git"
  case $client in
    curl) cmd="curl -fsS --max-time 5 $url" ;;
    sudo-curl) cmd="sudo curl -fsS --max-time 5 $url" ;;
    git) cmd="git ls-remote $git_url" ;;
    python) cmd="python3 -c 'import urllib.request; print(urllib.request.urlopen(\"$url\", timeout=5).read().decode().strip())'" ;;
    requests) cmd="$py_req -c 'import requests; print(requests.get(\"$url\", timeout=5).text.strip())'" ;;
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

tls_check_service() { # MODE
  local mode=$1 out name
  out=$(in_vm 'sudo rm -f /var/lib/ew-cert-probe/out && sudo systemctl start ew-cert-probe.service && for _ in $(seq 1 50); do if sudo grep -Fxq CERT_PROBE_DONE /var/lib/ew-cert-probe/out 2>/dev/null; then break; fi; sleep 0.1; done && sudo cat /var/lib/ew-cert-probe/out' </dev/null 2>&1) || { echo "ew-cert-probe failed: $out"; return 1; }
  if ! grep -Fxq "CERT_PROBE_DONE" <<<"$out"; then
    echo "ew-cert-probe did not finish:"
    printf '%s\n' "$out"
    return 1
  fi
  for name in curl python requests node; do
    if [[ $mode == trust ]]; then
      if ! grep -q "^${name}=OK:.*TLS_OK_42" <<<"$out"; then
        echo "FAIL(service/$name): expected trust:"
        printf '%s\n' "$out"
        return 1
      fi
    else
      if ! grep -qiE "^${name}=ERR:.*(cert|ssl|tls|unable to verify|self[- ]signed|trust|authority|unknown issuer)" <<<"$out"; then
        echo "FAIL(service/$name): expected certificate refusal:"
        printf '%s\n' "$out"
        return 1
      fi
    fi
  done
}

u16_refused_before() {
  local client
  know "${built[1]}" || return
  config_ew "Part { open_ports: [$tls_port], services: [$(cert_probe_service "$tls_port")] }" || return
  ew_rm_box tlsbox || return
  for client in curl sudo-curl git python requests node chromium; do
    tls_check_client refuse host "$client" || return
  done
  tls_check_service refuse || return
  for client in curl git python requests node chromium; do
    tls_check_client refuse box "$client" || return
  done
}

# Chrome and the Chrome of Playwright are not in this VM. Show that each finds its policy.
ew_policies() { # BOX_COMMAND
  local browser
  for browser in chromium opt/chrome opt/chrome_for_testing; do
    in_vm "$1 grep -q CACertificates /etc/$browser/policies/managed/agos-certificates.json </dev/null" </dev/null || {
      echo "no certificate policy for $browser (${1:-outside})"
      return 1
    }
  done
}

u16_trusted_outside() {
  local ca_pem cert_blood client
  ca_pem=$(in_vm cat /tmp/ew-tls/ca.crt </dev/null) || return
  cert_blood=$(blood_str "$ca_pem")
  config_ew "Part { open_ports: [$tls_port], certificates: [$cert_blood], services: [$(cert_probe_service "$tls_port")] }" || return

  ew_policies '' || return

  for client in curl sudo-curl git python requests node chromium; do
    tls_check_client trust host "$client" || return
  done
  tls_check_service trust || return
}

u16_trusted_in_box() {
  local client
  ew_rm_box tlsbox || return
  ew_policies 'agos box run --name tlsbox --' || return
  for client in curl git python requests node chromium; do
    tls_check_client trust box "$client" || return
  done
}

u16_damaged_refused() {
  local before damaged_pem bad_b64_pem key_pem key_blood key_body
  before=$(system) || return
  [[ -n $before ]] || return

  damaged_pem=$(blood_str $'-----BEGIN CERTIFICATE-----\nNOT_VALID_BASE64!!!\n-----END CERTIFICATE-----\n')
  if config_ew "Part { open_ports: [$tls_port], certificates: [$damaged_pem] }" >"$state/refused" 2>&1; then
    echo "damaged PEM should have been refused"
    return 1
  fi
  if ! grep -qi 'certificate' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal for damaged PEM:"
    cat "$state/refused"
    return 1
  fi

  # Valid base64 that is NOT a valid certificate: exercises the openssl crl2pkcs7 check before switching.
  bad_b64_pem=$(printf 'not a real DER X509 certificate payload 0123456789' | base64 -w0)
  bad_b64_pem=$(blood_str $'-----BEGIN CERTIFICATE-----\n'"$bad_b64_pem"$'\n-----END CERTIFICATE-----\n')
  if config_ew "Part { open_ports: [$tls_port], certificates: [$bad_b64_pem] }" >"$state/refused" 2>&1; then
    echo "non-certificate base64 block should have been refused by openssl"
    return 1
  fi
  if ! grep -qiE 'certificate|pkcs7|openssl|unable|invalid|error' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal for non-certificate base64 block:"
    cat "$state/refused"
    return 1
  fi

  # Private key is refused without printing its body.
  key_pem=$(in_vm cat /tmp/ew-tls/ca.key </dev/null) || return
  key_body=$(sed -n '2p' <<<"$key_pem")
  key_blood=$(jq -Rs . <<<"$key_pem") || return
  if config_ew "Part { open_ports: [$tls_port], certificates: [$key_blood] }" >"$state/refused" 2>&1; then
    echo "private key in certificates should have been refused"
    return 1
  fi
  if ! grep -qi 'private key' "$state/refused" || grep -q 'so this machine is back on' "$state/refused"; then
    echo "unexpected refusal for private key"
    return 1
  fi
  if [[ -n $key_body ]] && grep -qFf - "$state/refused" <<<"$key_body"; then
    echo "private key body was leaked in refusal message"
    return 1
  fi

  [[ $(system) == "$before" ]] || { echo "system changed after refused certificates"; return 1; }
}

u16_undo() {
  local client
  undo_within 1 || return
  ew_rm_box tlsbox || return
  for client in curl sudo-curl git python requests node chromium; do
    tls_check_client refuse host "$client" || return
  done
  tls_check_service refuse || return
  for client in curl git python requests node chromium; do
    tls_check_client refuse box "$client" || return
  done
}

u16_expired_accepted() {
  local openssl_bin=${built[0]}/bin/openssl certs=$state/tls-expired expired_pem expired_blood out rc=0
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
subjectAltName=IP:127.0.0.1,DNS:localhost
CNF
  "$openssl_bin" req -x509 -newkey rsa:2048 -nodes \
    -not_before 20200101000000Z -not_after 20200102000000Z \
    -subj "/CN=expired.test" \
    -keyout "$certs/exp.key" \
    -out "$certs/exp.crt" \
    -extensions v3_req -config "$certs/ext.cnf" \
    >/dev/null 2>&1 || return 1

  expired_pem=$(<"$certs/exp.crt")
  expired_blood=$(blood_str "$expired_pem")
  tar -C "$certs" -c exp.crt exp.key | in_vm 'rm -rf /tmp/ew-tls-exp && mkdir -p /tmp/ew-tls-exp && tar -C /tmp/ew-tls-exp -xm' || return 1
  rm -rf "$certs"

  # An out-of-date certificate is accepted by schema, compose, and openssl crl2pkcs7.
  config_ew "Part { open_ports: [$tls_port], certificates: [$expired_blood] }" || return

  # Clients still refuse it with a clear expiry error.
  out=$(remote_bash <<'SH'
cleanup() {
  systemctl --user stop ew-tls-exp.service >/dev/null 2>&1 || true
  systemctl --user reset-failed ew-tls-exp.service >/dev/null 2>&1 || true
  rm -rf /tmp/ew-tls-exp
}
trap cleanup EXIT
cat >/tmp/ew-tls-exp/server.py <<'PY'
import http.server, ssl

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"EXPIRED_OK\n")
    def log_message(self, *_):
        pass

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain("/tmp/ew-tls-exp/exp.crt", "/tmp/ew-tls-exp/exp.key")
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
with open("/tmp/ew-tls-exp/port", "w") as f:
    f.write(str(srv.server_port))
srv.serve_forever()
PY
systemd-run --user --quiet --collect --unit=ew-tls-exp -- python3 /tmp/ew-tls-exp/server.py
for _ in $(seq 1 50); do
  if [[ -s /tmp/ew-tls-exp/port ]]; then break; fi
  sleep 0.1
done
exp_port=$(cat /tmp/ew-tls-exp/port)
if curl_out=$(curl -fsS --max-time 5 "https://127.0.0.1:$exp_port/" 2>&1); then
  echo "UNEXPECTED_TRUST: $curl_out"
  exit 1
fi
printf '%s\n' "$curl_out"
echo CURL_REFUSED
SH
) || rc=$?
  if ((rc != 0)) || grep -q "UNEXPECTED_TRUST" <<<"$out" || ! grep -Fxq "CURL_REFUSED" <<<"$out"; then
    echo "expired certificate check failed (rc=$rc):"
    printf '%s\n' "$out"
    return 1
  fi
  if ! grep -qi 'expired' <<<"$out"; then
    echo "expired certificate failed without expired message:"
    printf '%s\n' "$out"
    return 1
  fi
}

tests() {
  local start_out
  start_out=$(tls_server_start) || { echo "FAIL -     TLS server did not start"; printf '%s\n' "$start_out"; failed=1; return; }
  if ! grep -Fxq "TLS_READY" <<<"$start_out"; then
    echo "FAIL -     TLS server failed to report TLS_READY"
    printf '%s\n' "$start_out"
    failed=1
    return
  fi
  tls_port=$(sed -n 's/^TLS_PORT=//p' <<<"$start_out")
  [[ $tls_port =~ ^[0-9]+$ ]] || { echo "FAIL -     invalid TLS port '$tls_port'"; failed=1; return; }
  trap 'tls_server_stop; ew_rm_box tlsbox; trap - RETURN' RETURN

  ew_id_failed=0
  expect - "refused before" ew_track u16_refused_before
  expect - "trusted outside, with sudo and a service" ew_track u16_trusted_outside
  expect - "trusted in a box" ew_track u16_trusted_in_box
  expect - "damaged is refused" ew_track u16_damaged_refused
  expect - "undo" ew_track u16_undo
  expect - "expired certificate is accepted and refused by clients" ew_track u16_expired_accepted
  expect U16 "curl, sudo curl, git, Python urllib/requests, Node and Chromium trust the cert in and out of a box, refuse before and after undo, and refuse damaged certs" id_ok
}
