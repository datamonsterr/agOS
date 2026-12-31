# What a computer that we have never seen needs to start. The stick and the machines that it installs have
# the same list: what the stick can see, the new machine can start from.
{
  # All that NixOS puts on its own installer, with the firmware that may be given away.
  hardware.enableAllHardware = true;
  hardware.cpu.intel.updateMicrocode = true;
  hardware.cpu.amd.updateMicrocode = true;
  # And what is not in that list. Each one is in the kernel of this version, or the build fails.
  boot.initrd.availableKernelModules = [
    # Disks behind Intel VMD, which many laptops have turned on.
    "vmd"
    # Servers: RAID cards and SAS.
    "3w-sas"
    "aacraid"
    "aic94xx"
    "isci"
    "megaraid_mbox"
    "megaraid_sas"
    "mpi3mr"
    "mpt3sas"
    "mptsas"
    "mvsas"
    "mvumi"
    "pm80xx"
    "smartpqi"
    "stex"
    # Virtual machines.
    "vmw_pvscsi"
    "xen-blkfront"
    "xen-scsifront"
    # Flash that is part of the board, and card readers.
    "mmc_block"
    "rtsx_pci_sdmmc"
    "rtsx_usb_sdmmc"
    "sdhci_acpi"
    "ufshcd-pci"
    # Old SATA and IDE controllers.
    "acard-ahci"
    "ata_generic"
    "pata_acpi"
    "pata_atp867x"
    "pata_cmd640"
    "pata_cmd64x"
    "pata_cypress"
    "pata_legacy"
    "pata_ninja32"
    "pata_ns87415"
    "pata_opti"
    "pata_optidma"
    "pata_pdc202xx_old"
    "pata_piccolo"
    "pata_radisys"
    "pata_rdc"
    "pata_sch"
    "pdc_adma"
    "sata_mv"
    # Disks on USB, and a keyboard for the console.
    "ehci_pci"
    "ohci_pci"
    "uhci_hcd"
    "usb_storage"
    "usbhid"
    "xhci_pci"
  ];
}
