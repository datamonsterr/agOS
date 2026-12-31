# shellcheck shell=bash disable=SC2154
# A test profile for the home and settings suites.
system() { in_vm readlink /run/current-system; }

try=$state/try
apply_home() {
  local body=$1 extra=${2:-} service=${3:-} package=${4:-}
  rm -rf "$try"
  mkdir "$try"
  cp -r workspace.blood config schema compose "$try"
  printf '%s\n' "$body" >"$try/config/home_test.blood"
  if [[ -n $extra ]]; then
    printf '%s\n' "$extra" >"$try/config/profile_test.blood"
    sed -i 's/pub fn machines()/pub fn first_machine()/' "$try/config/machines.blood"
    cat >>"$try/config/machines.blood" <<'BLOOD'

pub fn machines() -> Vec<Machine> {
    let fleet = first_machine()
    let other = fleet[0].clone()
    other.name = "box2"
    other.home = shared_profile()
    fleet.push(move other)
    fleet
}
BLOOD
  fi
  sed -i '0,/open_ports: .*/s//&, home: test_home()/' "$try/config/machines.blood"
  if [[ -n $service ]]; then
    printf '\npub fn reader() -> Service { %s }\n' "$service" >>"$try/config/home_test.blood"
    sed -i '0,/open_ports: .*/s//&, services: [reader()]/' "$try/config/machines.blood"
  fi
  if [[ -n $package ]]; then
    sed -i "s/\"uv\",/\"uv\", \"$package\",/" "$try/config/machines.blood"
  fi
  apply "$try"
}
