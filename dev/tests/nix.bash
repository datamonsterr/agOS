# shellcheck shell=bash disable=SC2034,SC2154
# Shared helpers for dev/tests/nix.sh and dev/tests/nix-trust.sh (U14).

try=$state/try
cache_port=18940
silent_port=18941
release_port=18942
cache_dir=/var/tmp/agos-nix-cache
release_dir=/var/tmp/agos-nix-release
key_dir=/run/agos-nix-pids

system() { in_vm readlink /run/current-system </dev/null; }

all_passed() { ((failed == 0)); }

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

apply_nix() { # PACKAGES_BLOOD PARTS_BLOOD [VM_TIMEOUT_SECS] [ENV_PREFIX]
  local pkgs=$1 parts=$2 limit=${3:-} env_prefix=${4:-}
  write_nix_config "$pkgs" "$parts" || return
  if [[ -z $limit && -z $env_prefix ]]; then
    apply "$try"
    return
  fi
  local cmd="agos apply agos/config </dev/null"
  if [[ -n $env_prefix ]]; then
    cmd="sudo env $env_prefix agos apply agos/config </dev/null"
  fi
  if [[ -n $limit ]]; then
    cmd="timeout $limit $cmd"
  fi
  tar -C "$try" -c workspace.blood config schema compose |
    in_vm "rm -rf agos && mkdir agos && tar -C agos -xm && $cmd"
}

refuse_nix() { # LABEL PKGS_BLOOD PARTS_BLOOD PATTERN [FORBIDDEN_PATTERN] [ENV_PREFIX]
  local label=$1 pkgs=$2 parts=$3 pattern=$4 forbidden=${5:-} env_prefix=${6:-}
  local before live_before prof_before daemon_before
  before=$(system) || return
  live_before=$(in_vm 'cat /run/agos-live' </dev/null) || return
  prof_before=$(in_vm 'realpath /nix/var/nix/profiles/system' </dev/null) || return
  daemon_before=$(in_vm 'systemctl show -P MainPID nix-daemon.service' </dev/null) || return
  if apply_nix "$pkgs" "$parts" 30 "$env_prefix" >"$state/nix-refused" 2>&1; then
    echo "$label unexpectedly succeeded" >&2
    return 1
  fi
  if grep -q 'so this machine is back on' "$state/nix-refused"; then
    cat "$state/nix-refused" >&2
    echo "$label switched and rolled back instead of refusing before the switch" >&2
    return 1
  fi
  if ! grep -Eqi "$pattern" "$state/nix-refused"; then
    cat "$state/nix-refused" >&2
    echo "$label did not match expected pattern: $pattern" >&2
    return 1
  fi
  if [[ -n $forbidden ]] && grep -Eqi "$forbidden" "$state/nix-refused"; then
    cat "$state/nix-refused" >&2
    echo "$label output unexpectedly contained forbidden text: $forbidden" >&2
    return 1
  fi
  [[ $(system) == "$before" ]] || { echo "$label changed /run/current-system" >&2; return 1; }
  [[ $(in_vm 'cat /run/agos-live' </dev/null) == "$live_before" ]] || { echo "$label changed /run/agos-live" >&2; return 1; }
  [[ $(in_vm 'realpath /nix/var/nix/profiles/system' </dev/null) == "$prof_before" ]] || { echo "$label changed system profile" >&2; return 1; }
  [[ $(in_vm 'systemctl show -P MainPID nix-daemon.service' </dev/null) == "$daemon_before" ]] || { echo "$label restarted nix-daemon.service" >&2; return 1; }
  echo "--    refused $label"
}

