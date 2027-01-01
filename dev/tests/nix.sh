# shellcheck shell=bash disable=SC2034,SC2154
# Nix settings (U14): relative !include agos.conf, built package from a local cache, key checks,
# silent cache timeouts, nix config show refusals, daemon try-restart without killing a build, and undo.
builds=()

try=$state/try
cache_port=18940
silent_port=18941
cache_dir=/var/tmp/agos-nix-cache
key_dir=/run/agos-nix-pids

system() { in_vm readlink /run/current-system; }

remote_bash() { # [ARGS...] ; script on stdin runs from a temp file so no command can eat it
  local qargs='' arg
  for arg in "$@"; do printf -v qargs '%s %q' "$qargs" "$arg"; done
  in_vm "f=\$(mktemp /tmp/agos-nix-test.XXXXXX); cat >\"\$f\"; r=0; bash -euo pipefail \"\$f\"$qargs </dev/null || r=\$?; rm -f \"\$f\"; exit \"\$r\""
}

write_nix_config() { # PACKAGES_BLOOD PARTS_BLOOD
  local pkgs=$1 parts=$2
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  PKGS=$pkgs PARTS=$parts awk '
    !dp && /packages: / { sub(/packages: .*/, "packages: "); print $0 ENVIRON["PKGS"]; dp=1; next }
    !do_ && /open_ports: / { print $0 ", parts: [" ENVIRON["PARTS"] "]"; do_=1; next }
    { print }
  ' "$try/config/machines.blood" >"$try/config/machines.blood.new"
  mv "$try/config/machines.blood.new" "$try/config/machines.blood"
}

apply_nix() { # PACKAGES_BLOOD PARTS_BLOOD [VM_TIMEOUT_SECS]
  local pkgs=$1 parts=$2 limit=${3:-}
  write_nix_config "$pkgs" "$parts" || return
  if [[ -z $limit ]]; then
    apply "$try"
    return
  fi
  tar -C "$try" -c workspace.blood config schema compose |
    in_vm "rm -rf agos && mkdir agos && tar -C agos -xm && timeout $limit agos apply agos/config </dev/null"
}

