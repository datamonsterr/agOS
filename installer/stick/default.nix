# The image for a USB stick, see system.nix. It has all that a default install copies, except what only
# its maker may give away and a few big programs.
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
  # A release on GitHub takes no file over 2 GB, and "dev/stick" fails above it. So the machine downloads the
  # biggest programs that the stick itself does not need, and what few projects need at once.
  tooBig = [
    "bun"
    "codex"
    "opencode"
    "ruff"
    "typescript"
  ];
  package = name: map (o: pkgs.${name}.${o}) pkgs.${name}.meta.outputsToInstall;
  packages = lib.concatMap package (
    lib.filter (name: !downloads ? ${name} && !lib.elem name tooBig) names
  );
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
  installer = pkgs.writeShellApplication {
    name = "agos-installer";
    runtimeInputs = with pkgs; [
      agos-install-system
      dosfstools
      e2fsprogs
      efibootmgr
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
      inherit packages installer;
      bases = [ agos-install-system ];
      forbidden = lib.attrValues downloads;
    };
    modules = [
      { nixpkgs.pkgs = pkgs; }
      ./system.nix
    ];
  };
in
live.config.system.build.stick // { inherit live packages; }