setup_local_cache() { # [with_release]
  local with_release=${1:-0} out
  out=$(remote_bash "$cache_port" "$silent_port" "$release_port" "$cache_dir" "$release_dir" "$key_dir" "$with_release" <<'SH'
cache_port=$1 silent_port=$2 release_port=$3 cache_dir=$4 release_dir=$5 key_dir=$6 with_release=$7
sudo rm -rf "$cache_dir" "$release_dir" "$key_dir"
sudo mkdir -p "$cache_dir/unsigned" "$key_dir"
sudo chmod 755 "$cache_dir" "$cache_dir/unsigned" "$key_dir"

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
pkg_unsigned=$(build_pkg agos-cache-pkg-unsigned 9)
pkg_local_unsigned=$(build_pkg agos-local-unsigned 10)

sudo nix store sign --key-file "$key_dir/good.sec" "$pkg1" "$pkg2"
sudo nix copy --to "file://$cache_dir" "$pkg1" "$pkg2"
sudo nix copy --no-check-sigs --to "file://$cache_dir/unsigned" "$pkg_unsigned"

# Confirm built (non-CA) packages have Sig: in the signed cache and no Sig: in the unsigned cache.
if grep -q '^CA:' "$cache_dir"/*.narinfo "$cache_dir"/unsigned/*.narinfo; then
  echo "expected built packages without CA: in narinfo" >&2
  exit 1
fi
for narinfo in "$cache_dir"/*.narinfo; do
  grep -q '^Sig: good-1:' "$narinfo"
done
for narinfo in "$cache_dir"/unsigned/*.narinfo; do
  if grep -q '^Sig:' "$narinfo"; then
    echo "expected unsigned narinfo without Sig:" >&2
    exit 1
  fi
done

printf '%s\n' "$pkg1" | sudo tee "$key_dir/pkg1" >/dev/null
printf '%s\n' "$pkg2" | sudo tee "$key_dir/pkg2" >/dev/null
printf '%s\n' "$pkg_unsigned" | sudo tee "$key_dir/pkg_unsigned" >/dev/null
printf '%s\n' "$pkg_local_unsigned" | sudo tee "$key_dir/pkg_local_unsigned" >/dev/null
sudo chmod 644 "$key_dir/pkg1" "$key_dir/pkg2" "$key_dir/pkg_unsigned" "$key_dir/pkg_local_unsigned"

to_delete=("$key_dir/pkg1" "$key_dir/pkg2" "$key_dir/pkg_unsigned")

if [[ $with_release == 1 ]]; then
  fake_base=$(build_pkg nixos-system-x86_64-linux-99.0.0 11)
  sudo nix store sign --key-file "$key_dir/good.sec" "$fake_base"
  # Put the fake base signed only by the config's added key in BOTH the config cache and the release tarball.
  sudo nix copy --to "file://$cache_dir" "$fake_base"
  sudo mkdir -p "$release_dir/tarball" "$release_dir/http/latest/download" "$release_dir/http/download/v99.0.0"
  sudo nix copy --to "file://$release_dir/tarball" "$fake_base"
  host=$(</proc/sys/kernel/hostname)
  printf '%s -\n' "$fake_base" | sudo tee "$release_dir/tarball/$host" >/dev/null
  sudo tar -C "$release_dir/tarball" -cf - . | zstd -q | sudo tee "$release_dir/http/download/v99.0.0/agos.tar.zst" >/dev/null
  printf '99.0.0\n' | sudo tee "$release_dir/http/latest/download/version.txt" >/dev/null
  printf '%s\n' "$fake_base" | sudo tee "$key_dir/fake_base" >/dev/null
  sudo chmod 644 "$key_dir/fake_base"
  to_delete+=("$key_dir/fake_base")
fi

# Delete via a subshell reading files so sudo's SUDO_COMMAND/environ does not pin paths as GC roots.
if ! sudo sh -c 'nix-store --delete $(cat "$@")' _ "${to_delete[@]}" >/dev/null; then
  echo "roots:" >&2
  sudo sh -c 'nix-store --query --roots $(cat "$@")' _ "${to_delete[@]}" >&2 || true
  echo "referrers:" >&2
  sudo sh -c 'nix-store --query --referrers $(cat "$@")' _ "${to_delete[@]}" >&2 || true
  exit 1
fi
for f in "${to_delete[@]}"; do
  p=$(<"$f")
  if nix-store --check-validity "$p" 2>/dev/null; then
    echo "expected $p to be deleted from local store" >&2
    exit 1
  fi
done
# Keep pkg_local_unsigned present in the local store.
nix-store --check-validity "$pkg_local_unsigned"

sudo systemctl stop agos-test-cache agos-test-silent agos-test-release 2>/dev/null || true
sudo systemctl reset-failed agos-test-cache agos-test-silent agos-test-release 2>/dev/null || true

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

ports=("$cache_port" "$silent_port")
if [[ $with_release == 1 ]]; then
  sudo systemd-run --quiet --unit=agos-test-release \
    "$(command -v python3)" -I -m http.server "$release_port" --bind 127.0.0.1 --directory "$release_dir/http"
  ports+=("$release_port")
fi

# Wait for all loopback listeners.
for port in "${ports[@]}"; do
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
  in_vm 'sudo systemctl stop agos-test-cache agos-test-silent agos-test-release 2>/dev/null || true
    sudo systemctl reset-failed agos-test-cache agos-test-silent agos-test-release 2>/dev/null || true' </dev/null || true
}
