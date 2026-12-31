# The paths that these need, in the format of "nix-store --load-db". Not closureInfo of nixpkgs: for a
# recipe it also takes what the recipe makes. So Claude Code would be in our files, and its license does
# not allow that.
{ pkgs }:
let
  downloads = pkgs.lib.attrValues (import ../nix/downloads.nix { inherit (pkgs) lib; });
in
name: roots:
pkgs.runCommand name
  {
    __structuredAttrs = true;
    exportReferencesGraph.closure = roots;
    nativeBuildInputs = [ pkgs.jq ];
    # Nix wants to have what the recipes make before it can say what belongs together.
    forbidden = downloads;
  }
  ''
    mkdir $out
    jq -r '.forbidden as $no | .closure | sort_by(.path)[] | select(.path | IN($no[]) | not) | .path' \
      "$NIX_ATTRS_JSON_FILE" >$out/store-paths
    jq -r '.forbidden as $no | .closure | sort_by(.path)[] | select(.path | IN($no[]) | not)
      | (.path, .narHash, .narSize, "", (.references | length), .references[])' "$NIX_ATTRS_JSON_FILE" >$out/registration
  ''
