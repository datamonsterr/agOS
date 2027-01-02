# shellcheck shell=bash disable=SC2034,SC2154
# Nix settings (U14): relative !include agos.conf, built package via cache and untrusted daemon user,
# unsigned local store path, silent cache timeouts, running build surviving try-restart, single restart
# with a nix-daemon drop-in, 10 s restart limit, undo, and reboot.
# shellcheck source=dev/tests/nix.bash
. dev/tests/nix.bash
builds=()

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

built_package_and_daemon_user() {
  local pkg1 pkg2 good_pub out
  pkg1=$(in_vm "cat $key_dir/pkg1" </dev/null) || return
  pkg2=$(in_vm "cat $key_dir/pkg2" </dev/null) || return
  good_pub=$(in_vm "cat $key_dir/good.pub" </dev/null) || return
  [[ -n $pkg1 && -n $pkg2 && -n $good_pub ]] || { echo "missing cache pkg1, pkg2 or good.pub" >&2; return 1; }

  # Opposite: without the test cache, untrusted nobody cannot realise pkg2 through the daemon.
  if in_vm "sudo -u nobody env HOME=/var/empty XDG_CONFIG_HOME=/var/empty nix-store --realise '$pkg2'" </dev/null >/dev/null 2>&1; then
    echo "expected untrusted nobody to fail realising $pkg2 without test cache" >&2
    return 1
  fi

  apply_nix "[\"hello\", \"git\", \"$pkg1\"]" \
    "Part { nix: \"max-jobs = 2\\nextra-substituters = http://127.0.0.1:$cache_port?priority=50\\nextra-trusted-public-keys = $good_pub\\n\" }" || return

  out=$(remote_bash "$pkg1" "$pkg2" "$cache_port" "$good_pub" <<'SH'
pkg1=$1 pkg2=$2 port=$3 good_pub=$4
got=$(agos-cache-pkg-1)
[[ $got == "built-42" ]] || { echo "expected built-42, got $got" >&2; exit 1; }
grep -Fx "max-jobs = 2" /etc/nix/agos.conf
[[ $(nix config show max-jobs) == "2" ]]
nix config show substituters | grep -F "http://127.0.0.1:$port?priority=50" >/dev/null
nix config show trusted-public-keys | grep -F "$good_pub" >/dev/null
nix-store --check-validity "$pkg1"

# Confirm the running nix-daemon itself loaded agos.conf: untrusted nobody fetches pkg2 with no --option.
if nix-store --check-validity "$pkg2" 2>/dev/null; then
  echo "expected $pkg2 to still be absent before nobody fetches it" >&2
  exit 1
fi
sudo -u nobody env HOME=/var/empty XDG_CONFIG_HOME=/var/empty nix-store --realise "$pkg2" >/dev/null
got2=$("$pkg2/bin/agos-cache-pkg-2")
[[ $got2 == "built-48" ]] || { echo "expected built-48, got $got2" >&2; exit 1; }
echo agos-nix-cache-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-nix-cache-ok <<<"$out" || { echo "cache check ended early" >&2; return 1; }
}

unsigned_local_package_works() {
  local pkg_local out
  pkg_local=$(in_vm "cat $key_dir/pkg_local_unsigned" </dev/null) || return
  [[ -n $pkg_local ]] || { echo "missing pkg_local_unsigned" >&2; return 1; }
  apply_nix "[\"hello\", \"git\", \"$pkg_local\"]" 'Part { nix: "max-jobs = 2\n" }' || return
  out=$(remote_bash "$pkg_local" <<'SH'
pkg_local=$1
nix-store --check-validity "$pkg_local"
got=$(agos-local-unsigned)
[[ $got == "built-60" ]] || { echo "expected built-60, got $got" >&2; exit 1; }
echo agos-nix-local-unsigned-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-nix-local-unsigned-ok <<<"$out" || { echo "local unsigned check ended early" >&2; return 1; }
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
    "Part { nix: \"max-jobs = 2\\nextra-substituters = http://127.0.0.1:$silent_port?priority=50\\n\" }" 30 || return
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
    "Part { nix: \"extra-substituters = http://127.0.0.1:$silent_port?priority=50\\n\" }" 40 \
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

offline_nix_settings() {
  # Only the command applying the settings is offline. The SSH connection stays up.
  apply_nix '["hello", "git"]' 'Part { nix: "max-jobs = 5\n" }' 30 'unshare --net' || return
  in_vm 'test "$(nix config show max-jobs)" = 5' </dev/null || return
  refuse_nix "unknown setting offline" '["hello", "git"]' \
    'Part { nix: "max-jbos = 5\n" }' 'max-jbos' '' 'unshare --net'
}

running_build_survives_and_single_restart() {
  local old_daemon old_sock new_daemon new_sock starts_before starts_after out
  apply_nix '["hello", "git"]' 'Part { nix: "max-jobs = 2\n" }' || return
  in_vm 'sudo systemctl start nix-daemon.service' </dev/null || return
  old_daemon=$(in_vm 'systemctl show -P MainPID nix-daemon.service' </dev/null) || return
  old_sock=$(in_vm 'systemctl show -P ActiveEnterTimestampMonotonic nix-daemon.socket' </dev/null) || return
  [[ -n $old_daemon && $old_daemon != 0 ]] || { echo "nix-daemon.service MainPID is empty or 0: '$old_daemon'" >&2; return 1; }
  [[ -n $old_sock && $old_sock != 0 ]] || { echo "nix-daemon.socket ActiveEnterTimestampMonotonic is empty or 0: '$old_sock'" >&2; return 1; }

  # Start a slow build in the background inside the VM with a unique sleep duration.
  out=$(remote_bash <<'SH'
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
  args = [\"-c\" \"export PATH=\${coreutils}/bin; sleep 6.17; echo done-\$((6 * 7)) >\$out\"];
}' >/tmp/agos-slow-build.out 2>/tmp/agos-slow-build.err || r=\$?; echo \$r >/tmp/agos-slow-build.rc" </dev/null >/dev/null 2>&1 &
echo $! >/tmp/agos-slow-build.pid
# Wait until the exact sandboxed `sleep 6.17` process is running (not the outer bash command string).
for _ in $(seq 1 80); do
  if pgrep -fx 'sleep 6[.]17' >/dev/null; then echo agos-slow-started; exit 0; fi
  [[ ! -f /tmp/agos-slow-build.rc ]] || break
  sleep 0.1
done
cat /tmp/agos-slow-build.err >&2 || true
echo "slow build did not start" >&2
exit 1
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-slow-started <<<"$out" || { echo "slow build check ended early" >&2; return 1; }

  # Change nix.conf AND a nix-daemon drop-in in ONE switch: must restart nix-daemon.service ONCE, NOT the socket.
  starts_before=$(in_vm "sudo journalctl -b -u nix-daemon.service -o cat | grep -c '^Started Nix Daemon' || true" </dev/null) || return
  apply_nix '["hello", "git"]' \
    'Part { nix: "max-jobs = 3\n", services: [Service { name: "nix-daemon", run: "", env: [EnvVar { name: "AGOS_NIX_DROPIN", value: "1" }] }] }' || return
  new_daemon=$(in_vm 'systemctl show -P MainPID nix-daemon.service' </dev/null) || return
  new_sock=$(in_vm 'systemctl show -P ActiveEnterTimestampMonotonic nix-daemon.socket' </dev/null) || return
  starts_after=$(in_vm "sudo journalctl -b -u nix-daemon.service -o cat | grep -c '^Started Nix Daemon' || true" </dev/null) || return
  [[ -n $new_daemon && $new_daemon != 0 && $new_daemon != "$old_daemon" ]] || {
    echo "expected nix-daemon.service PID to change from $old_daemon, got $new_daemon" >&2
    return 1
  }
  [[ $new_sock == "$old_sock" ]] || {
    echo "nix-daemon.socket restarted: $old_sock -> $new_sock" >&2
    return 1
  }
  echo "--    nix-daemon starts during combined nix + drop-in switch: $((starts_after - starts_before))"
  if ((starts_after - starts_before != 1)); then
    echo "expected nix-daemon.service to restart exactly once, got $((starts_after - starts_before))" >&2
    return 1
  fi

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
  in_vm 'grep -Fx "max-jobs = 3" /etc/nix/agos.conf' </dev/null || {
    echo "missing 'max-jobs = 3' in /etc/nix/agos.conf after combined switch" >&2
    return 1
  }

  # Unrelated tools-only change must NOT restart nix-daemon.service.
  apply_nix '["hello", "git", "jq"]' \
    'Part { nix: "max-jobs = 3\n", services: [Service { name: "nix-daemon", run: "", env: [EnvVar { name: "AGOS_NIX_DROPIN", value: "1" }] }] }' || return
  [[ $(in_vm 'systemctl show -P MainPID nix-daemon.service' </dev/null) == "$new_daemon" ]]
}

daemon_restart_limit() {
  local before start elapsed rc=0
  before=$(system) || return
  # Force nix-daemon.service start to take 12 s via a temporary runtime drop-in.
  remote_bash <<'SH'
sudo mkdir -p /run/systemd/system/nix-daemon.service.d
sudo tee /run/systemd/system/nix-daemon.service.d/99-agos-slow.conf >/dev/null <<'EOF'
[Service]
ExecStartPre=/bin/sh -c 'sleep 12'
EOF
sudo systemctl daemon-reload
SH
  start=${EPOCHREALTIME/./}
  apply_nix '["hello", "git", "jq"]' 'Part { nix: "max-jobs = 4\n" }' 35 >"$state/nix-limit" 2>&1 || rc=$?
  elapsed=$(((${EPOCHREALTIME/./} - start) / 1000))
  # Always remove the temporary runtime drop-in and restore nix-daemon cleanly.
  remote_bash <<'SH'
sudo rm -f /run/systemd/system/nix-daemon.service.d/99-agos-slow.conf
sudo systemctl daemon-reload
sudo systemctl reset-failed nix-daemon.service 2>/dev/null || true
sudo systemctl restart nix-daemon.service
SH
  echo "--    daemon restart limit test: exit=$rc after $elapsed ms"
  cat "$state/nix-limit"
  if ((rc == 0 || rc == 124)); then
    echo "expected nix-daemon restart to hit 10 s limit and fail cleanly, got exit=$rc" >&2
    return 1
  fi
  if ((elapsed < 10000 || elapsed > 30000)); then
    echo "nix-daemon restart limit took ${elapsed} ms (expected ~10 s per attempt, <= 30 s total)" >&2
    return 1
  fi
  grep -Fq "so this machine is back on $before" "$state/nix-limit" &&
    [[ $(system) == "$before" && $(in_vm cat /run/agos-live </dev/null) == "$before" ]]
}

undo_restores_nix_conf() {
  # Undo the tools-only change first, then undo max-jobs = 3 -> max-jobs = 2.
  undo_within 1 || return
  undo_within 1 || return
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
  expect - "local signed HTTP cache and silent TCP server start offline" setup_local_cache 0
  expect - "a built package from the test cache works for agent and untrusted nobody via daemon" built_package_and_daemon_user
  expect - "an unsigned store path already on the machine is accepted without a signature" unsigned_local_package_works
  expect - "a silent cache does not slow no-download changes and fails downloads in 30 s" silent_cache_behavior
  expect - "offline, a valid Nix change works and an unknown setting is still refused" offline_nix_settings
  expect - "a running build survives a nix.conf change and combined drop-in restarts nix-daemon once" running_build_survives_and_single_restart
  expect - "a hanging nix-daemon restart hits the 10 s limit and rolls back" daemon_restart_limit
  expect - "undo restores the previous nix settings in agos.conf" undo_restores_nix_conf
  expect - "nix settings survive a restart" survives_restart
  expect U14 "nix settings, daemon reload, local cache, unsigned local path, silent cache, and undo work" all_passed
  stop_local_cache
}
