# The firmware for the parts of a PC: network, Wi-Fi, Bluetooth, sound and graphics. Without the folders for
# phones, network switches and server boards, it takes 420 MB and not 790, on each machine and on the stick.
{ lib, pkgs, ... }:
let
  for-pcs =
    pkgs.runCommand "linux-firmware-for-pcs"
      {
        passthru.compressFirmware = false;
        # Not even a link to the whole package.
        allowedReferences = [ ];
      }
      ''
        mkdir -p $out/lib
        cp -r --no-preserve=mode ${pkgs.compressFirmwareZstd pkgs.linux-firmware}/lib/firmware $out/lib/
        cd $out/lib/firmware
        rm -r dpaa2 mellanox mrvl/prestera qcom
        find . -xtype l -delete
        # What a removed folder was for would fail in silence, so look for some that a PC needs.
        for part in amdgpu ath11k brcm i915 iwlwifi-* mediatek mrvl nvidia rtl_nic rtw89; do test -e $part || exit 1; done
      '';
in
{
  hardware.firmware = lib.mkForce [
    for-pcs
    pkgs.alsa-firmware
    pkgs.ipw2200-firmware
    pkgs.rt5677-firmware
    pkgs.rtl8192su-firmware
    pkgs.rtl8761b-firmware
    pkgs.sof-firmware
    pkgs.wireless-regdb
    pkgs.zd1211fw
  ];
}
