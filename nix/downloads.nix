# Programs that only their maker may give away, so they are not in the official cache and not in our
# releases. Each is a single file. Nix downloads it on the machine, and takes only the file with this hash.
{ lib }:
lib.mapAttrs (
  name: d:
  import <nix/fetchurl.nix> {
    name = "${name}-${d.version}";
    inherit (d) url hash;
    executable = true;
  }
  // {
    inherit (d) program;
  }
) (lib.importJSON ./downloads.json)
