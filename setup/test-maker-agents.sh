#!/usr/bin/env bash
# Tests nix/maker-agents.sh offline with synthetic single-binary and tar.gz payloads (simulating claude, agy, copilot).
set -euo pipefail
cd "$(dirname "$0")/.."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export HOME=$work/home STATE_DIRECTORY=$work/state
mkdir -p "$HOME/.local/bin" "$STATE_DIRECTORY" "$work/src" "$work/payloads"

# 1. Single binary (like claude)
printf '#!/bin/sh\necho claude-v1\n' >"$work/payloads/claude"
chmod 755 "$work/payloads/claude"

# 2. tar.gz with renamed binary (like agy -> antigravity)
printf '#!/bin/sh\necho agy-v1\n' >"$work/src/antigravity"
chmod 755 "$work/src/antigravity"
tar -czf "$work/payloads/agy.tar.gz" -C "$work/src" antigravity

# 3. tar.gz with same-name binary (like copilot)
printf '#!/bin/sh\necho copilot-v1\n' >"$work/src/copilot"
chmod 755 "$work/src/copilot"
tar -czf "$work/payloads/copilot.tar.gz" -C "$work/src" copilot

sri() {
  python3 -c 'import base64, hashlib, sys; print("sha256-" + base64.b64encode(hashlib.sha256(open(sys.argv[1], "rb").read()).digest()).decode())' "$1"
}
nar_exec_sri() {
  python3 -c '
import base64, hashlib, struct, sys
body = open(sys.argv[1], "rb").read()
def ns(b): return struct.pack("<Q", len(b)) + b + b"\0" * ((-len(b)) & 7)
h = hashlib.sha256()
for t in (b"nix-archive-1", b"(", b"type", b"regular", b"executable", b"", b"contents"): h.update(ns(t))
h.update(struct.pack("<Q", len(body)) + body + b"\0" * ((-len(body)) & 7) + ns(b")"))
print("sha256-" + base64.b64encode(h.digest()).decode())
' "$1"
}

cat >"$work/downloads.json" <<JSON
{
  "claude-code": {
    "version": "1.0.0",
    "url": "https://example.invalid/claude",
    "hash": "$(nar_exec_sri "$work/payloads/claude")",
    "program": "claude"
  },
  "agy": {
    "version": "1.6.7",
    "url": "https://example.invalid/agy.tar.gz",
    "hash": "$(sri "$work/payloads/agy.tar.gz")",
    "program": "agy",
    "archive": "tar.gz",
    "bin": "antigravity"
  },
  "github-copilot-cli": {
    "version": "1.0.129",
    "url": "https://example.invalid/copilot.tar.gz",
    "hash": "$(sri "$work/payloads/copilot.tar.gz")",
    "program": "copilot",
    "archive": "tar.gz",
    "bin": "copilot"
  }
}
JSON

# Mock curl: supports bad first attempt for claude, partial + resume for agy, normal for copilot.
cat >"$HOME/.local/bin/curl" <<'CURL'
#!/usr/bin/env bash
out="" url=""
while [[ $# -gt 0 ]]; do
  case $1 in
    -o) out=$2; shift 2 ;;
    https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
file=${url##*/}
src=$WORK_PAYLOADS/$file
count_file=$WORK_PAYLOADS/count-$file
count=$(cat "$count_file" 2>/dev/null || echo 0)
count=$((count + 1))
echo "$count" >"$count_file"
if [[ $file == claude && $count == 1 ]]; then
  echo "corrupted bytes" >"$out"
  exit 0
fi
if [[ $file == agy.tar.gz && $count == 1 ]]; then
  size=$(stat -c %s "$src")
  head -c $((size / 2)) "$src" >"$out"
  echo "curl: (18) partial transfer" >&2
  exit 18
fi
have=$(stat -c %s "$out" 2>/dev/null || echo 0)
if ((have > 0)); then
  tail -c "+$((have + 1))" "$src" >>"$out"
else
  cp "$src" "$out"
fi
CURL
chmod 755 "$HOME/.local/bin/curl"

export WORK_PAYLOADS=$work/payloads
export AGOS_DOWNLOADS_JSON=$work/downloads.json

# First pass fails on corrupted claude + partial agy, while copilot succeeds.
if bash nix/maker-agents.sh --once >/dev/null 2>&1; then
  echo "FAIL expected first --once pass to fail on corrupted/partial downloads"
  exit 1
fi
[[ $(cat "$STATE_DIRECTORY/agos-state") == failed:* ]]
[[ ! -e $HOME/.local/bin/claude ]]
[[ ! -e $HOME/.local/bin/agy ]]
[[ $("$HOME/.local/bin/copilot") == copilot-v1 ]]

# Second pass resumes agy and re-fetches claude, reaching ready.
bash nix/maker-agents.sh --once
[[ $(cat "$STATE_DIRECTORY/agos-state") == ready ]]
[[ $("$HOME/.local/bin/claude") == claude-v1 ]]
[[ $("$HOME/.local/bin/agy") == agy-v1 ]]
[[ $("$HOME/.local/bin/copilot") == copilot-v1 ]]

# Third pass is an instant offline no-op (no new curl calls).
before=$(cat "$work/payloads/count-claude" "$work/payloads/count-agy.tar.gz" "$work/payloads/count-copilot.tar.gz")
bash nix/maker-agents.sh --once
after=$(cat "$work/payloads/count-claude" "$work/payloads/count-agy.tar.gz" "$work/payloads/count-copilot.tar.gz")
[[ $before == "$after" ]]
echo "ok   maker-agents downloads, verifies, resumes, and stays idempotent"

# Version upgrade replaces symlink and cleans up old version directory.
printf '#!/bin/sh\necho claude-v2\n' >"$work/payloads/claude-v2"
chmod 755 "$work/payloads/claude-v2"
jq --arg h "$(sri "$work/payloads/claude-v2")" \
  '."claude-code".version = "2.0.0" | ."claude-code".url = "https://example.invalid/claude-v2" | ."claude-code".hash = $h' \
  "$work/downloads.json" >"$work/downloads-v2.json"
AGOS_DOWNLOADS_JSON=$work/downloads-v2.json bash nix/maker-agents.sh --once
[[ $("$HOME/.local/bin/claude") == claude-v2 ]]
[[ ! -d $HOME/.local/share/agos-agents/claude-code-1.0.0 ]]
echo "ok   maker-agents upgrades version atomically and cleans up old version"

# Unmanaged binary at ~/.local/bin/claude must not be overwritten.
rm -f "$HOME/.local/bin/claude"
printf '#!/bin/sh\necho user-owned\n' >"$HOME/.local/bin/claude"
chmod 755 "$HOME/.local/bin/claude"
if AGOS_DOWNLOADS_JSON=$work/downloads-v2.json bash nix/maker-agents.sh --once >/dev/null 2>&1; then
  echo "FAIL maker-agents overwrote unmanaged binary"
  exit 1
fi
[[ $("$HOME/.local/bin/claude") == user-owned ]]
echo "ok   maker-agents refuses to overwrite unmanaged binaries"
