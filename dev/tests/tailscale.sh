# shellcheck shell=bash disable=SC2034,SC2154
# Tailscale joining a local Headscale with its embedded relay (derp.urls: []) without internet (U24). dev/vm runs this.
builds=(tailscale headscale)
try=$state/try
ts_key_name=ts-auth
hs_dir=/var/lib/agos-test-headscale
hs_port=18080
hs_url=http://127.0.0.1:$hs_port
ts_joined=0

write_ts_config() { # TAILSCALE_CALL (e.g. tailscale("ts-auth", "..."))
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_services() -> Vec<Service> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, services: my_services()/' "$try/config/machines.blood"
}

config_ts() { write_ts_config "$1" && apply "$try"; }

start_headscale() {
  local hs_bin=${built[1]}/bin/headscale
  in_vm "sudo bash -se -- '$hs_bin' '$hs_dir' '$hs_port'" <<'SH'
set -euo pipefail
hs=$1 dir=$2 port=$3
mkdir -p "$dir" /run/agos-test-headscale
v4_prefix=$(printf '%d.%d.0.0/10' 100 64)
if [[ ! -s $dir/config.yaml ]]; then
  cat >"$dir/config.yaml" <<YAML
server_url: http://127.0.0.1:$port
listen_addr: 127.0.0.1:$port
metrics_listen_addr: 127.0.0.1:19090
grpc_listen_addr: 127.0.0.1:15044
grpc_allow_insecure: false
noise:
  private_key_path: $dir/noise_private.key
prefixes:
  v4: $v4_prefix
  allocation: sequential
derp:
  server:
    enabled: true
    region_id: 999
    region_code: local
    region_name: Local DERP
    stun_listen_addr: 127.0.0.1:13478
    private_key_path: $dir/derp_server_private.key
    ipv4: 127.0.0.1
    automatically_add_embedded_derp_region: true
  urls: []
  paths: []
  auto_update_enabled: false
database:
  type: sqlite
  sqlite:
    path: $dir/db.sqlite
unix_socket: /run/agos-test-headscale/headscale.sock
dns:
  magic_dns: true
  base_domain: tailnet.example
  override_local_dns: false
log:
  format: text
  level: info
YAML
fi
systemctl stop agos-test-headscale 2>/dev/null || true
systemctl reset-failed agos-test-headscale 2>/dev/null || true
systemd-run --quiet --unit=agos-test-headscale --collect -- "$hs" serve -c "$dir/config.yaml"
for _ in $(seq 1 100); do
  if curl -fsS --max-time 1 "http://127.0.0.1:$port/health" >/dev/null 2>&1; then
    echo HEADSCALE_READY
    exit 0
  fi
  sleep 0.1
done
journalctl -u agos-test-headscale --no-pager -n 30 -o cat
exit 1
SH
}

make_preauthkey() {
  local hs_bin=${built[1]}/bin/headscale
  in_vm "sudo bash -se -- '$hs_bin' '$hs_dir'" <<'SH'
set -euo pipefail
hs=$1 dir=$2
if ! "$hs" -c "$dir/config.yaml" users list -o json | jq -e 'any(.[]; .name == "agent")' >/dev/null 2>&1; then
  "$hs" -c "$dir/config.yaml" users create agent >/dev/null
fi
uid=$("$hs" -c "$dir/config.yaml" users list -o json | jq -r '.[] | select(.name == "agent") | .id')
"$hs" -c "$dir/config.yaml" preauthkeys create --user "$uid" --reusable --expiration 1h | tail -n 1
SH
}

