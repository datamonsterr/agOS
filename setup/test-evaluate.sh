#!/usr/bin/env bash
# "agos evaluate" gives the config of this moment and no older one, also right after a broken one.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export XDG_CACHE_HOME=$work/cache
cp -r config schema "$work"
machines=$work/config/machines.blood
cp "$machines" "$work/before"
packages() { sed "0,/packages: .*/s//packages: $1/" "$work/before" >"$machines"; }
evaluate() { bash nix/agos/evaluate.sh "$work/config" 2>&1; }
want() { # NAME JQ-CONDITION
  if ! evaluate >"$work/out" || ! jq -e "$2" "$work/out" >"$work/jq"; then echo "FAIL $1"; head -c 1000 "$work/out"; exit 1; fi
  echo "ok   $1"
}
refuse() { # NAME WORDS
  if evaluate >"$work/out" || ! grep -q "$2" "$work/out"; then echo "FAIL $1"; head -c 1000 "$work/out"; exit 1; fi
  echo "ok   $1"
}
want "the config of this repository" '.[0].name == "vm"'
# As a service calls it.
if ! env -i PATH="$PATH" XDG_CACHE_HOME="$XDG_CACHE_HOME" bash nix/agos/evaluate.sh "$work/config" >"$work/out" 2>&1; then
  echo "FAIL without HOME"; head -c 1000 "$work/out"; exit 1
fi
echo "ok   without HOME"
for i in 1 2; do
  packages "[\"tool$i\"]"
  want "an edit ($i)" ".[0].packages == [\"tool$i\"]"
  packages "[$i]"
  refuse "a wrong type ($i)" type_mismatch
done
packages '["tool1"]'
want "back to an old version" '.[0].packages == ["tool1"]'
echo 'fn broken( {' >"$work/config/extra.blood"
refuse "one more file, which is broken" extra.blood
rm "$work/config/extra.blood"
want "without that file" '.[0].packages == ["tool1"]'
# Three parts, and letters that have more than one byte where they end.
# shellcheck disable=SC2016
packages '["ạ${i}ạạạạạạạạạạạạạạạạạạạạ" for i in 0..600]'
want "a long config" '.[0].packages == [range(600) | "ạ\(.)ạạạạạạạạạạạạạạạạạạạạ"]'
# shellcheck disable=SC2016
packages '["${i}-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" for i in 0..1400]'
refuse "a config that is too long" "is the most"
# All problems at once, and for "agos apply" also the machines, so that it can look for more.
cp "$work/before" "$machines"
sed -i 's/open_ports: .*/open_ports: [22]/; s/name: "vm"/name: "V M"/' "$machines"
refuse "a config with two problems (1)" "port 22 must be"
refuse "a config with two problems (2)" 'machine "V M": use 1 to 63'
if evaluate | grep -F '[{'; then echo "FAIL a wrong config prints machines"; exit 1; fi
bash nix/agos/evaluate.sh --with-source "$work/config" >"$work/out"
jq -e '(.problems | length) == 2 and .machines[0].name == "V M"' "$work/out" >"$work/jq" || { echo "FAIL the problems for agos apply"; head -c 1000 "$work/out"; exit 1; }
echo "ok   the problems for agos apply"
# "agos apply" also gets the files, byte for byte.
cp "$work/before" "$machines"
mkdir "$work/config/home"
printf '// "quotes", ạ and \\n, and no new line at the end' >"$work/config/home/extra.blood"
bash nix/agos/evaluate.sh --with-source "$work/config" >"$work/out"
jq -e '.machines[0].name == "vm" and (has("problems") | not) and [.source[].path] == ["home/extra.blood", "machines.blood", "machines_tests.blood", "package.blood"]' "$work/out" >"$work/jq" ||
  { echo "FAIL the files of the config"; head -c 1000 "$work/out"; exit 1; }
for file in machines.blood home/extra.blood; do
  jq -j --arg path "$file" '.source[] | select(.path == $path).text' "$work/out" | cmp - "$work/config/$file" || { echo "FAIL $file is not the same"; exit 1; }
done
echo "ok   the files of the config"

# Only the machine being applied needs to import folders or archives.
sed -i 's/pub fn machines()/priv fn original()/' "$machines"
cat >>"$machines" <<'BLOOD'
pub fn machines() -> Vec<Machine> {
    let local = original()[0].clone()
    let other = local.clone()
    other.name = "other"
    other.home.agents.plugins = [Plugin { name: "demo", archive: .Some(Archive { url: "https://example.com/demo.tar.gz", hash: "" }) }]
    [local, other]
}
BLOOD
AGOS_APPLY_MACHINE=vm bash nix/agos/evaluate.sh --with-source "$work/config" >"$work/out"
jq -e '([.machines[].name] == ["vm"]) and (.others == ["other"]) and (has("problems") | not)' "$work/out" >/dev/null || { echo "FAIL another machine triggers folder imports"; exit 1; }
AGOS_APPLY_MACHINE=other bash nix/agos/evaluate.sh --with-source "$work/config" >"$work/out"
jq -e '.machines[0].home.agents.plugins[0].archive.url == "https://example.com/demo.tar.gz"' "$work/out" >/dev/null
bash nix/agos/evaluate.sh --with-source "$work/config" >"$work/out"
jq -e '[.machines[].name] == ["vm", "other"]' "$work/out" >/dev/null
echo "ok   only import folders for the selected machine"
