{
  writeShellApplication,
  callPackage,
  coreutils,
  findutils,
  grub2,
  jq,
  nix,
  nixos-enter,
  nixos-install,
  util-linux,
  uefi,
  bios,
}:
writeShellApplication {
  name = "agos-install-system";
  runtimeInputs = [
    (callPackage ../nix/agos { }).evaluate
    coreutils
    findutils
    grub2
    jq
    nix
    nixos-enter
    nixos-install
    util-linux
  ];
  runtimeEnv = {
    UEFI = uefi;
    BIOS = bios;
  };
  text = builtins.readFile ./install-system.sh;
}
