#!/usr/bin/env bash
set -euo pipefail
# Login URLs, daemon diagnostics and auth keys must stay out of the journal.
key_name=${1:-}
raw_flags=${2:-}
legacy_key=/var/lib/tailscale/authkey
refused=/run/tailscale/agos-key-refused
mkdir -p /run/tailscale

up_flags=()
if [[ -n $raw_flags ]]; then
  read -ra up_flags <<<"$raw_flags"
fi

scrub() {
  local msg=$1 secret=${2:-}
  if [[ -n $secret ]]; then
    msg=${msg//"$secret"/[redacted]}
  fi
  printf '%s\n' "$msg" | sed -E 's#https?://[^ ]*(login\.tailscale\.com|/register/)[^ ]*#[login-url-redacted]#g'
}

is_network_error() {
  local lower=${1,,}
  if [[ $lower == *"flag provided but not defined"* || $lower == *"invalid value"* || $lower == *"invalid key"* || $lower == *"auth key"* || $lower == *"authkey"* ]]; then
    return 1
  fi
  [[ $lower =~ (timed\ out|deadline\ exceeded|connection\ refused|network\ is\ unreachable|no\ route\ to\ host|temporary\ failure|dial\ tcp|no\ such\ host|unexpected\ eof) ]]
}

tailscaled --state=/var/lib/tailscale/tailscaled.state --socket=/run/tailscale/tailscaled.sock --no-logs-no-support >/dev/null 2>&1 &
daemon=$!
trap 'kill "$daemon" 2>/dev/null || true' EXIT
until tailscale set --operator=agent >/dev/null 2>&1; do
  kill -0 "$daemon"
  sleep 0.1
done

run_up() {
  local mode=$1 key_path=${2:-} msg='' rc=0 secret=''
  if [[ -n $key_path && -f $key_path ]]; then
    secret=$(<"$key_path")
  fi
  if [[ $mode == cred ]]; then
    # LoadCredential passes the key as $CREDENTIALS_DIRECTORY/<key_name> without failing boot when absent.
    local ts_bin
    ts_bin=$(command -v tailscale)
    msg=$(systemd-run --quiet --collect --pipe --wait -p "LoadCredential=$key_name:$key_path" -- \
      bash -c 'exec "$1" up --operator=agent --auth-key="file:$CREDENTIALS_DIRECTORY/$2" --timeout=60s "${@:3}"' \
      _ "$ts_bin" "$key_name" "${up_flags[@]}" 2>&1) || rc=$?
  elif [[ $mode == legacy ]]; then
    msg=$(tailscale up --operator=agent --auth-key="file:$key_path" --timeout=60s "${up_flags[@]}" 2>&1) || rc=$?
  else
    msg=$(tailscale up --operator=agent --timeout=60s "${up_flags[@]}" 2>&1) || rc=$?
  fi
  if ((rc == 0)); then
    rm -f "$refused"
    return 0
  fi
  msg=$(scrub "$msg" "$secret")
  if is_network_error "$msg"; then
    kill -0 "$daemon"
    echo "Tailscale could not reach the control server. Retrying in a minute." >&2
    return 10
  fi
  if [[ -n $key_path && $mode == legacy ]]; then
    rm -f "$key_path"
    touch "$refused"
  fi
  printf '%s\n' "$msg" >&2
  exit 2
}

if [[ -n $key_name ]]; then
  cred_path=/run/agos/keys/$key_name
  while [[ -f $cred_path ]]; do
    rc=0
    run_up cred "$cred_path" || rc=$?
    ((rc != 0)) || { wait "$daemon"; exit; }
    sleep 60
  done
  rc=0
  run_up plain || rc=$?
  ((rc == 0)) || {
    while ((rc == 10)); do
      sleep 60
      rc=0
      run_up plain || rc=$?
    done
  }
  wait "$daemon"
  exit
fi

while [[ -f $legacy_key ]]; do
  chmod 600 "$legacy_key"
  rc=0
  run_up legacy "$legacy_key" || rc=$?
  if ((rc == 0)); then
    rm -f "$legacy_key"
    wait "$daemon"
    exit
  fi
  sleep 60
done
run_up plain
wait "$daemon"
