# Parts of NixOS that real machines need later. Only for the test that our core still has them.
{ lib, ... }:
{
  boot.loader.grub.enable = lib.mkForce false;
  boot.loader.systemd-boot.enable = lib.mkForce true;
  hardware = {
    enableRedistributableFirmware = true;
    nvidia.open = false;
    nvidia-container-toolkit.enable = true;
  };
  networking = {
    useNetworkd = true;
    wireless.iwd.enable = true;
  };
  services = {
    tailscale.enable = true;
    userborn.enable = true;
    xserver.videoDrivers = [ "nvidia" ];
  };
  system.etc.overlay.enable = true;
}
