# shellcheck shell=bash disable=SC2154
try=$state/try
system() { in_vm readlink /run/current-system; }

write_units() { # SERVICES (Blood list items) [TOOL]
  local add=
  [[ -z ${2:-} ]] || add=", parts: [Part { packages: [\"$2\"] }]"
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_services() -> Vec<Service> { [$1] }
EOF
  sed -i "0,/open_ports: .*/s//open_ports: [], services: my_services()$add/" "$try/config/machines.blood"
}
config_units() { write_units "$@" && apply "$try"; }

# Cut at the new link, or during the check after the services started.
cut_switch() {
  tar -C "$try" -c config | in_vm "tar -C agos -xm" || return
  in_vm "bash -s -- ${1:-link}" <<'SH'
before=$(readlink /run/current-system)
sudo timeout 20 bash -c '
  until [[ $(realpath /run/current-system) != "$1" ]]; do :; done
  if [[ $2 == check ]]; then
    new=$(realpath /run/current-system)
    until [[ $(</run/agos-live) == "$new" ]] && pgrep -f "$new/sw/bin/agos-check" >/dev/null; do sleep 0.02; done
  fi
  pkill -KILL -f "[a]gos-activate"
' bash "$before" "$1" &
killer=$! status=0
agos apply agos/config </dev/null || status=$?
wait "$killer" && ((status != 0)) || { echo "it was not cut off"; exit 1; }
cat /run/agos-live
if [[ $1 == check ]]; then
  [[ $(</run/agos-live) == "$(realpath /run/current-system)" && /nix/var/nix/profiles/system -ef $before ]]
else
  [[ $(wc -l </run/agos-live) == 2 ]]
fi
SH
}
