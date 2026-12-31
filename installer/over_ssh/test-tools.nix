# A stock image with GRUB for both firmware types. cloud-init reads only the seed made by the test.
{ pkgs }:
let
  image = pkgs.fetchurl {
    url = "https://cloud-images.ubuntu.com/releases/noble/release-20261213/ubuntu-24.04-server-cloudimg-amd64.img";
    sha256 = "ce8aacfc51dca2628edf87901336f21d0443bb9961d8523e727f33d76c2c77e2";
  };
in
pkgs.linkFarm "agos-remote-test-tools" {
  inherit image;
  firmware = pkgs.OVMF.firmware;
  variables = pkgs.OVMF.variables;
  bin = "${
    pkgs.buildEnv {
      name = "agos-remote-test-bin";
      paths = with pkgs; [
        qemu_kvm
        openssh
        python3
        xorriso
        coreutils
        util-linux
      ];
    }
  }/bin";
}
