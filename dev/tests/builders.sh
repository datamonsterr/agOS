# shellcheck shell=bash disable=SC2034,SC2154
# Remote builders (U15): ssh_config.d Include ordering, locked root-only Match blocks, 3-field host key,
# restricted nix-daemon --stdio key (no shell, sudo or forwarding), wrong host key refusal, max-jobs = 0
# refusing builds and fetchurl recipes, silent builder before connect and mid-build, and undo.
builds=()

try=$state/try
builder_ip=192.0.2.20
host_ip=192.0.2.10
bld_dir=/run/agos-builder

all_passed() { ((failed == 0)); }

remote_bash() { # [ARGS...] ; script on stdin runs from a temp file so no command can eat it
  local qargs='' arg
  for arg in "$@"; do printf -v qargs '%s %q' "$qargs" "$arg"; done
  in_vm "f=\$(mktemp /tmp/agos-bld-test.XXXXXX); cat >\"\$f\"; r=0; bash -euo pipefail \"\$f\"$qargs </dev/null || r=\$?; rm -f \"\$f\"; exit \"\$r\""
}

write_builder_config() { # PARTS_BLOOD [HOME_BLOOD]
  local parts=$1 home_blood=${2:-}
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  PARTS=$parts HOME_B=$home_blood awk '
    !do_ && /open_ports: / {
      print $0 ", parts: [" ENVIRON["PARTS"] "]"
      if (ENVIRON["HOME_B"] != "") print ", home: " ENVIRON["HOME_B"]
      do_=1
      next
    }
    { print }
  ' "$try/config/machines.blood" >"$try/config/machines.blood.new"
  mv "$try/config/machines.blood.new" "$try/config/machines.blood"
}

apply_builder() { write_builder_config "$1" "${2:-}" && apply "$try"; }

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

# Generate builder host key with a 3-field comment line strictly inside the disposable VM.
sudo ssh-keygen -q -t ed25519 -N "" -C "root@agos-builder" -f "$bld_dir/host_ed25519"
sudo chmod 644 "$bld_dir/host_ed25519.pub"

# Also generate a second (wrong) host key for mismatch testing.
sudo ssh-keygen -q -t ed25519 -N "" -C "root@wrong-builder" -f "$bld_dir/wrong_ed25519"
sudo chmod 644 "$bld_dir/wrong_ed25519.pub"

# Authorize the VM's host key with ONLY restrict,command="/run/current-system/sw/bin/nix-daemon --stdio".
{
  printf 'restrict,command="/run/current-system/sw/bin/nix-daemon --stdio" '
  sudo cat /etc/ssh/ssh_host_ed25519_key.pub
} | sudo tee "$bld_dir/authorized_keys" >/dev/null
sudo chmod 600 "$bld_dir/authorized_keys"
sudo chown agent:users "$bld_dir/authorized_keys"

sudo touch "$bld_dir/sshd.log"

sudo tee "$bld_dir/sshd_config" >/dev/null <<EOF
Port 22
ListenAddress $builder_ip
HostKey $bld_dir/host_ed25519
PidFile $bld_dir/sshd.pid
AuthorizedKeysFile $bld_dir/authorized_keys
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

# The requesting machine disables local builds. The builder needs its own nix.conf too.
sudo mkdir "$bld_dir/nix"
sudo cp -L /etc/nix/nix.conf "$bld_dir/nix/nix.conf"
printf '\nmax-jobs = 2\nsubstitute = false\n' | sudo tee -a "$bld_dir/nix/nix.conf" >/dev/null

# Start sshd + an isolated nix-daemon inside a mount namespace with its own Nix store overlay and DB.
sshd_bin=$(command -v sshd)
nix_daemon_bin=$(command -v nix-daemon)
sudo tee "$bld_dir/ns-start.sh" >/dev/null <<NS
set -euo pipefail
export PATH=/run/current-system/sw/bin:/run/wrappers/bin
bld_dir=$bld_dir sshd_bin=$sshd_bin nix_daemon_bin=$nix_daemon_bin
mount --bind "\$bld_dir/nix" /etc/nix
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
  in_vm 'sudo pkill -fx "sleep 45[.]3" 2>/dev/null || true
    sudo systemctl stop agos-test-builder 2>/dev/null || true
    sudo systemctl reset-failed agos-test-builder 2>/dev/null || true
    sudo ip netns del agos-bld 2>/dev/null || true
    sudo ip link del bld-host 2>/dev/null || true' </dev/null || true
}

