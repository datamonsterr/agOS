# The same three files for every PC. The small archive of answers and scripts travels separately.
{
  lib,
  pkgs,
  core,
  agos-install-system,
  packages,
  bios,
  uefi,
}:
let
  live = import "${core}/nixos/lib/eval-config.nix" {
    inherit lib;
    system = null;
    specialArgs = { inherit agos-install-system bios uefi; };
    modules = [
      { nixpkgs.pkgs = pkgs; }
      ./system.nix
    ];
  };
  inherit (live.config.system.build) toplevel;
  closure = pkgs.closureInfo { rootPaths = [ toplevel ] ++ packages; };
  store =
    pkgs.runCommand "agos-remote.squashfs"
      {
        nativeBuildInputs = [ pkgs.squashfs-tools ];
        __structuredAttrs = true;
        unsafeDiscardReferences.out = true;
      }
      ''
        cp ${closure}/registration nix-path-registration
        SOURCE_DATE_EPOCH=0 mksquashfs nix-path-registration $(cat ${closure}/store-paths) "$out" \
          -no-hardlinks -keep-as-directory -all-root -b 1048576 -comp zstd -Xcompression-level 8 \
          -processors "$NIX_BUILD_CORES" -root-mode 0755 -no-progress
      '';
in
pkgs.runCommand "agos-remote" { } ''
  mkdir "$out"
  cd "$out"
  ln -s ${toplevel}/kernel kernel
  ln -s ${toplevel}/initrd initrd
  ln -s ${store} store.squashfs
  echo 'init=${toplevel}/init ${toString live.config.boot.kernelParams}' >cmdline
  sha256sum kernel initrd store.squashfs cmdline >SHA256SUMS
''
