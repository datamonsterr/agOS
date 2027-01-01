# shellcheck shell=bash disable=SC2154
try=$state/try

write_config() { # PARTS [PACKAGES]
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  cat >"$try/config/mine.blood" <<EOF
namespace fleet
pub fn my_parts() -> Vec<Part> { [$1] }
EOF
  sed -i '0,/open_ports: .*/s//&, parts: my_parts()/' "$try/config/machines.blood"
  if [[ -n ${2:-} ]]; then
    sed -i "0,/packages: .*/s//packages: $2/" "$try/config/machines.blood"
  fi
}

config_files() { write_config "$@" && apply "$try"; }

stage_config() { # PARTS PACKAGES
  write_config "$@" || return
  tar -C "$try" -c workspace.blood config schema compose |
    in_vm 'set -euo pipefail
      rm -rf agos && mkdir agos && tar -C agos -xm
      fleet=$(agos-evaluate --with-source agos/config)
      now=$(realpath /run/current-system)
      from=$(readlink "$now/base" || echo "$now")
      work=$(mktemp -d)
      trap '\''rm -rf "$work"'\'' EXIT
      "$from/agos/compose" "$from" "$(</proc/sys/kernel/hostname)" <<<"$fleet" |
        xargs --no-run-if-empty sudo nix-store --add-root "$work/root" --realise >/dev/null
      new=$("$from/agos/compose" "$from" "$(</proc/sys/kernel/hostname)" "$work/system" <<<"$fleet")
      sudo nix-store --option fsync-store-paths true --import <"$work/system" >/dev/null
      echo "$new"'
}

system() { in_vm readlink /run/current-system; }

blood_str() { # VALUE -> escaped Blood string literal
  jq -Rn --arg s "$1" '$s'
}

# No seat on this VM. The permission, like the tag, comes from the config.
loop_rule() {
  cat <<'RULE'
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="loop0", TAG+="uaccess"
KERNEL=="loop0", TAG=="uaccess", GROUP="users", MODE="0660"
RULE
}
