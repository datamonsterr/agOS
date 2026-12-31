#!/usr/bin/env bash
set -euo pipefail
# Login URLs and daemon diagnostics must stay out of the journal.
key=/var/lib/tailscale/authkey
mkdir -p /run/tailscale
tailscaled --state=/var/lib/tailscale/tailscaled.state --socket=/run/tailscale/tailscaled.sock --no-logs-no-support >/dev/null 2>&1 &
daemon=$!
trap 'kill "$daemon" 2>/dev/null || true' EXIT
until tailscale set --operator=agent >/dev/null 2>&1; do
  kill -0 "$daemon"
  sleep 1
done
if [[ -f $key ]]; then
  chmod 600 "$key"
  if tailscale up --operator=agent --auth-key="file:$key" --timeout=60s >/dev/null 2>&1; then
    rm "$key"
  else
    echo "Tailscale sign-in failed. Check the network and auth key." >&2
    exit 1
  fi
else
  tailscale up --operator=agent >/dev/null 2>&1 &
fi
wait "$daemon"
