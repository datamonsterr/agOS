# shellcheck shell=bash disable=SC2034,SC2154
# Releases for the updater in the VM, for update and update-recovery.
builds=(dev-next dev-release-key)
next=9.9.9

# Makes a release where the updater of the VM looks, signed with this key.
publish() { pack "$@" && send; } # KEY_FILE NAME=SYSTEM
pack() {
  local web=$state/web
  rm -rf "$web"
  mkdir -p "$web/latest/download" "$web/download/v$next"
  echo "$next" >"$web/latest/download/version.txt"
  ZSTD_CLEVEL=1 setup/pack.sh "$1" "$web/download/v$next/agos.tar.zst" "$2"
}
send() {
  du -m "$state/web/download"/*/* && tar -C "$state/web" -c . | in_vm 'rm -rf ~/web && mkdir ~/web && tar -C ~/web -x'
}
update() {
  in_vm '{ python3 -m http.server 8099 --bind 127.0.0.1 --directory ~/web >/dev/null 2>&1 & }
    for _ in $(seq 50); do curl -fsS -o /dev/null http://127.0.0.1:8099/ 2>/dev/null && break; sleep 0.1; done
    sudo AGOS_RELEASES=http://127.0.0.1:8099 NIX_CONFIG="'"${1:-}"'" agos-update; r=$?; kill %1; exit $r' 2>&1
}
