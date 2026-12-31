# What dev/vm adds to the "vm" machine. It never goes on a real machine.
{
  lib,
  pkgs,
  modulesPath,
  nixpkgsPath,
  ...
}:
let
  keys = import "${nixpkgsPath}/nixos/tests/ssh-keys.nix" pkgs;
in
{
  imports = [ (modulesPath + "/virtualisation/qemu-vm.nix") ];
  virtualisation = {
    graphics = false;
    cores = 4;
    memorySize = 2048;
    diskSize = 8192;
    # The VM reads the store of the host, so a new system is there without a copy. What the VM adds
    # itself goes on its own disk.
    writableStore = true;
    writableStoreUseTmpfs = false;
  };
  # A public test key. It is safe here: dev/vm opens the SSH port only to the host itself.
  users.users.agent.openssh.authorizedKeys.keys = [ keys.snakeOilEd25519PublicKey ];
  system.build.testKey = keys.snakeOilEd25519PrivateKey;
  # QEMU starts the kernel itself, and the disk has no place for GRUB. Its menu is still written.
  boot.loader.grub.device = lib.mkOverride 5 "nodev";
}