setup_local_cache() {
  local out
  out=$(remote_bash "$cache_port" "$silent_port" "$cache_dir" "$key_dir" <<'SH'
cache_port=$1 silent_port=$2 cache_dir=$3 key_dir=$4
sudo rm -rf "$cache_dir" "$key_dir"
sudo mkdir -p "$cache_dir" "$key_dir"
sudo chmod 755 "$cache_dir" "$key_dir"

# Generate signing keys strictly inside the disposable VM.
sudo sh -c "umask 077; nix key generate-secret --key-name good-1 >'$key_dir/good.sec' &&
  nix key generate-secret --key-name wrong-1 >'$key_dir/wrong.sec'"
sudo sh -c "nix key convert-secret-to-public <'$key_dir/good.sec' >'$key_dir/good.pub' &&
  nix key convert-secret-to-public <'$key_dir/wrong.sec' >'$key_dir/wrong.pub'"
sudo chmod 644 "$key_dir/good.pub" "$key_dir/wrong.pub"

bash_pkg=$(readlink -f "$(command -v bash)")
bash_pkg=${bash_pkg%/bin/*}
coreutils_pkg=$(readlink -f "$(command -v mkdir)")
coreutils_pkg=${coreutils_pkg%/bin/*}

build_pkg() { # NAME MARKER_NUM
  local name=$1 n=$2
  nix-build --no-out-link --option substitute false -E "let
    bash = builtins.storePath $bash_pkg;
    coreutils = builtins.storePath $coreutils_pkg;
  in derivation {
    name = \"$name\";
    system = \"x86_64-linux\";
    builder = \"\${bash}/bin/bash\";
    args = [\"-c\" \"export PATH=\${coreutils}/bin; mkdir -p \$out/bin; printf '#!/bin/sh\\\\necho built-%s\\\\n' \$((6 * $n)) >\$out/bin/$name; chmod +x \$out/bin/$name\"];
  }"
}

pkg1=$(build_pkg agos-cache-pkg-1 7)
pkg2=$(build_pkg agos-cache-pkg-2 8)

sudo nix store sign --key-file "$key_dir/good.sec" "$pkg1" "$pkg2"
sudo nix copy --to "file://$cache_dir" "$pkg1" "$pkg2"

# Confirm these are built (non-CA) packages whose .narinfo depends on the signature.
if grep -q '^CA:' "$cache_dir"/*.narinfo; then
  echo "expected built packages without CA: in narinfo" >&2
  exit 1
fi
for narinfo in "$cache_dir"/*.narinfo; do
  grep -q '^Sig: good-1:' "$narinfo"
done

printf '%s\n' "$pkg1" | sudo tee "$key_dir/pkg1" >/dev/null
printf '%s\n' "$pkg2" | sudo tee "$key_dir/pkg2" >/dev/null
sudo chmod 644 "$key_dir/pkg1" "$key_dir/pkg2"

# Delete both via a subshell reading files so sudo's SUDO_COMMAND/environ does not pin them as GC roots.
if ! sudo sh -c 'nix-store --delete $(cat "$1" "$2")' _ "$key_dir/pkg1" "$key_dir/pkg2" >/dev/null; then
  echo "roots:" >&2
  sudo sh -c 'nix-store --query --roots $(cat "$1" "$2")' _ "$key_dir/pkg1" "$key_dir/pkg2" >&2 || true
  echo "referrers:" >&2
  sudo sh -c 'nix-store --query --referrers $(cat "$1" "$2")' _ "$key_dir/pkg1" "$key_dir/pkg2" >&2 || true
  exit 1
fi
for p in "$pkg1" "$pkg2"; do
  if nix-store --check-validity "$p" 2>/dev/null; then
    echo "expected $p to be deleted from local store" >&2
    exit 1
  fi
done

sudo systemctl stop agos-test-cache agos-test-silent 2>/dev/null || true
sudo systemctl reset-failed agos-test-cache agos-test-silent 2>/dev/null || true

# Local HTTP cache server (offline, loopback only).
sudo systemd-run --quiet --unit=agos-test-cache \
  "$(command -v python3)" -I -m http.server "$cache_port" --bind 127.0.0.1 --directory "$cache_dir"

# Silent TCP server: accepts connections, records each hit, and never sends a byte.
: | sudo tee "$key_dir/silent.hits" >/dev/null
sudo chmod 644 "$key_dir/silent.hits"
sudo systemd-run --quiet --unit=agos-test-silent \
  "$(command -v python3)" -I -c "
import socket
hits = '$key_dir/silent.hits'
s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(('127.0.0.1', $silent_port))
s.listen(64)
conns = []
while True:
    c, _ = s.accept()
    with open(hits, 'a') as f:
        f.write('1\n')
    conns.append(c)
    if len(conns) > 128:
        conns.pop(0).close()
"

# Wait for both loopback listeners.
for port in "$cache_port" "$silent_port"; do
  for _ in $(seq 1 50); do
    if bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null; then break; fi
    sleep 0.05
  done
  bash -c "exec 3<>/dev/tcp/127.0.0.1/$port" 2>/dev/null
done
echo agos-nix-setup-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-nix-setup-ok <<<"$out" || { echo "setup script ended early" >&2; return 1; }
}

stop_local_cache() {
  in_vm 'sudo systemctl stop agos-test-cache agos-test-silent 2>/dev/null || true
    sudo systemctl reset-failed agos-test-cache agos-test-silent 2>/dev/null || true' </dev/null || true
}

base_relative_include() {
  local out
  out=$(remote_bash <<'SH'
# The base nix.conf must contain the exact relative optional include line.
if ! grep -Fx '!include agos.conf' /etc/nix/nix.conf; then
  echo "missing '!include agos.conf' in /etc/nix/nix.conf" >&2
  exit 1
fi

err=$(mktemp)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp" "$err"' EXIT

# Base alone, without agos.conf, must work with empty stderr and keep expected defaults.
if test -e /etc/nix/agos.conf; then
  echo "expected no /etc/nix/agos.conf on fresh base" >&2
  exit 1
fi
json=$(HOME=/var/empty XDG_CONFIG_HOME=/var/empty NIX_CONF_DIR=/etc/nix nix config show --json 2>"$err")
if [[ -s $err ]]; then
  cat "$err" >&2
  exit 1
fi
jq -e '.["require-sigs"].value == true and .sandbox.value == true' <<<"$json" >/dev/null
jq -e '.["trusted-users"].value | index("agent") != null' <<<"$json" >/dev/null
jq -e '.["experimental-features"].value | (index("nix-command") != null and index("flakes") != null)' <<<"$json" >/dev/null

# Relative !include must read the candidate dir's agos.conf, not another dir's agos.conf.
mkdir -p "$tmp/old/etc/nix" "$tmp/new/etc/nix" "$tmp/none/etc/nix" "$tmp/empty"
for d in old new none; do
  ln -s /etc/nix/nix.conf "$tmp/$d/etc/nix/nix.conf"
done
printf 'max-jobs = 5\n' >"$tmp/old/etc/nix/agos.conf"
printf 'max-jobs = 7\n' >"$tmp/new/etc/nix/agos.conf"

got_new=$(HOME="$tmp/empty" XDG_CONFIG_HOME="$tmp/empty" NIX_CONF_DIR="$tmp/new/etc/nix" nix config show max-jobs 2>"$err")
if [[ -s $err ]]; then cat "$err" >&2; exit 1; fi
[[ $got_new == "7" ]] || { echo "expected relative include max-jobs=7, got $got_new" >&2; exit 1; }

got_old=$(HOME="$tmp/empty" XDG_CONFIG_HOME="$tmp/empty" NIX_CONF_DIR="$tmp/old/etc/nix" nix config show max-jobs 2>"$err")
if [[ -s $err ]]; then cat "$err" >&2; exit 1; fi
[[ $got_old == "5" ]] || { echo "expected old include max-jobs=5, got $got_old" >&2; exit 1; }

# Without agos.conf in NIX_CONF_DIR, !include is optional and succeeds cleanly.
HOME="$tmp/empty" XDG_CONFIG_HOME="$tmp/empty" NIX_CONF_DIR="$tmp/none/etc/nix" nix config show max-jobs >/dev/null 2>"$err"
if [[ -s $err ]]; then cat "$err" >&2; exit 1; fi
echo agos-nix-include-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-nix-include-ok <<<"$out" || { echo "include check ended early" >&2; return 1; }
}

built_package_from_cache() {
  local pkg1 good_pub out
  pkg1=$(in_vm "cat $key_dir/pkg1" </dev/null) || return
  good_pub=$(in_vm "cat $key_dir/good.pub" </dev/null) || return
  [[ -n $pkg1 && -n $good_pub ]] || { echo "missing cache pkg1 or good.pub" >&2; return 1; }

  # Opposite: without the test cache, realizing the store path fails.
  if in_vm "nix-store --realise '$pkg1'" </dev/null >/dev/null 2>&1; then
    echo "expected $pkg1 to fail without test cache" >&2
    return 1
  fi

  apply_nix "[\"hello\", \"git\", \"$pkg1\"]" \
    "Part { nix: \"max-jobs = 2\\nextra-substituters = http://127.0.0.1:$cache_port\\nextra-trusted-public-keys = $good_pub\\n\" }" || return

  out=$(remote_bash "$pkg1" "$cache_port" "$good_pub" <<'SH'
pkg1=$1 port=$2 good_pub=$3
got=$(agos-cache-pkg-1)
[[ $got == "built-42" ]] || { echo "expected built-42, got $got" >&2; exit 1; }
grep -Fx "max-jobs = 2" /etc/nix/agos.conf
[[ $(nix config show max-jobs) == "2" ]]
nix config show substituters | grep -F "http://127.0.0.1:$port" >/dev/null
nix config show trusted-public-keys | grep -F "$good_pub" >/dev/null
nix-store --check-validity "$pkg1"
echo agos-nix-cache-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-nix-cache-ok <<<"$out" || { echo "cache check ended early" >&2; return 1; }
}

wrong_key_is_refused() {
  local before pkg2 wrong_pub
  before=$(system) || return
  pkg2=$(in_vm "cat $key_dir/pkg2" </dev/null) || return
  wrong_pub=$(in_vm "cat $key_dir/wrong.pub" </dev/null) || return
  [[ -n $pkg2 && -n $wrong_pub ]] || { echo "missing cache pkg2 or wrong.pub" >&2; return 1; }

  if apply_nix "[\"hello\", \"git\", \"$pkg2\"]" \
    "Part { nix: \"max-jobs = 2\\nextra-substituters = http://127.0.0.1:$cache_port\\nextra-trusted-public-keys = $wrong_pub\\n\" }" 30 >"$state/nix-wrong" 2>&1; then
    echo "wrong cache key unexpectedly succeeded" >&2
    return 1
  fi
  cat "$state/nix-wrong"
  [[ $(system) == "$before" ]] || return
  if in_vm "nix-store --check-validity '$pkg2'" </dev/null 2>/dev/null; then
    echo "package signed by untrusted key entered the store" >&2
    return 1
  fi
  if grep -q 'there is no package' "$state/nix-wrong"; then
    echo "wrong key test stopped in compose (store path not accepted)" >&2
    return 1
  fi
  grep -Eq 'could not download|signature|untrusted|not signed|valid' "$state/nix-wrong"
}

garbage_key_is_refused() {
  local before good_pub key
  before=$(system) || return
  good_pub=$(in_vm "cat $key_dir/good.pub" </dev/null) || return
  [[ -n $good_pub ]] || { echo "missing good.pub" >&2; return 1; }
  for key in "garbage" "mine-1:abc"; do
    if apply_nix '["hello", "git"]' \
      "Part { nix: \"extra-trusted-public-keys = $good_pub $key\\n\" }" >"$state/nix-garbage" 2>&1; then
      echo "garbage public key '$key' unexpectedly succeeded" >&2
      return 1
    fi
    cat "$state/nix-garbage"
    grep -Eqi 'public key|base64|44' "$state/nix-garbage" || return
    [[ $(system) == "$before" ]] || return
  done
}

silent_cache_behavior() {
  local before start elapsed baseline limit_ms rc hits_before hits_after
  before=$(system) || return
  in_vm ": | sudo tee '$key_dir/silent.hits' >/dev/null" </dev/null || return

  # Measure usual apply time with no silent cache and nothing to download.
  start=${EPOCHREALTIME/./}
  apply_nix '["hello", "git"]' 'Part { nix: "max-jobs = 1\n" }' 30 || return
  baseline=$(((${EPOCHREALTIME/./} - start) / 1000))

  # Nothing to download: must finish in usual time without touching the silent cache.
  start=${EPOCHREALTIME/./}
  apply_nix '["hello", "git"]' \
    "Part { nix: \"max-jobs = 2\\nextra-substituters = http://127.0.0.1:$silent_port\\n\" }" 30 || return
  elapsed=$(((${EPOCHREALTIME/./} - start) / 1000))
  hits_after=$(in_vm "wc -l <'$key_dir/silent.hits'" </dev/null) || return
  limit_ms=$((baseline + 6000))
  echo "--    silent cache (nothing to download): $elapsed ms (baseline $baseline ms), hits=$hits_after"
  if ((elapsed > limit_ms)); then
    echo "apply with nothing to download waited ${elapsed} ms on silent cache (baseline ${baseline} ms)" >&2
    return 1
  fi
  if ((hits_after != 0)); then
    echo "no-download apply contacted silent cache $hits_after times" >&2
    return 1
  fi

  # With a missing download: must contact the silent cache and fail within 30 s.
  before=$(system) || return
  hits_before=$hits_after
  start=${EPOCHREALTIME/./}
  rc=0
  apply_nix '["hello", "git", "/nix/store/00000000000000000000000000000001-agos-silent-missing"]' \
    "Part { nix: \"extra-substituters = http://127.0.0.1:$silent_port\\n\" }" 40 \
    >"$state/nix-silent" 2>&1 || rc=$?
  elapsed=$(((${EPOCHREALTIME/./} - start) / 1000))
  hits_after=$(in_vm "wc -l <'$key_dir/silent.hits'" </dev/null) || return
  echo "--    silent cache (missing download): exit=$rc after $elapsed ms, hits=$((hits_after - hits_before))"
  cat "$state/nix-silent"
  if ((hits_after <= hits_before)); then
    echo "silent cache was never contacted (missing store-path package support or extra-substituters)" >&2
    return 1
  fi
  if ((rc == 0 || rc == 124)); then
    echo "silent cache download failed with wrong exit=$rc" >&2
    return 1
  fi
  if ((elapsed > 30000)); then
    echo "silent cache download took ${elapsed} ms (limit 30000 ms)" >&2
    return 1
  fi
  grep -q 'could not download' "$state/nix-silent" || { echo "expected 'could not download' error" >&2; return 1; }
  [[ $(system) == "$before" ]]
}

disallowed_nix_settings_refused() {
  local before good_pub
  before=$(system) || return
  good_pub=$(in_vm "cat $key_dir/good.pub" </dev/null) || return
  [[ -n $good_pub ]] || { echo "missing good.pub" >&2; return 1; }

  check_refused() { # LABEL NIX_TEXT MATCH_REGEX
    local label=$1 nix_text=$2 pattern=$3
    if apply_nix '["hello", "git"]' "Part { nix: \"$nix_text\" }" 30 >"$state/nix-refused" 2>&1; then
      echo "$label unexpectedly succeeded" >&2
      return 1
    fi
    echo "--    refused $label"
    if ! grep -Eqi "$pattern" "$state/nix-refused"; then
      cat "$state/nix-refused" >&2
      echo "$label did not mention expected pattern: $pattern" >&2
      return 1
    fi
    [[ $(system) == "$before" ]]
  }

  check_refused "extra-trusted-users" "extra-trusted-users = nobody\\n" 'trusted-users' || return
  check_refused "build-use-sandbox" "build-use-sandbox = false\\n" 'sandbox' || return
  check_refused "trusted-public-keys without base key" "trusted-public-keys = $good_pub\\n" 'trusted-public-keys' || return
  check_refused "substituters without base" "substituters = http://127.0.0.1:$cache_port\\n" 'substituters' || return
  check_refused "experimental-features without base" "experimental-features = nix-command\\n" 'experimental-features' || return
  check_refused "require-sigs false" "require-sigs = false\\n" 'require-sigs' || return
  check_refused "unknown setting warning" "max-jbos = 9\\n" 'max-jbos|unknown setting' || return
  check_refused "include directive" "include /etc/nix/nix.conf\\n" 'include' || return
  check_refused "duplicate setting" "max-jobs = 1\\nmax-jobs = 2\\n" 'max-jobs|twice' || return
}

running_build_survives_change() {
  local old_daemon old_sock new_daemon new_sock out
  apply_nix '["hello", "git"]' 'Part { nix: "max-jobs = 2\n" }' || return
  in_vm 'sudo systemctl start nix-daemon.service' </dev/null || return
  old_daemon=$(in_vm 'systemctl show -P MainPID nix-daemon.service' </dev/null) || return
  old_sock=$(in_vm 'systemctl show -P ActiveEnterTimestampMonotonic nix-daemon.socket' </dev/null) || return
  [[ -n $old_daemon && $old_daemon != 0 ]] || { echo "nix-daemon.service MainPID is empty or 0: '$old_daemon'" >&2; return 1; }
  [[ -n $old_sock && $old_sock != 0 ]] || { echo "nix-daemon.socket ActiveEnterTimestampMonotonic is empty or 0: '$old_sock'" >&2; return 1; }

  # Start a slow build in the background inside the VM.
  remote_bash <<'SH'
rm -f /tmp/agos-slow-build.out /tmp/agos-slow-build.err /tmp/agos-slow-build.pid /tmp/agos-slow-build.rc
bash_pkg=$(readlink -f "$(command -v bash)")
bash_pkg=${bash_pkg%/bin/*}
coreutils_pkg=$(readlink -f "$(command -v sleep)")
coreutils_pkg=${coreutils_pkg%/bin/*}
name="agos-slow-build-$(date +%s%N)"
nohup bash -c "r=0; nix-build --no-out-link --option substitute false -E 'let
  bash = builtins.storePath $bash_pkg;
  coreutils = builtins.storePath $coreutils_pkg;
in derivation {
  name = \"$name\";
  system = \"x86_64-linux\";
  builder = \"\${bash}/bin/bash\";
  args = [\"-c\" \"export PATH=\${coreutils}/bin; sleep 6; printf done-%s\\\\n \$((6 * 7)) >\$out\"];
}' >/tmp/agos-slow-build.out 2>/tmp/agos-slow-build.err || r=\$?; echo \$r >/tmp/agos-slow-build.rc" </dev/null >/dev/null 2>&1 &
echo $! >/tmp/agos-slow-build.pid
# Wait until the sandboxed sleep builder is actually running.
for _ in $(seq 1 50); do
  if pgrep -x sleep >/dev/null 2>&1; then echo agos-slow-started; exit 0; fi
  sleep 0.1
done
cat /tmp/agos-slow-build.err >&2 || true
echo "slow build did not start" >&2
exit 1
SH

  # Change nix.conf while the build runs: must try-restart nix-daemon.service, NOT the socket.
  apply_nix '["hello", "git"]' 'Part { nix: "max-jobs = 3\n" }' || return
  new_daemon=$(in_vm 'systemctl show -P MainPID nix-daemon.service' </dev/null) || return
  new_sock=$(in_vm 'systemctl show -P ActiveEnterTimestampMonotonic nix-daemon.socket' </dev/null) || return
  [[ -n $new_daemon && $new_daemon != 0 && $new_daemon != "$old_daemon" ]] || {
    echo "expected nix-daemon.service PID to change from $old_daemon, got $new_daemon" >&2
    return 1
  }
  [[ $new_sock == "$old_sock" ]] || {
    echo "nix-daemon.socket restarted: $old_sock -> $new_sock" >&2
    return 1
  }

  # Wait for the running build to finish cleanly.
  out=$(remote_bash <<'SH'
pid=$(cat /tmp/agos-slow-build.pid)
for _ in $(seq 1 150); do
  if ! kill -0 "$pid" 2>/dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$pid" 2>/dev/null; then echo "slow build hung" >&2; exit 1; fi
rc=$(cat /tmp/agos-slow-build.rc)
if [[ $rc != 0 ]]; then cat /tmp/agos-slow-build.err >&2; echo "slow build exited $rc" >&2; exit 1; fi
path=$(cat /tmp/agos-slow-build.out)
cat "$path"
rm -f /tmp/agos-slow-build.pid /tmp/agos-slow-build.out /tmp/agos-slow-build.err /tmp/agos-slow-build.rc
SH
  ) || return
  [[ $out == "done-42" ]] || { echo "expected done-42, got $out" >&2; return 1; }

  # Unrelated tools-only change must NOT restart nix-daemon.service.
  apply_nix '["hello", "git", "jq"]' 'Part { nix: "max-jobs = 3\n" }' || return
  [[ $(in_vm 'systemctl show -P MainPID nix-daemon.service' </dev/null) == "$new_daemon" ]]
}

undo_restores_nix_conf() {
  # Undo the tools-only change first, then undo max-jobs = 3 -> max-jobs = 2.
  in_vm agos undo </dev/null || return
  in_vm agos undo </dev/null || return
  remote_bash <<'SH'
grep -Fx "max-jobs = 2" /etc/nix/agos.conf
[[ $(nix config show max-jobs) == "2" ]]
echo agos-nix-undo-ok
SH
}

survives_restart() {
  halt
  up "$(<"$state/vm")" || return
  remote_bash <<'SH'
agos-check
grep -Fx "max-jobs = 2" /etc/nix/agos.conf
[[ $(nix config show max-jobs) == "2" ]]
echo agos-nix-reboot-ok
SH
}

tests() {
  expect - "base nix.conf has relative !include agos.conf and works without agos.conf" base_relative_include
  expect - "local signed HTTP cache and silent TCP server start offline" setup_local_cache
  expect - "a built package from the test cache works and is written to agos.conf" built_package_from_cache
  expect - "a wrong key for a built package is refused and changes nothing" wrong_key_is_refused
  expect - "a garbage public key is refused before the switch" garbage_key_is_refused
  expect - "a silent cache does not slow no-download changes and fails downloads in 30 s" silent_cache_behavior
  expect - "extra-trusted-users, build-use-sandbox, dropped base keys and unknown settings are refused" disallowed_nix_settings_refused
  expect - "a running build survives a nix.conf change and only nix-daemon.service restarts" running_build_survives_change
  expect - "undo restores the previous nix settings in agos.conf" undo_restores_nix_conf
  expect - "nix settings survive a restart" survives_restart
  stop_local_cache
}
