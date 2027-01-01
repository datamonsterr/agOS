# The paths that some packages need, in the format of "nix-store --load-db", without the forbidden ones. Not
# closureInfo of nixpkgs: for a recipe it also takes what the recipe makes. So Claude Code would be on the
# stick, and its license does not allow that.
{
  jq,
  lib,
  runCommand,
}:
forbidden: name: roots:
assert lib.assertMsg (lib.all (
  d: d.builder != "builtin:fetchurl"
) forbidden) "${name}: Nix's own download can hang a build, see nix/downloads-with-curl.nix";
runCommand name
  {
    __structuredAttrs = true;
    exportReferencesGraph.closure = roots;
    nativeBuildInputs = [ jq ];
    # For a recipe, Nix looks at what it makes, and stops when that is not here. So these are inputs: whoever
    # builds the image downloads them, and then this leaves them out.
    forbidden = map (d: "${d}") forbidden;
  }
  ''
    mkdir $out
    jq -r '.forbidden as $no | .closure | sort_by(.path)[] | select(.path | IN($no[]) | not) | .path' \
      "$NIX_ATTRS_JSON_FILE" >$out/store-paths
    jq -r '.forbidden as $no | .closure | sort_by(.path)[] | select(.path | IN($no[]) | not)
      | (.path, .narHash, .narSize, "", (.references | length), .references[])' "$NIX_ATTRS_JSON_FILE" >$out/registration
  ''
