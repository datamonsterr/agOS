# The image for a USB stick, see system.nix. It bundles every open-source tool and coding agent in
# the default install so disk installation runs offline in under 60 seconds. License-restricted
# maker binaries (claude, agy, copilot, goat2) are fetched on first boot.
{
  lib,
  pkgs,
  core,
  agos-install-system,
  uefi,
}:
let
  downloads = import ../../nix/downloads-with-curl.nix { inherit lib pkgs; };
  items = lib.concatMap (group: group.items) (lib.importJSON ../bundle.json);
  names = lib.unique (lib.concatMap (item: item.packages) (lib.filter (item: item.default) items));
  package = name: map (o: pkgs.${name}.${o}) pkgs.${name}.meta.outputsToInstall;
  packages = lib.concatMap package (lib.filter (name: !downloads ? ${name}) names);
  program = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./ui
      (lib.fileset.fileFilter (f: f.hasExt "py" && !lib.hasPrefix "test_" f.name) ./.)
    ];
  };
  # What config.py needs beside it, and the quick choices of the page.
  config = pkgs.linkFarm "agos-installer-config" {
    "config.py" = ../config.py;
    "bundle.json" = ../bundle.json;
    "presets.json" = ../presets.json;
    schema = lib.fileset.toSource {
      root = ../../schema;
      fileset = lib.fileset.fileFilter (
        f: f.hasExt "blood" && !lib.hasSuffix "_tests.blood" f.name
      ) ../../schema;
    };
  };
  imageWriter =
    pkgs.runCommand "agos-image-write"
      {
        nativeBuildInputs = [ pkgs.gcc ];
        buildInputs = [
          pkgs.zstd
          pkgs.xxhash
        ];
      }
      ''
        mkdir -p $out/bin
        gcc -O2 -Wall -Wextra -pthread ${./image-write.c} -lzstd -lxxhash -o $out/bin/agos-image-write
      '';
  installer = pkgs.writeShellApplication {
    name = "agos-installer";
    runtimeInputs = with pkgs; [
      agos-install-system
      b3sum
      dosfstools
      e2fsprogs
      efibootmgr
      imageWriter
      iproute2
      openssh
      systemd
      util-linux
      xfsprogs
    ];
    runtimeEnv = {
      AGOS_INSTALLER = config;
      AGOS_BASE = uefi;
      AGOS_ZONES = "${pkgs.tzdata}/share/zoneinfo/zone.tab";
      SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    };
    text = "exec ${lib.getExe pkgs.python3} -B ${program} \"$@\"";
  };
  live = import "${core}/nixos/lib/eval-config.nix" {
    inherit lib;
    system = null;
    specialArgs = {
      inherit packages installer imageWriter;
      bases = [ agos-install-system ];
      forbidden = lib.attrValues downloads;
    };
    modules = [
      { nixpkgs.pkgs = pkgs; }
      ./system.nix
    ];
  };
in
live.config.system.build.stick // { inherit live packages imageWriter; }
