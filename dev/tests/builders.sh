# shellcheck shell=bash disable=SC2034,SC2154
# Remote builders (U15): with max-jobs = 0 a build runs on a second machine (sshd and Nix in a
# network + mount namespace with a store of its own), and fails in 30 s when that machine is silent.
builds=()

try=$state/try
builder_ip=192.0.2.20
host_ip=192.0.2.10
bld_dir=/run/agos-builder

remote_bash() { # [ARGS...] ; script on stdin runs from a temp file so no command can eat it
  local qargs='' arg
  for arg in "$@"; do printf -v qargs '%s %q' "$qargs" "$arg"; done
  in_vm "f=\$(mktemp /tmp/agos-bld-test.XXXXXX); cat >\"\$f\"; r=0; bash -euo pipefail \"\$f\"$qargs </dev/null || r=\$?; rm -f \"\$f\"; exit \"\$r\""
}

write_builder_config() { # PARTS_BLOOD
  local parts=$1
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  PARTS=$parts awk '
    !do_ && /open_ports: / { print $0 ", parts: [" ENVIRON["PARTS"] "]"; do_=1; next }
    { print }
  ' "$try/config/machines.blood" >"$try/config/machines.blood.new"
  mv "$try/config/machines.blood.new" "$try/config/machines.blood"
}

apply_builder() { write_builder_config "$1" && apply "$try"; }

