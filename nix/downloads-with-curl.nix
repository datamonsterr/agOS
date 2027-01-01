# The same files as downloads.nix, for a computer that builds: curl gets them, and not Nix itself. That one hangs now
# and then while it also copies from the cache, see agos/apply.sh. The name and the hash are the same, so it is the
# same file in the store.
{ lib, pkgs }:
lib.mapAttrs (
  name: d:
  if d ? outputHash then
    let
      file = pkgs.fetchurl {
        inherit (d) name url;
        hash = d.outputHash;
        executable = true;
      };
    in
    assert lib.assertMsg (file.outPath == d.outPath) "${name}: not the path of a machine";
    file
  else
    d
) (import ./downloads.nix { inherit lib pkgs; })
