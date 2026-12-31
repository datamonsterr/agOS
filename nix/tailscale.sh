#!/usr/bin/env bash
set -euo pipefail
# Login URLs and daemon diagnostics must stay out of the journal.
key=/var/lib/tailscale/authkey
refused=/run/tailscale/agos-key-refused
mkdir -p /run/tailscale
tailscaled --state=/var/lib/tailscale/tailscaled.state --socket=/run/tailscale/tailscaled.sock --no-logs-no-support >/dev/null 2>&1 &
daemon=$!
trap 'kill "$daemon" 2>/dev/null || true' EXIT
until tailscale set --operator=agent >/dev/null 2>&1; do
  kill -0 "$daemon"
  sleep 1
done
while [[ -f $key ]]; do
  chmod 600 "$key"
  # Only a rejection by the control server consumes a bad key. A timeout can mean no network.
  if message=$(tailscale up --operator=agent --auth-key="file:$key" --timeout=60s 2>&1); then
    rm "$key"
    rm -f "$refused"
    wait "$daemon"
    exit
  elif [[ ${message,,} =~ backend\ error:.*(invalid\ key|auth\ ?key.*(expired|revoked|invalid|not\ found|does\ not\ exist)) ]]; then
    rm "$key"
    touch "$refused"
    echo "Tailscale refused the key. Sign in from the console." >&2
  else
    kill -0 "$daemon"
    echo "Tailscale could not check the key. Retrying in a minute." >&2
    sleep 60
  fi
  unset message
done
tailscale up --operator=agent >/dev/null 2>&1 &
wait "$daemon"
