# shellcheck shell=bash disable=SC2034,SC2154
# The base registers arm64 at boot. No emulator or store inside either container.
builds=(dev-emulate-bins)
# shellcheck source=dev/tests/trace.bash
. dev/tests/trace.bash
# shellcheck source=dev/tests/nix.bash
. dev/tests/nix.bash

arm64_runs() {
  make_project || return
  remote_bash "$bin/arm64" <<'SH' | grep -Fx arm64-ok
"$1" | grep -Fx 1000:1000
sudo "$1" | grep -Fx 0:0
rootfs=$(mktemp -d /var/tmp/arm64.XXXXXX)
trap 'sudo rm -rf "$rootfs"' EXIT
mkdir -p "$rootfs"/{dev,proc,sys,tmp}
cp "$1" "$rootfs/arm64"
sudo podman run --rm --network=none --rootfs "$rootfs" /arm64 | grep -Fx 0:0
podman run --rm --network=none --rootfs "$rootfs" /arm64 | grep -Fx 0:0
cd ~/dev/app
agos box run -- "$1" | grep -Fx 1000:1000
agos box rm
echo arm64-ok
SH
}

arm64_setuid() {
  remote_bash "$bin/arm64" <<'SH' | grep -Fx setuid-ok
dir=$(mktemp -d /var/tmp/setuid.XXXXXX)
trap 'sudo rm -rf "$dir"' EXIT
[[ ,$(findmnt -no OPTIONS -T "$dir"), != *,nosuid,* ]]
sudo install -o root -m 4755 "$1" "$dir/arm64"
[[ -u $dir/arm64 && $(stat -c %u "$dir/arm64") == 0 ]]
"$dir/arm64" | grep -Fx 1000:1000
grep -Eq '^flags: [^C]+$' /proc/sys/fs/binfmt_misc/aarch64-linux
echo setuid-ok
SH
}

arm64_build() {
  remote_bash "$bin/arm64" "$1" <<'SH' | grep -Fx built-by-arm64
out=$(nix-build --no-out-link --option substitute false -E "derivation {
  name = \"arm64-$2\";
  system = \"aarch64-linux\";
  builder = builtins.storePath \"$1\";
}")
cat "$out"
SH
}

appimage_runs() {
  remote_bash "$bin/tiny.AppImage" <<'SH' | grep -Fx appimage-ok
# Keep fusermount out of reach in both runs.
if msg=$(env -u APPIMAGE_EXTRACT_AND_RUN PATH=/var/empty "$1" 2>&1); then exit 1; fi
grep -qi fuse <<<"$msg"
PATH=/var/empty "$1" | grep -Fx appimage-42
[[ $APPIMAGE_EXTRACT_AND_RUN == 1 ]]
echo appimage-ok
SH
}

appimage_service() {
  in_vm "systemd-run --user --quiet --wait --collect --pipe '$bin/tiny.AppImage'" | grep -Fx appimage-42
}

owner_platforms() {
  local before platforms
  before=$(in_vm 'nix config show extra-platforms') || return
  apply_nix 'agent_tools()' 'Part { nix: "extra-platforms = riscv64-linux\n" }' || return
  platforms=$(in_vm 'nix config show extra-platforms') || return
  echo "--    platforms: $platforms"
  [[ " $platforms " == *" riscv64-linux "* && " $platforms " == *" aarch64-linux "* ]] || return 1
  arm64_build owner || return
  undo_within 15 || return
  [[ $(in_vm 'nix config show extra-platforms') == "$before" ]]
}

tests() {
  local bin=${built[0]}/bin
  know "${built[0]}" || return
  expect U13 "arm64 runs on the machine, in containers of root and the agent, and in a box" arm64_runs
  expect - "a setuid arm64 program keeps the agent's effective uid" arm64_setuid
  expect U13 "Nix builds aarch64-linux with an arm64 builder" arm64_build base
  expect U13 "an AppImage runs without FUSE only with extraction enabled" appimage_runs
  expect - "an agent user service starts the AppImage" appimage_service
  expect - "the owner's extra-platforms keeps arm64 and undo restores the defaults" owner_platforms
}
