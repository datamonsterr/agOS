# Turns one machine from generated/fleet.json into NixOS settings.
# Choices about a machine belong in config/*.blood, not here.
{
  lib,
  pkgs,
  machine,
  ...
}:
let
  package = name: lib.getAttrFromPath (lib.splitString "." name) pkgs;
  bios = machine.boot.Bios or null;
  memory = {
    MemoryMax = "${toString machine.agent_memory_percent}%";
    MemorySwapMax = "1G";
  };
  agos = pkgs.callPackage ./agos { packages = map package machine.packages; };
  box = pkgs.callPackage ../boxes { };
in
{
  environment.etc."agos/version".source = ../version.txt;
  # The updater installs a release only if agos-check passes on it, and goes back if not.
  systemd.services.agos-update = {
    description = "Install the newest agOS release";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # A switch must not stop the update that does it.
    restartIfChanged = false;
    stopIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe agos.update;
    };
  };
  systemd.timers.agos-update = {
    enable = machine.auto_update;
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "10min";
      RandomizedDelaySec = "1min";
    };
  };

  # Throws away the boxes that nobody needs, and after a power cut what is left of them.
  systemd.user.services.agos-box-clean = {
    description = "Throw away old boxes";
    unitConfig.ConditionPathExists = "%h/.local/share/agos-box";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe box} clean";
    };
  };
  systemd.user.timers.agos-box-clean = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnStartupSec = "1s";
      OnUnitActiveSec = "5min";
    };
  };

  networking.hostName = machine.name;
  system.stateVersion = machine.state_version;
  environment.systemPackages = [
    pkgs.blood
    agos.main
    agos.check
    agos.activate
    agos.update
    box
  ]
  ++ map package machine.packages;

  boot.loader = {
    grub = lib.mkIf (bios != null) {
      enable = true;
      device = bios.disk;
      configurationLimit = 20;
    };
    systemd-boot = lib.mkIf (bios == null) {
      enable = true;
      configurationLimit = 20;
      # A new system that does not start three times gives way to the last good one.
      bootCounting.enable = true;
    };
    efi.canTouchEfiVariables = bios == null;
  };
  fileSystems = {
    "/" = {
      device = "/dev/disk/by-label/agos-root";
      fsType = "xfs"; # cheap file copies for worktrees
    };
  }
  // lib.optionalAttrs (bios == null) {
    "/boot" = {
      device = "/dev/disk/by-label/AGOS-BOOT";
      fsType = "vfat";
      options = [ "umask=0077" ];
    };
  };

  # Access: SSH with a key. Agents are root on their own machine.
  services.openssh = {
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      # agos-check tries logins that must fail. Without this, sshd blocks the machine itself after some.
      PerSourcePenaltyExemptList = "127.0.0.1,::1";
    };
  };
  users.mutableUsers = false;
  users.users.agent = {
    isNormalUser = true;
    linger = true; # services go on after logout
    extraGroups = [ "wheel" ];
    openssh.authorizedKeys.keys = machine.ssh_keys;
  };
  security.sudo.wheelNeedsPassword = false;
  # A test machine may have no key and no password.
  users.allowNoPasswordLogin = machine.role == "Test";
  networking.firewall.allowedTCPPorts = machine.open_ports;
  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    trusted-users = [ "agent" ];
  };

  # Programs that are not from nixpkgs, such as npm and pip downloads, find a loader.
  programs.nix-ld.enable = true;
  virtualisation.podman = {
    enable = true;
    dockerCompat = true;
    defaultNetwork.settings.dns_enabled = true;
  };

  # The option manual takes seconds to build, and agents search the modules instead.
  documentation.nixos.enable = false;

  # Nobody is there to wake it or restart it.
  systemd.sleep.settings.Sleep = {
    AllowSuspend = false;
    AllowHibernation = false;
    AllowHybridSleep = false;
    AllowSuspendThenHibernate = false;
  };
  services.logind.settings.Login.HandleLidSwitch = "ignore";
  powerManagement.cpuFreqGovernor = "performance";
  systemd.settings.Manager = {
    DefaultLimitNOFILE = "65536:1048576";
  }
  // lib.optionalAttrs (machine.watchdog_secs > 0) {
    RuntimeWatchdogSec = "${toString machine.watchdog_secs}s";
    RebootWatchdogSec = "2min";
  };
  boot.kernel.sysctl = {
    "kernel.panic" = 10;
    "kernel.panic_on_oops" = 1;
    "fs.inotify.max_user_watches" = 524288;
    "fs.inotify.max_user_instances" = 1024;
    "vm.max_map_count" = 1048576;
  };

  # Agents fill /tmp, so it stays on the disk.
  boot.tmp.useTmpfs = false;
  boot.tmp.cleanOnBoot = true;
  zramSwap.enable = true;
  # A runaway program dies, and SSH lives on. What agents start runs in one of three places: their own
  # programs, containers of root, and Nix builds, where one dead build must not stop the others.
  systemd.slices.user.sliceConfig = memory;
  systemd.slices.machine.sliceConfig = memory;
  systemd.services.nix-daemon.serviceConfig = memory // {
    OOMPolicy = "continue";
  };
}