put_ts_key() { # VALUE
  printf '%s' "$1" | in_vm "sudo bash -c '
set -euo pipefail
[[ -d /run/agos/keys ]] || { echo \"/run/agos/keys does not exist\"; exit 1; }
tmp=\$(mktemp -p /run agos-ts-key-XXXXXX)
trap \"rm -f \\\$tmp\" EXIT
cat >\"\$tmp\"
chmod 0600 \"\$tmp\"
mv -f \"\$tmp\" \"/run/agos/keys/\$1\"
echo TS_KEY_SET
' _ $(printf '%q' "$ts_key_name")"
}

wait_ts_running() { # [WANT_HOST]
  local ts_bin=${built[0]}/bin/tailscale want_host=${1:-}
  in_vm "sudo bash -se -- '$ts_bin' '$want_host'" <<'SH'
set -euo pipefail
ts=$1 want_host=$2
for _ in $(seq 1 150); do
  if out=$("$ts" status --json 2>/dev/null); then
    state=$(jq -r '.BackendState // empty' <<<"$out")
    ip=$(jq -r '.TailscaleIPs[0] // empty' <<<"$out")
    host=$(jq -r '.Self.HostName // empty' <<<"$out")
    if [[ $state == Running && -n $ip && ( -z $want_host || $host == "$want_host" ) ]]; then
      echo "TS_RUNNING $ip $host"
      exit 0
    fi
  fi
  sleep 0.2
done
echo "tailscale did not reach Running (want_host=$want_host)"
systemctl status tailscale.service --no-pager || true
"$ts" status --json 2>&1 || true
journalctl -u tailscale.service --no-pager -n 30 -o cat || true
exit 1
SH
}

tailscale_joins_alone() {
  local key hs_bin=${built[1]}/bin/headscale ts_bin=${built[0]}/bin/tailscale
  start_headscale || return 1
  key=$(make_preauthkey) || return 1
  [[ -n $key ]] || { echo "empty preauthkey from headscale"; return 1; }
  put_ts_key "$key" || return 1
  in_vm 'sudo rm -f /var/lib/tailscale/authkey' || return 1

  config_ts "tailscale(\"$ts_key_name\", \"--login-server=$hs_url --accept-dns=false --hostname=agos-node-one\")" || return 1
  wait_ts_running agos-node-one || return 1

  printf '%s' "$key" | in_vm "sudo bash -c '
set -euo pipefail
secret=\$(cat)
hs=\$1 dir=\$2 ts=\$3
if [[ -e /var/lib/tailscale/authkey ]]; then
  echo \"unexpected /var/lib/tailscale/authkey file\"
  exit 1
fi
\"\$hs\" -c \"\$dir/config.yaml\" nodes list -o json | jq -e \"any(.[]; .given_name == \\\"agos-node-one\\\" or .name == \\\"agos-node-one\\\")\" >/dev/null || {
  echo \"headscale does not list agos-node-one\"
  \"\$hs\" -c \"\$dir/config.yaml\" nodes list -o json
  exit 1
}
derp=\$(\"\$ts\" debug derp-map)
if grep -qi \"tailscale\\.com\" <<<\"\$derp\"; then
  echo \"derp-map still references public tailscale.com relays\"
  echo \"\$derp\"
  exit 1
fi
if [[ \$(sysctl -n net.ipv4.ip_forward) == 1 ]]; then
  echo \"ip_forward enabled without advertising routes or exit node\"
  exit 1
fi
jlog=\$(mktemp -p /run agos-ts-jlog-XXXXXX)
trap \"rm -f \\\$jlog\" EXIT
journalctl -b -u tailscale.service --no-pager >\"\$jlog\"
if grep -qF -- \"\$secret\" \"\$jlog\"; then echo \"tailscale key leaked in journal\"; exit 1; fi
if grep -rqF -- \"\$secret\" /run/current-system/units /run/current-system/files 2>/dev/null; then
  echo \"tailscale key leaked in system tree\"
  exit 1
fi
echo TS_JOIN_OK
' _ $(printf '%q ' "$hs_bin" "$hs_dir" "$ts_bin") || return 1"
  ts_joined=1
}

tailscale_restart_without_key() {
  ((ts_joined == 1)) || { echo "initial join did not pass"; return 1; }
  in_vm "sudo bash -c 'systemctl stop agos-test-headscale 2>/dev/null || true; rm -f /run/agos/keys/$ts_key_name /var/lib/tailscale/authkey; sync'" || return 1
  halt
  up "$(<"$state/vm")" || return 1
  start_headscale || return 1
  in_vm "sudo test ! -e '/run/agos/keys/$ts_key_name'" || { echo "key unexpectedly present after restart"; return 1; }
  wait_ts_running agos-node-one || return 1
  in_vm '[[ $(systemctl show -P ActiveState tailscale.service) == active ]]' || return 1
}

tailscale_changed_flags() {
  ((ts_joined == 1)) || { echo "initial join did not pass"; return 1; }
  in_vm "sudo rm -f '/run/agos/keys/$ts_key_name'" || return 1
  config_ts "tailscale(\"$ts_key_name\", \"--login-server=$hs_url --accept-dns=false --hostname=agos-node-two --advertise-routes=198.18.42.0/24\")" || return 1
  wait_ts_running agos-node-two || return 1
  in_vm "sudo bash -se -- '${built[0]}/bin/tailscale'" <<'SH'
set -euo pipefail
ts=$1
[[ $(sysctl -n net.ipv4.ip_forward) == 1 ]] || { echo "net.ipv4.ip_forward is not 1"; exit 1; }
[[ $(sysctl -n net.ipv6.conf.all.forwarding) == 1 ]] || { echo "net.ipv6.conf.all.forwarding is not 1"; exit 1; }
prefs=$("$ts" debug prefs)
grep -qF '198.18.42.0/24' <<<"$prefs" || { echo "advertised route 198.18.42.0/24 missing from prefs"; echo "$prefs"; exit 1; }
echo TS_FLAGS_OK
SH
  local flags_rc=$?
  ((flags_rc == 0)) || return 1
  # Switching away drops the old advertised route (requires --reset) and turns forwarding back.
  config_ts "tailscale(\"$ts_key_name\", \"--login-server=$hs_url --accept-dns=false --hostname=agos-node-three\")" || return 1
  wait_ts_running agos-node-three || return 1
  in_vm "sudo bash -se -- '${built[0]}/bin/tailscale'" <<'SH'
set -euo pipefail
prefs=$("$1" debug prefs)
if grep -qF '198.18.42.0/24' <<<"$prefs"; then
  echo "old advertised route stayed after flag change (missing --reset?)"
  exit 1
fi
echo TS_RESET_OK
SH
}

tailscale_wrong_flag() {
  local sentinel="ts-badflag-secret-$((6 * 7 * 13))" status=0
  put_ts_key "$sentinel" || return 1
  config_ts "tailscale(\"$ts_key_name\", \"--login-server=$hs_url --no-such-flag-xyz\")" >"$state/ts-bad" 2>&1 || status=$?
  if ((status == 0)); then
    # If agos-check returned before tailscale up exited, wait for the service itself to fail.
    in_vm 'for _ in $(seq 1 50); do
      st=$(systemctl show -P ActiveState tailscale.service)
      [[ $st == failed ]] && exit 0
      sleep 0.2
    done
    echo "tailscale.service did not fail with a wrong flag (state=$(systemctl show -P ActiveState tailscale.service))"
    journalctl -b -u tailscale.service --no-pager -n 20 -o cat || true
    exit 1' || return 1
  fi
  printf '%s' "$sentinel" | in_vm "sudo bash -c '
set -euo pipefail
secret=\$(cat)
jlog=\$(mktemp -p /run agos-ts-bad-XXXXXX)
trap \"rm -f \\\$jlog\" EXIT
journalctl -b -u tailscale.service --no-pager >\"\$jlog\"
grep -qF no-such-flag-xyz \"\$jlog\" || { echo \"journal did not print the wrong flag message:\"; tail -n 30 \"\$jlog\"; exit 1; }
if grep -qF \"Retrying in a minute\" \"\$jlog\"; then echo \"wrong flag retried instead of ending the service\"; exit 1; fi
if grep -qF -- \"\$secret\" \"\$jlog\"; then echo \"key leaked in journal on wrong flag\"; exit 1; fi
if grep -qE \"https?://[^ ]*(login\\.tailscale\\.com|/register/)\" \"\$jlog\"; then echo \"login URL leaked in journal on wrong flag\"; exit 1; fi
echo TS_BAD_FLAG_OK
'"
}

cleanup_ts() {
  in_vm "sudo bash -se -- '$hs_dir' '$ts_key_name'" <<'SH'
set -euo pipefail
systemctl stop agos-test-headscale 2>/dev/null || true
rm -rf "$1" /run/agos-test-headscale "/run/agos/keys/$2"
SH
}

tests() {
  know "${built[@]}" || return 1
  expect - "tailscale joins Headscale alone using credentials without leaking key" tailscale_joins_alone
  expect U24 "tailscale joins alone and stays joined after a restart without the key" tailscale_restart_without_key
  expect - "tailscale applies changed flags with --reset and enables forwarding sysctls" tailscale_changed_flags
  expect - "tailscale refuses a wrong flag with its message and leaks no key or login link" tailscale_wrong_flag
  cleanup_ts || true
}
