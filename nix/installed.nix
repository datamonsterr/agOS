# Both installer bases run on a machine that we have never seen.
{
  config,
  machine,
  lib,
  ...
}:
{
  imports = [
    ./installer-hardware.nix
    ../installer/over_ssh/confirm.nix
  ];
  system.systemBuilderCommands = lib.mkAfter ''
    echo ${if machine.boot ? Bios then "bios" else "uefi"} >$out/agos/installed
  '';
  fileSystems."/boot" = lib.mkIf (machine.boot ? Bios) {
    device = "/dev/disk/by-label/agos-boot";
    fsType = "ext4";
  };
  # Also works on machines that cannot write EFI variables.
  boot.loader.efi.canTouchEfiVariables = lib.mkForce false;
  boot.loader.timeout = 3;
  # It would wait for a person on the console. Without it, the start goes on, and SSH answers.
  systemd.enableEmergencyMode = false;
  networking.useDHCP = true;
  networking.wireless.iwd.enable = true;
  services.timesyncd.enable = true;
  # Also after "exit". There is no password, so a question for one would lock the console.
  services.getty.autologinUser = "agent";
  # For the boot menu, which adds the version. This name is in the initrd too: with a version there, each
  # release would write a new one into /boot.
  system.nixos.distroName = "agOS";
  system.nixos.extraOSReleaseArgs.PRETTY_NAME = "agOS";
  services.getty.greetingLine = "<<< agOS ${config.system.nixos.label} (\\m) - \\l >>>";
  services.getty.helpLine = lib.mkForce "";
  users.users.agent.uid = 1000;
  users.allowNoPasswordLogin = lib.mkForce true;
  environment.localBinInPath = true;
  environment.loginShellInit = ''
    if [ "$(tty)" = /dev/tty1 ] && [ "$USER" = agent ]; then
      agos hello
    fi
  '';
}