setup_builder_ns() {
  local out
  out=$(remote_bash "$host_ip" "$builder_ip" "$bld_dir" <<'SH'
host_ip=$1 builder_ip=$2 bld_dir=$3

# Clean up any previous run.
sudo systemctl stop agos-test-builder 2>/dev/null || true
sudo systemctl reset-failed agos-test-builder 2>/dev/null || true
sudo ip netns del agos-bld 2>/dev/null || true
sudo ip link del bld-host 2>/dev/null || true
sudo rm -rf "$bld_dir"

sudo mkdir -p "$bld_dir/upper-store" "$bld_dir/work-store" "$bld_dir/db"
sudo chmod 755 "$bld_dir"

# Generate builder host key strictly inside the disposable VM.
sudo ssh-keygen -q -t ed25519 -N "" -f "$bld_dir/host_ed25519"
sudo chmod 644 "$bld_dir/host_ed25519.pub"

# Authorize the VM's own host key as agent on the builder.
sudo cp /etc/ssh/ssh_host_ed25519_key.pub "$bld_dir/authorized_keys"
sudo chmod 600 "$bld_dir/authorized_keys"
sudo chown agent:users "$bld_dir/authorized_keys"

# Log every command invoked by the remote builder client.
sudo tee "$bld_dir/force.sh" >/dev/null <<'EOF'
#!/bin/sh
export PATH=/run/current-system/sw/bin:/run/wrappers/bin
printf '%s\n' "${SSH_ORIGINAL_COMMAND:-}" >>/run/agos-builder/commands.log
exec /bin/sh -c "${SSH_ORIGINAL_COMMAND:-}"
EOF
sudo chmod 755 "$bld_dir/force.sh"
sudo touch "$bld_dir/commands.log" "$bld_dir/sshd.log"
sudo chown agent:users "$bld_dir/commands.log"

sudo tee "$bld_dir/sshd_config" >/dev/null <<EOF
Port 22
ListenAddress $builder_ip
HostKey $bld_dir/host_ed25519
PidFile $bld_dir/sshd.pid
AuthorizedKeysFile $bld_dir/authorized_keys
ForceCommand $bld_dir/force.sh
UsePAM yes
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitUserEnvironment no
PerSourcePenalties no
LogLevel VERBOSE
EOF

# Create isolated network namespace connected by a veth pair.
sudo ip netns add agos-bld
sudo ip link add bld-host type veth peer name bld-peer netns agos-bld
sudo ip addr add "$host_ip/24" dev bld-host
sudo ip link set bld-host up
sudo ip -n agos-bld addr add "$builder_ip/24" dev bld-peer
sudo ip -n agos-bld link set bld-peer up
sudo ip -n agos-bld link set lo up

# Start sshd + an isolated nix-daemon inside a mount namespace with its own Nix store overlay and DB.
sshd_bin=$(command -v sshd)
nix_daemon_bin=$(command -v nix-daemon)
sudo tee "$bld_dir/ns-start.sh" >/dev/null <<NS
set -euo pipefail
export PATH=/run/current-system/sw/bin:/run/wrappers/bin
bld_dir=$bld_dir sshd_bin=$sshd_bin nix_daemon_bin=$nix_daemon_bin
mount -t overlay overlay -o "lowerdir=/nix/store,upperdir=\$bld_dir/upper-store,workdir=\$bld_dir/work-store" /nix/store
cp -a /nix/var/nix/db/. "\$bld_dir/db/"
mount --bind "\$bld_dir/db" /nix/var/nix/db
mount -t tmpfs tmpfs /nix/var/nix/daemon-socket
mkdir -p /nix/var/nix/daemon-socket
"\$nix_daemon_bin" --daemon &
echo \$! >"\$bld_dir/daemon.pid"
for _ in \$(seq 1 50); do
  if [[ -S /nix/var/nix/daemon-socket/socket ]]; then break; fi
  sleep 0.05
done
exec "\$sshd_bin" -D -f "\$bld_dir/sshd_config" -E "\$bld_dir/sshd.log"
NS
sudo chmod 755 "$bld_dir/ns-start.sh"

bash_bin=$(command -v bash)
sudo systemd-run --quiet --unit=agos-test-builder \
  ip netns exec agos-bld unshare -m --propagation private "$bash_bin" "$bld_dir/ns-start.sh"

for _ in $(seq 1 50); do
  if bash -c "exec 3<>/dev/tcp/$builder_ip/22" 2>/dev/null; then break; fi
  sleep 0.05
done
if ! bash -c "exec 3<>/dev/tcp/$builder_ip/22" 2>/dev/null; then
  sudo journalctl -u agos-test-builder --no-pager -n 30 >&2 || true
  sudo cat "$bld_dir/sshd.log" >&2 || true
  exit 1
fi
echo agos-builder-ready
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-builder-ready <<<"$out" || { echo "builder setup ended early" >&2; return 1; }
}

stop_builder_ns() {
  in_vm "sudo systemctl stop agos-test-builder 2>/dev/null || true
    sudo systemctl reset-failed agos-test-builder 2>/dev/null || true
    sudo ip netns del agos-bld 2>/dev/null || true
    sudo ip link del bld-host 2>/dev/null || true" </dev/null || true
}

build_runs_on_second_machine() {
  local host_key out
  host_key=$(in_vm "sudo awk '{print \$1 \" \" \$2}' $bld_dir/host_ed25519.pub" </dev/null) || return
  [[ -n $host_key ]] || { echo "missing builder host_ed25519.pub" >&2; return 1; }

  # Opposite: with max-jobs = 0 and no remote builder, a fresh build fails.
  apply_builder 'Part { nix: "max-jobs = 0\n" }' || return
  if remote_bash <<'SH'
bash_pkg=$(readlink -f "$(command -v bash)")
bash_pkg=${bash_pkg%/bin/*}
coreutils_pkg=$(readlink -f "$(command -v mkdir)")
coreutils_pkg=${coreutils_pkg%/bin/*}
timeout 15 nix-build --no-out-link --option substitute false -E "let
  bash = builtins.storePath $bash_pkg;
  coreutils = builtins.storePath $coreutils_pkg;
in derivation {
  name = \"agos-local-should-fail-$(date +%s%N)\";
  system = \"x86_64-linux\";
  builder = \"\${bash}/bin/bash\";
  args = [\"-c\" \"export PATH=\${coreutils}/bin; printf local >\$out\"];
}" >/dev/null 2>&1
SH
  then
    echo "expected build with max-jobs=0 and no builder to fail" >&2
    return 1
  fi

  # Enable remote builder with build_on().
  apply_builder "Part { nix: \"max-jobs = 0\\n\" }, build_on([Builder { host: \"$builder_ip\", host_key: \"$host_key\", jobs: 2 }])" || return

  out=$(remote_bash "$builder_ip" "$bld_dir" <<'SH'
builder_ip=$1 bld_dir=$2

# Verify ConnectTimeout=5 in ssh config for this host and no private key in generated files.
if ! ssh -G "$builder_ip" | grep -Fx 'connecttimeout 5'; then
  echo "missing ConnectTimeout 5 for $builder_ip in ssh -G output" >&2
  exit 1
fi
if ! grep -q '^builders ' /etc/nix/agos.conf 2>/dev/null && ! grep -q '^builders=' /etc/nix/agos.conf 2>/dev/null; then
  echo "missing builders line in /etc/nix/agos.conf" >&2
  exit 1
fi
if sudo grep -rn 'PRIVATE KEY' /etc/nix/agos.conf /etc/ssh/ssh_config.d/ 2>/dev/null; then
  echo "found private key material in generated config" >&2
  exit 1
fi

name="agos-remote-build-$(date +%s%N)"
bash_pkg=$(readlink -f "$(command -v bash)")
bash_pkg=${bash_pkg%/bin/*}
coreutils_pkg=$(readlink -f "$(command -v mkdir)")
coreutils_pkg=${coreutils_pkg%/bin/*}
result=$(timeout 30 nix-build --no-out-link --option substitute false -E "let
  bash = builtins.storePath $bash_pkg;
  coreutils = builtins.storePath $coreutils_pkg;
in derivation {
  name = \"$name\";
  system = \"x86_64-linux\";
  builder = \"\${bash}/bin/bash\";
  args = [\"-c\" \"export PATH=\${coreutils}/bin; printf 'remote-%s\\\\n' \$((6 * 7)) >\$out\"];
}")
content=$(cat "$result")
[[ $content == "remote-42" ]] || { echo "expected remote-42, got $content" >&2; exit 1; }

# Confirm the build actually ran in the builder namespace's isolated store.
base=${result#/nix/store/}
sudo test -e "$bld_dir/upper-store/$base"
sudo grep -q 'Accepted publickey for agent' "$bld_dir/sshd.log"
sudo test -s "$bld_dir/commands.log"
echo agos-builder-build-ok
SH
  ) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-builder-build-ok <<<"$out" || { echo "remote build check ended early" >&2; return 1; }
}

silent_builder_fails_in_30s() {
  local start elapsed rc=0
  if ! in_vm "ssh -G '$builder_ip' | grep -Fx 'connecttimeout 5'" </dev/null >/dev/null 2>&1; then
    echo "missing ConnectTimeout 5 for $builder_ip before silent builder test" >&2
    return 1
  fi
  if ! in_vm "grep -q '^builders[ =]' /etc/nix/agos.conf 2>/dev/null" </dev/null; then
    echo "missing builders line in /etc/nix/agos.conf before silent builder test" >&2
    return 1
  fi
  # Make the second machine drop all packets on port 22 (truly silent, no RST).
  in_vm 'sudo ip netns exec agos-bld iptables -I INPUT -p tcp --dport 22 -j DROP' </dev/null || return
  start=${EPOCHREALTIME/./}
  remote_bash >"$state/bld-silent" 2>&1 <<'SH' || rc=$?
bash_pkg=$(readlink -f "$(command -v bash)")
bash_pkg=${bash_pkg%/bin/*}
coreutils_pkg=$(readlink -f "$(command -v mkdir)")
coreutils_pkg=${coreutils_pkg%/bin/*}
timeout 35 nix-build --no-out-link --option substitute false -E "let
  bash = builtins.storePath $bash_pkg;
  coreutils = builtins.storePath $coreutils_pkg;
in derivation {
  name = \"agos-silent-builder-$(date +%s%N)\";
  system = \"x86_64-linux\";
  builder = \"\${bash}/bin/bash\";
  args = [\"-c\" \"export PATH=\${coreutils}/bin; printf silent >\$out\"];
}"
SH
  elapsed=$(((${EPOCHREALTIME/./} - start) / 1000))
  in_vm 'sudo ip netns exec agos-bld iptables -D INPUT -p tcp --dport 22 -j DROP' </dev/null || true
  echo "--    silent builder: exit=$rc after $elapsed ms"
  cat "$state/bld-silent"
  if ((rc == 0 || rc == 124)); then
    echo "silent builder build failed with wrong exit=$rc" >&2
    return 1
  fi
  if ((elapsed > 30000)); then
    echo "silent builder build took ${elapsed} ms (limit 30000 ms)" >&2
    return 1
  fi
}

undo_removes_builder() {
  if ! in_vm "grep -q '^builders[ =]' /etc/nix/agos.conf 2>/dev/null" </dev/null; then
    echo "missing builders line in /etc/nix/agos.conf before undo" >&2
    return 1
  fi
  undo_within 1 || return
  remote_bash "$builder_ip" <<'SH'
builder_ip=$1
if grep -q 'builders' /etc/nix/agos.conf 2>/dev/null; then
  echo "builders remained in /etc/nix/agos.conf after undo" >&2
  exit 1
fi
if ssh -G "$builder_ip" | grep -Fx 'connecttimeout 5'; then
  echo "ConnectTimeout=5 remained after undo" >&2
  exit 1
fi
echo agos-builder-undo-ok
SH
}

tests() {
  expect - "isolated second machine (sshd and Nix with its own store) starts" setup_builder_ns
  expect - "with max-jobs = 0 a build runs on the second machine and uses ConnectTimeout=5" build_runs_on_second_machine
  expect - "a build fails in 30 s when the second machine is silent" silent_builder_fails_in_30s
  expect - "undo removes the builder and its SSH config" undo_removes_builder
  stop_builder_ns
}
