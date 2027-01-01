# The system in memory. Like the one on the stick, but without a page: installer/remote uses it over SSH.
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
  python = lib.getExe pkgs.python3;
  installer = "/.agos-remote/program/live.py";
in
{
  # The same drivers as in the machines that it installs.
  imports = [ ../../nix/installer-hardware.nix ];
  system.stateVersion = "26.11";
  system.nixos.distroName = "agOS";
  system.disableInstallerTools = true;
  documentation.enable = false;
  environment.defaultPackages = [ ];
  environment.systemPackages = [
    agos-install-system
    (pkgs.callPackage ../../nix/agos { }).evaluate
  ]
  ++ (with pkgs; [
    blood
    curl
    dhcpcd
    dosfstools
    e2fsprogs
    efibootmgr
    gnutar
    grub2
    gzip
    jq
    lvm2
    openssl
    python3
    tailscale
    xfsprogs
    zstd
  ]);
  # What a program from outside of Nix starts with, for early.sh.
  environment.etc."agos-loader".source = "${pkgs.nix-ld}/libexec/nix-ld";
  environment.etc."agos-installer.json".text = builtins.toJSON { inherit bios uefi; };

  boot.loader.grub.enable = false;
  boot.kernelParams = [
    # A kernel that stops becomes a restart, and that is the old Linux.
    "panic=10"
    "boot.panic_on_fail"
    "oops=panic"
    "softlockup_panic=1"
    "nmi_watchdog=panic"
    # Its disk is only for the installer. Nothing mounts it or wakes up from it.
    "systemd.gpt_auto=0"
    "rd.systemd.gpt_auto=0"
    "noresume"
    "console=ttyS0,115200"
    "console=tty0"
  ];
  systemd.settings.Manager.RuntimeWatchdogSec = "60s";
  # A laptop with a closed lid is a server here. Asleep, it could not go back to the old Linux.
  services.logind.settings.Login.HandleLidSwitch = "ignore";
  systemd.sleep.settings.Sleep = {
    AllowSuspend = false;
    AllowHibernation = false;
    AllowHybridSleep = false;
    AllowSuspendThenHibernate = false;
  };
  systemd.enableEmergencyMode = false;
  boot.supportedFilesystems = [
    "vfat"
    "ext4"
    "xfs"
  ];
  services.lvm.enable = true;
  # By itself, udev would open the volumes of the old disk again while we erase them.
  environment.etc."lvm/lvm.conf".text = "global/event_activation = 0";

  boot.initrd = {
    kernelModules = [
      "loop"
      "overlay"
      "squashfs"
      "dm-mod"
      "ext4"
      "xfs"
    ];
    services.lvm.enable = true;
    systemd = {
      services.early-return = {
        description = "Restart into the old Linux when this start takes too long";
        wantedBy = [ "sysinit.target" ];
        before = [ "sysinit.target" ];
        unitConfig.DefaultDependencies = false;
        script = ''
          sleep 400
          echo b >/proc/sysrq-trigger
        '';
      };
      services.load-installer = {
        description = "Copy the installer into memory";
        requiredBy = [ "initrd-fs.target" ];
        before = [ "${utils.escapeSystemdPath "/sysroot/nix/.ro-store"}.mount" ];
        requires = [ "sysroot.mount" ];
        after = [ "sysroot.mount" ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = 390;
        };
        path = [
          pkgs.coreutils
          pkgs.util-linux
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
        "size=95%"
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
      options = [
        "mode=0755"
        "size=95%"
      ];
      neededForBoot = true;
    };
    "/nix/store".overlay = {
      lowerdir = [ "/nix/.ro-store" ];
      upperdir = "/nix/.rw-store/store";
      workdir = "/nix/.rw-store/work";
    };
  };

  # For somebody who stands in front of it.
  services.getty = {
    greetingLine = "The agOS installer runs in memory. Do not turn this machine off. ssh root@\\n shows more, in /.agos-remote/log";
    helpLine = lib.mkForce "";
  };

  # It would write the clock of the computer, which the old Linux can keep in local time.
  services.timesyncd.enable = false;
  networking.useNetworkd = true;
  # The program writes the settings of the network, with the words of the old Linux for the DHCP server.
  networking.useDHCP = false;
  systemd.network.wait-online.enable = false;
  networking.firewall.enable = false;
  nix.settings.experimental-features = [ "nix-command" ];
  # The servers for agents are not from nixpkgs, and their installers run them once.
  programs.nix-ld.enable = true;
  users.users.agent = {
    isNormalUser = true;
    uid = 1000;
  };
  users.allowNoPasswordLogin = true;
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
      # The owner's computer also asks for the users of the other systems, to see which one answers. That must not
      # lock it out: "go back" would not arrive.
      PerSourcePenalties = "no";
      # A lost connection must end what it started, or the way back would wait.
      ClientAliveInterval = 10;
      ClientAliveCountMax = 3;
    };
  };

  # As for agos-adopt.
  systemd.services.sshd.unitConfig.StartLimitAction = "reboot";

  systemd.services.agos-return = {
    description = "Restart into the old Linux when nobody is here";
    wantedBy = [ "sysinit.target" ];
    before = [ "sysinit.target" ];
    unitConfig = {
      DefaultDependencies = false;
      # Then there is no old Linux any more.
      ConditionKernelCommandLine = "!agos.recovery";
    };
    serviceConfig = {
      Restart = "on-failure";
      OOMScoreAdjust = -1000;
    };
    script = builtins.readFile ./return.sh;
  };
  systemd.services.agos-adopt = {
    description = "Take the identity of this machine";
    wantedBy = [ "multi-user.target" ];
    requiredBy = [
      "sshd.service"
      "systemd-networkd.service"
    ];
    before = [
      "sshd.service"
      "systemd-networkd.service"
      "agos-tailnet.service"
    ];
    after = [ "systemd-udevd.service" ];
    unitConfig = {
      DefaultDependencies = false;
      # Without it, nobody can log in. The next start is the old Linux, or this installer once more.
      FailureAction = "reboot";
    };
    path = [ "/run/current-system/sw" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      umask 077
      cd /.agos-remote
      tar -xf state.tar
      nix-store --load-db </nix/store/nix-path-registration
      exec ${python} -B ${installer} adopt
    '';
  };
  systemd.services.agos-tailnet = {
    description = "The tailnet, as this machine";
    wantedBy = [ "multi-user.target" ];
    after = [ "agos-adopt.service" ];
    unitConfig.ConditionPathExists = "/run/agos-tailnet/tailscaled.state";
    # Its lines can have links for a sign-in.
    serviceConfig = {
      ExecStart = "${pkgs.tailscale}/bin/tailscaled --state=/run/agos-tailnet/tailscaled.state --statedir=/run/agos-tailnet --tun=userspace-networking --no-logs-no-support";
      Restart = "on-failure";
      StandardOutput = "null";
      StandardError = "null";
      RuntimeDirectory = "tailscale";
    };
  };
}
