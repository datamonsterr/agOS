# A live system like the stick, with only its store on the old disk. Stage 1 moves it to RAM.
{
  config,
  lib,
  pkgs,
  utils,
  agos-install-system,
  bios,
  uefi,
  ...
}:
let
  tools = with pkgs; [
    agos-install-system
    (pkgs.callPackage ../../nix/agos { }).evaluate
    coreutils
    curl
    dosfstools
    e2fsprogs
    efibootmgr
    gnutar
    grub2
    gzip
    iproute2
    jq
    lvm2
    nix
    openssh
    openssl
    python3
    systemd
    tailscale
    util-linux
    xfsprogs
    zstd
  ];
in
{
  system.stateVersion = "26.11";
  system.disableInstallerTools = true;
  documentation.enable = false;
  environment.defaultPackages = [ ];
  environment.systemPackages = tools;
  hardware.enableRedistributableFirmware = true;
  boot.loader.grub.enable = false;
  boot.kernelParams = [
    "boot.panic_on_fail"
    "panic=10"
    "oops=panic"
    "softlockup_panic=1"
    "nmi_watchdog=panic"
    "systemd.gpt_auto=0"
    "rd.systemd.gpt_auto=0"
    "noresume"
    "console=tty0"
    "console=ttyS0,115200"
  ];
  boot.supportedFilesystems = [
    "vfat"
    "ext4"
    "xfs"
    "squashfs"
  ];
  boot.initrd = {
    kernelModules = [
      "loop"
      "overlay"
      "dm-mod"
    ];
    availableKernelModules = [
      "squashfs"
      "ext4"
      "xfs"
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
      "mmc_block"
      "sdhci_pci"
      "sdhci_acpi"
      "megaraid_sas"
      "mpt3sas"
      "hpsa"
    ];
    services.lvm.enable = true;
    systemd = {
      initrdBin = [ config.boot.initrd.systemd.package.util-linux ];
      # Independent of udev, the old disk and the network. Also covers a blocked mount or copy.
      services.early-return = {
        wantedBy = [ "sysinit.target" ];
        before = [ "sysinit.target" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig.ExecStart = "${pkgs.writeShellScript "early-return" ''
          ${pkgs.coreutils}/bin/sleep 180
          echo b >/proc/sysrq-trigger
        ''}";
      };
      services.load-remote = {
        requiredBy = [ "initrd.target" ];
        before = [
          "${utils.escapeSystemdPath "/sysroot/nix/.ro-store"}.mount"
          "initrd-switch-root.target"
        ];
        unitConfig = {
          RequiresMountsFor = "/sysroot";
          OnFailure = "reboot.target";
        };
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = 170;
        };
        path = [
          pkgs.coreutils
          config.boot.initrd.systemd.package.util-linux
          pkgs.lvm2
        ];
        script = builtins.readFile ./load.sh;
      };
    };
  };
  fileSystems = {
    "/" = {
      fsType = "tmpfs";
      options = [
        "mode=0755"
        "size=90%"
      ];
    };
    "/nix/.ro-store" = {
      fsType = "squashfs";
      device = "/sysroot/.agos-remote/store.squashfs";
      options = [
        "loop"
        "threads=multi"
      ];
      neededForBoot = true;
    };
    "/nix/.rw-store" = {
      fsType = "tmpfs";
      options = [ "mode=0755" ];
      neededForBoot = true;
    };
    "/nix/store".overlay = {
      lowerdir = [ "/nix/.ro-store" ];
      upperdir = "/nix/.rw-store/store";
      workdir = "/nix/.rw-store/work";
    };
  };

  networking.useNetworkd = true;
  networking.useDHCP = true;
  systemd.network.wait-online.enable = false;
  nix.settings.experimental-features = [ "nix-command" ];
  services.openssh = {
    enable = true;
    generateHostKeys = false;
    hostKeys = [
      {
        path = "/etc/ssh/ssh_host_ed25519_key";
        type = "ed25519";
      }
    ];
    settings = {
      AllowUsers = [ "root" ];
      PermitRootLogin = "prohibit-password";
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
    };
  };
  users.allowNoPasswordLogin = true;
  systemd.services.sshd = {
    requires = [ "agos-adopt.service" ];
    after = [ "agos-adopt.service" ];
  };
  systemd.services.agos-return = {
    wantedBy = [ "sysinit.target" ];
    before = [ "sysinit.target" ];
    unitConfig = {
      DefaultDependencies = false;
      ConditionKernelCommandLine = "!agos.recovery";
    };
    serviceConfig = {
      Restart = "on-failure";
      OOMScoreAdjust = -1000;
    };
    path = [ pkgs.coreutils ];
    script = builtins.readFile ./return.sh;
  };
  systemd.services.agos-adopt = {
    wantedBy = [ "multi-user.target" ];
    after = [
      "local-fs.target"
      "systemd-udev-settle.service"
    ];
    wants = [ "systemd-udev-settle.service" ];
    path = tools;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      WorkingDirectory = "/.agos-remote";
    };
    script = ''
      umask 077
      tar -xf state.tar
      ln -s ${uefi} uefi
      ln -s ${bios} bios
      nix-store --load-db </nix/store/nix-path-registration
      python3 -B live.py adopt
    '';
  };
  systemd.services.agos-tailnet = {
    wantedBy = [ "multi-user.target" ];
    requires = [ "agos-adopt.service" ];
    after = [ "agos-adopt.service" ];
    unitConfig.ConditionPathExists = "/run/agos-tailnet/tailscaled.state";
    serviceConfig = {
      ExecStart = "${pkgs.tailscale}/bin/tailscaled --state=/run/agos-tailnet/tailscaled.state --statedir=/run/agos-tailnet --tun=userspace-networking --no-logs-no-support";
      Restart = "on-failure";
      StandardOutput = "null";
      StandardError = "null";
    };
  };
}
