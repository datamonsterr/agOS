# The installer that installer/remote starts in the memory of a machine: kernel, initrd, a squashfs with all that
# a default install copies, and the words for the kernel. The same files for every machine.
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
  # What only its maker may give away is not in our files, as on the stick.
  downloads = import ../../nix/downloads-with-curl.nix { inherit lib pkgs; };
  closure = pkgs.callPackage ../stick/closure.nix { } (lib.attrValues downloads);
  all = closure "agos-remote-paths" ([ toplevel ] ++ packages);
  store =
    pkgs.runCommand "agos-remote.squashfs"
      {
        nativeBuildInputs = [ pkgs.squashfs-tools ];
        __structuredAttrs = true;
        unsafeDiscardReferences.out = true;
      }
      ''
        cp ${all}/registration nix-path-registration
        SOURCE_DATE_EPOCH=0 mksquashfs nix-path-registration $(cat ${all}/store-paths) "$out" \
          -no-hardlinks -keep-as-directory -all-root -b 1048576 -comp zstd -Xcompression-level 15 \
          -processors "$NIX_BUILD_CORES" -root-mode 0755 -no-progress
      '';
in
pkgs.runCommand "agos-remote" { passthru = { inherit live; }; } ''
  mkdir "$out"
  cd "$out"
  ln -s ${toplevel}/kernel kernel
  ln -s ${toplevel}/initrd initrd
  ln -s ${store} store.squashfs
  echo 'init=${toplevel}/init ${toString live.config.boot.kernelParams}' >cmdline
  sha256sum kernel initrd store.squashfs cmdline >SHA256SUMS
''
