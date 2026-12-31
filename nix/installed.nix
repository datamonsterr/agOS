# Both installer bases run on a machine that we have never seen.
{ machine, lib, ... }:
{
  imports = [ ../installer/over_ssh/confirm.nix ];
  system.systemBuilderCommands = lib.mkAfter ''
    echo ${if machine.boot ? Bios then "bios" else "uefi"} >$out/agos/installed
  '';
  hardware = {
    enableRedistributableFirmware = true;
    cpu.intel.updateMicrocode = true;
    cpu.amd.updateMicrocode = true;
  };
  boot.initrd.availableKernelModules = [
    "ahci"
    "ata_piix"
    "nvme"
    "vmd"
    "xhci_pci"
    "ehci_pci"
    "usb_storage"
    "uas"
    "sd_mod"
    "sr_mod"
    "virtio_pci"
    "virtio_blk"
    "virtio_scsi"
    "virtio_net"
    "mmc_block"
    "sdhci_pci"
    "sdhci_acpi"
    "megaraid_sas"
    "mpt3sas"
    "hpsa"
    "igb"
    "e1000e"
    "r8169"
    "igc"
  ];
  fileSystems."/boot" = lib.mkIf (machine.boot ? Bios) {
    device = "/dev/disk/by-label/agos-boot";
    fsType = "ext4";
  };
  # Also works on machines that cannot write EFI variables.
  boot.loader.efi.canTouchEfiVariables = lib.mkForce false;
  boot.loader.timeout = 3;
  networking.useDHCP = true;
  networking.wireless.iwd.enable = true;
  services.timesyncd.enable = true;
  services.getty.autologinUser = "agent";
  services.getty.autologinOnce = true;
  users.users.agent.uid = 1000;
  users.allowNoPasswordLogin = lib.mkForce true;
  environment.localBinInPath = true;
  environment.loginShellInit = ''
    if [ "$(tty)" = /dev/tty1 ] && [ "$USER" = agent ]; then
      agos hello
    fi
  '';
}