base_ssh_config_includes_d() {
  local out
  out=$(remote_bash <<'SH'
d_line=$(grep -nE '^[[:space:]]*Include[[:space:]]+/etc/ssh/ssh_config\.d/' /etc/ssh/ssh_config | head -n 1 | cut -d: -f1 || true)
h_line=$(grep -nE '^[[:space:]]*Include[[:space:]]+/run/current-system/home/ssh/config' /etc/ssh/ssh_config | head -n 1 | cut -d: -f1 || true)
[[ -n $d_line ]] || { echo "missing Include /etc/ssh/ssh_config.d/ in /etc/ssh/ssh_config" >&2; exit 1; }
[[ -n $h_line ]] || { echo "missing Include /run/current-system/home/ssh/config in /etc/ssh/ssh_config" >&2; exit 1; }
if ((d_line >= h_line)); then
  echo "ssh_config.d Include (line $d_line) must come before home/ssh/config Include (line $h_line)" >&2
  exit 1
fi
echo agos-ssh-include-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-ssh-include-ok <<<"$out" || { echo "ssh include check ended early" >&2; return 1; }
}

build_runs_on_restricted_second_machine() {
  local host_key out
  # Use the FULL 3-field line from ssh_host_ed25519_key.pub (including its comment).
  host_key=$(in_vm "sudo cat $bld_dir/host_ed25519.pub" </dev/null) || return
  [[ $(wc -w <<<"$host_key") -eq 3 ]] || { echo "expected 3-field host_ed25519.pub, got: $host_key" >&2; return 1; }

  # Opposite: with max-jobs = 0 and no remote builder, both a build and a fetchurl recipe fail.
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
  if remote_bash <<'SH'
timeout 15 nix-build --no-out-link --option substitute false -E '
  import <nix/fetchurl.nix> {
    url = "http://127.0.0.1:9/agos-missing";
    sha256 = "0000000000000000000000000000000000000000000000000000";
  }' >/dev/null 2>&1
SH
  then
    echo "expected fetchurl recipe with max-jobs=0 and no builder to fail" >&2
    return 1
  fi

  # Enable remote builder with build_on() using the full 3-field host key.
  apply_builder "Part { nix: \"max-jobs = 0\\n\" }, build_on([Builder { host: \"$builder_ip\", host_key: \"$host_key\", jobs: 2 }])" || return

  out=$(remote_bash "$builder_ip" "$bld_dir" <<'SH'
builder_ip=$1 bld_dir=$2
[[ $(nix config show max-jobs) == 0 ]]
daemon_pid=$(sudo cat "$bld_dir/daemon.pid")
[[ $(sudo nsenter --mount="/proc/$daemon_pid/ns/mnt" nix config show max-jobs) == 2 ]]

# Verify root gets ALL locked SSH options via sudo ssh -T -G, and agent does NOT.
root_cfg=$(sudo ssh -T -G "$builder_ip")
for want in \
  'stricthostkeychecking true' \
  'globalknownhostsfile /dev/null' \
  'identitiesonly yes' \
  'identityagent none' \
  'forwardagent no' \
  'clearallforwardings yes' \
  'connecttimeout 5' \
  'serveraliveinterval 5' \
  'serveralivecountmax 3'; do
  if ! grep -Fx "$want" <<<"$root_cfg" >/dev/null; then
    echo "missing '$want' in sudo ssh -T -G $builder_ip" >&2
    exit 1
  fi
done
# OpenSSH omits proxycommand and controlpath from ssh -G when set to none.
if grep -E '^(proxycommand|controlpath) ' <<<"$root_cfg" | grep -vE ' none$' >/dev/null; then
  echo "proxycommand or controlpath was not cleared for root" >&2
  exit 1
fi
# setup-etc links each file to /etc/static. Recursive grep skips such links.
builder_conf=/etc/ssh/ssh_config.d/00-agos-build.conf
for directive in 'ProxyCommand none' 'ControlPath none'; do
  if ! grep -qE "^[[:space:]]*$directive$" "$builder_conf"; then
    echo "missing '$directive' in $builder_conf" >&2
    exit 1
  fi
done
agent_cfg=$(ssh -T -G "$builder_ip")
if grep -Fx 'connecttimeout 5' <<<"$agent_cfg" >/dev/null; then
  echo "expected agent ssh -T -G $builder_ip not to inherit root-only Match block" >&2
  exit 1
fi
if ! grep -q '^builders = ssh-ng://agent@' /etc/nix/agos.conf 2>/dev/null; then
  echo "missing builders = ssh-ng://agent@... line in /etc/nix/agos.conf" >&2
  exit 1
fi
if sudo grep -q 'PRIVATE KEY' /etc/nix/agos.conf "$builder_conf"; then
  echo "found private key material in generated config" >&2
  exit 1
fi

# Verify the restricted key gets NO shell, NO sudo, and NO port forwarding.
ssh_opts=(-F none -i /etc/ssh/ssh_host_ed25519_key -o IdentitiesOnly=yes -o IdentityAgent=none
  -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=5)
shell_out=$(sudo timeout 5 ssh "${ssh_opts[@]}" "agent@$builder_ip" id </dev/null 2>&1 || true)
if grep -q 'uid=' <<<"$shell_out"; then
  echo "builder key unexpectedly got a shell: $shell_out" >&2
  exit 1
fi
sudo_out=$(sudo timeout 5 ssh "${ssh_opts[@]}" "agent@$builder_ip" sudo -n id </dev/null 2>&1 || true)
if grep -q 'uid=0' <<<"$sudo_out"; then
  echo "builder key unexpectedly got sudo: $sudo_out" >&2
  exit 1
fi
# Request a channel to the address on which this sshd listens. -L alone only opens a local port.
forward=$(sudo timeout 5 ssh "${ssh_opts[@]}" -W "$builder_ip:22" "agent@$builder_ip" </dev/null 2>&1 || true)
if [[ $forward == *SSH-2.0* || $forward != *"administratively prohibited"* ]]; then
  echo "expected sshd to prohibit TCP forwarding, got: $forward" >&2
  exit 1
fi

# A real nix-build with max-jobs = 0 must still succeed on the restricted builder.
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
  args = [\"-c\" \"export PATH=\${coreutils}/bin; echo remote-\$((6 * 7)) >\$out\"];
}")
content=$(cat "$result")
[[ $content == "remote-42" ]] || { echo "expected remote-42, got $content" >&2; exit 1; }

# Confirm the build actually ran in the builder namespace's isolated store.
base=${result#/nix/store/}
sudo test -e "$bld_dir/upper-store/$base"
sudo grep -q 'Accepted publickey for agent' "$bld_dir/sshd.log"
echo agos-builder-build-ok
SH
  ) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-builder-build-ok <<<"$out" || { echo "remote build check ended early" >&2; return 1; }
}

wrong_host_key_refused() (
  local wrong_key real_key accepted_before accepted_after out home_blood
  wrong_key=$(in_vm "sudo cat $bld_dir/wrong_ed25519.pub" </dev/null) || return
  real_key=$(in_vm "sudo awk '{print \$1 \" \" \$2}' $bld_dir/host_ed25519.pub" </dev/null) || return
  [[ -n $wrong_key && -n $real_key ]] || { echo "missing wrong or real host key" >&2; return 1; }
  accepted_before=$(in_vm "sudo grep -c 'Accepted publickey' '$bld_dir/sshd.log' || true" </dev/null) || return

  # Both the home profile and a file sorting before 00-agos-build.conf turn host key checking off.
  local earlier='File { path: "/etc/ssh/ssh_config.d/00-aaa.conf", text: "Host *\n  StrictHostKeyChecking no\n" }'
  home_blood="Home { git: Git { name: \"\", email: \"\", signing: .Off, ignore: [], lfs: false, settings: [], folders: [] }, ssh: Ssh { hosts: [SshHost { host: \"*\", extra: [SshOption { key: \"StrictHostKeyChecking\", value: \"no\" }] }], known_hosts: [\"$builder_ip $real_key\"] }, files: [] }"
  apply_builder "Part { nix: \"max-jobs = 0\\n\", files: [$earlier] }, build_on([Builder { host: \"$builder_ip\", host_key: \"$wrong_key\", jobs: 2 }])" "$home_blood" || return
  # Later tests need the good key, even if this check fails.
  trap 'undo_within 1 || exit 1' EXIT

  out=$(remote_bash "$builder_ip" <<'SH'
builder_ip=$1
grep -Fx '  StrictHostKeyChecking no' /etc/ssh/ssh_config.d/00-aaa.conf
root_cfg=$(sudo ssh -T -G "$builder_ip")
grep -Fx 'stricthostkeychecking true' <<<"$root_cfg" >/dev/null || { echo "missing stricthostkeychecking true in sudo ssh -T -G $builder_ip" >&2; exit 1; }
grep -Fx 'globalknownhostsfile /dev/null' <<<"$root_cfg" >/dev/null || { echo "missing globalknownhostsfile /dev/null in sudo ssh -T -G $builder_ip" >&2; exit 1; }

# Nix reports only "failed to start SSH connection". Ask SSH about the very same pin.
pin=$(mktemp)
trap 'rm -f "$pin"' EXIT
{ printf '%s ' "$builder_ip"; awk '/^builders = / { print $NF }' /etc/nix/agos.conf | base64 -d; echo; } >"$pin"
diagnostic=$(sudo timeout 10 ssh -T -o BatchMode=yes -o UserKnownHostsFile="$pin" \
  -i /etc/ssh/ssh_host_ed25519_key "agent@$builder_ip" true </dev/null 2>&1) && exit 1
grep -Eqi 'host key verification failed|remote host identification has changed|host key for .* has changed' <<<"$diagnostic" ||
  { echo "$diagnostic" >&2; exit 1; }

bash_pkg=$(readlink -f "$(command -v bash)")
bash_pkg=${bash_pkg%/bin/*}
coreutils_pkg=$(readlink -f "$(command -v mkdir)")
coreutils_pkg=${coreutils_pkg%/bin/*}
r=0
timeout 20 nix-build --no-out-link --option substitute false -E "let
  bash = builtins.storePath $bash_pkg;
  coreutils = builtins.storePath $coreutils_pkg;
in derivation {
  name = \"agos-wrong-hostkey-$(date +%s%N)\";
  system = \"x86_64-linux\";
  builder = \"\${bash}/bin/bash\";
  args = [\"-c\" \"export PATH=\${coreutils}/bin; printf wrong >\$out\"];
}" >/tmp/agos-wrong-hk.out 2>&1 || r=$?
cat /tmp/agos-wrong-hk.out
grep -Fq "failed to start SSH connection to '$builder_ip'" /tmp/agos-wrong-hk.out
rm -f /tmp/agos-wrong-hk.out
if [[ $r == 0 || $r == 124 ]]; then
  echo "build with wrong host key unexpectedly exited $r" >&2
  exit 1
fi
echo agos-wrong-hk-refused
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-wrong-hk-refused <<<"$out" || { echo "wrong host key check ended early" >&2; return 1; }
  accepted_after=$(in_vm "sudo grep -c 'Accepted publickey' '$bld_dir/sshd.log' || true" </dev/null) || return
  if ((accepted_after != accepted_before)); then
    echo "builder accepted a login despite wrong host key ($accepted_before -> $accepted_after)" >&2
    return 1
  fi

)

silent_builder_fails_in_30s() {
  local start elapsed rc=0
  if ! in_vm "sudo ssh -T -G '$builder_ip' | grep -Fx 'connecttimeout 5'" </dev/null >/dev/null 2>&1; then
    echo "missing ConnectTimeout 5 for $builder_ip in sudo ssh -T -G before silent builder test" >&2
    return 1
  fi
  if ! in_vm "grep -q '^builders[ =]' /etc/nix/agos.conf 2>/dev/null" </dev/null; then
    echo "missing builders line in /etc/nix/agos.conf before silent builder test" >&2
    return 1
  fi
  # 1) Silent before connection: drop incoming packets on port 22.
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
  echo "--    silent builder (before connect): exit=$rc after $elapsed ms"
  cat "$state/bld-silent"
  grep -Fq "failed to start SSH connection to '$builder_ip'" "$state/bld-silent" || return
  if ((rc == 0 || rc == 124)); then
    echo "silent builder (before connect) failed with wrong exit=$rc" >&2
    return 1
  fi
  if ((elapsed < 5000 || elapsed > 30000)); then
    echo "silent builder (before connect) took ${elapsed} ms (expected 5000 to 30000 ms)" >&2
    return 1
  fi
}

silent_builder_mid_build_fails_in_30s() {
  local out elapsed rc=0
  if ! in_vm "sudo ssh -T -G '$builder_ip' | grep -Fx 'serveraliveinterval 5'" </dev/null >/dev/null 2>&1; then
    echo "missing ServerAliveInterval 5 for $builder_ip in sudo ssh -T -G before mid-build test" >&2
    return 1
  fi
  out=$(remote_bash <<'SH'
rm -f /tmp/agos-mid.out /tmp/agos-mid.err /tmp/agos-mid.pid /tmp/agos-mid.rc
bash_pkg=$(readlink -f "$(command -v bash)")
bash_pkg=${bash_pkg%/bin/*}
coreutils_pkg=$(readlink -f "$(command -v sleep)")
coreutils_pkg=${coreutils_pkg%/bin/*}
nohup bash -c "r=0; timeout 40 nix-build --no-out-link --option substitute false -E 'let
  bash = builtins.storePath $bash_pkg;
  coreutils = builtins.storePath $coreutils_pkg;
in derivation {
  name = \"agos-mid-silent-$(date +%s%N)\";
  system = \"x86_64-linux\";
  builder = \"\${bash}/bin/bash\";
  args = [\"-c\" \"export PATH=\${coreutils}/bin; sleep 45.3; echo mid >\$out\"];
}' >/tmp/agos-mid.out 2>/tmp/agos-mid.err || r=\$?; echo \$r >/tmp/agos-mid.rc" </dev/null >/dev/null 2>&1 &
echo $! >/tmp/agos-mid.pid

started=0
for _ in $(seq 1 100); do
  if pgrep -fx 'sleep 45[.]3' >/dev/null; then started=1; break; fi
  [[ ! -f /tmp/agos-mid.rc ]] || break
  sleep 0.1
done
if ((started == 0)); then
  cat /tmp/agos-mid.err >&2 || true
  echo "mid-build sleep 45.3 did not start on builder" >&2
  exit 1
fi

# Drop both directions on port 22 mid-build so SSH receives no RST/FIN or keepalive reply.
s=${EPOCHREALTIME/./}
sudo ip netns exec agos-bld iptables -I INPUT -p tcp --dport 22 -j DROP
sudo ip netns exec agos-bld iptables -I OUTPUT -p tcp --sport 22 -j DROP
pid=$(cat /tmp/agos-mid.pid)
for _ in $(seq 1 450); do
  if ! kill -0 "$pid" 2>/dev/null; then break; fi
  sleep 0.1
done
elapsed=$(((${EPOCHREALTIME/./} - s) / 1000))
sudo ip netns exec agos-bld iptables -D INPUT -p tcp --dport 22 -j DROP || true
sudo ip netns exec agos-bld iptables -D OUTPUT -p tcp --sport 22 -j DROP || true
sudo pkill -fx 'sleep 45[.]3' 2>/dev/null || true
rc=$(cat /tmp/agos-mid.rc 2>/dev/null || echo 124)
echo "--    silent builder (mid-build): exit=$rc after $elapsed ms"
cat /tmp/agos-mid.err || true
rm -f /tmp/agos-mid.out /tmp/agos-mid.err /tmp/agos-mid.pid /tmp/agos-mid.rc
if ((rc == 0 || rc == 124)); then
  echo "silent builder (mid-build) failed with wrong exit=$rc" >&2
  exit 1
fi
if ((elapsed > 30000)); then
  echo "silent builder (mid-build) took ${elapsed} ms (limit 30000 ms)" >&2
  exit 1
fi
echo agos-mid-silent-ok
SH
) || { echo "$out"; return 1; }
  echo "$out"
  grep -qx agos-mid-silent-ok <<<"$out" || { echo "mid-build silent check ended early" >&2; return 1; }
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
if [[ -e /etc/ssh/ssh_config.d/00-agos-build.conf || -L /etc/ssh/ssh_config.d/00-agos-build.conf ]]; then
  echo "builder SSH file remained after undo" >&2
  exit 1
fi
if sudo ssh -T -G "$builder_ip" | grep -Fx 'connecttimeout 5'; then
  echo "ConnectTimeout=5 remained for root after undo" >&2
  exit 1
fi
echo agos-builder-undo-ok
SH
}

tests() {
  expect - "base ssh_config includes ssh_config.d before home/ssh/config" base_ssh_config_includes_d
  expect - "isolated second machine (sshd and Nix with restricted key) starts" setup_builder_ns
  expect - "with max-jobs = 0 a build runs on the restricted second machine with locked ssh options" build_runs_on_restricted_second_machine
  expect - "a wrong host key is refused despite an earlier SSH file, the home profile and global known_hosts" wrong_host_key_refused
  expect - "a build fails in 30 s when the second machine is silent before connecting" silent_builder_fails_in_30s
  expect - "a build fails in 30 s when the second machine goes silent mid-build" silent_builder_mid_build_fails_in_30s
  expect - "undo removes the builder and its SSH config" undo_removes_builder
  expect U15 "remote builders enforce restricted key, locked host checking, timeouts, and undo" all_passed
  stop_builder_ns
}
