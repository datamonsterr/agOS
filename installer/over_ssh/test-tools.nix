# A stock image with GRUB for both firmware types. cloud-init reads only the seed made by the test.
{ pkgs }:
let
  image = pkgs.fetchurl {
    url = "https://cloud-images.ubuntu.com/releases/noble/release-20261213/ubuntu-24.04-server-cloudimg-amd64.img";
    sha256 = "ce8aacfc51dca2628edf87901336f21d0443bb9961d8523e727f33d76c2c77e2";
  };
  # The old Linux gets it as from its maker, because Ubuntu has no package.
  tailscale = pkgs.fetchurl {
    url = "https://pkgs.tailscale.com/stable/tailscale_1.106.6_amd64.tgz";
    sha256 = "c5913f5e0ffe507759df6bdc318c6668b808dd798dd48ccdb085403c3b702eb7";
  };
in
pkgs.linkFarm "agos-remote-test-tools" {
  inherit image tailscale;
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
        gnutar
        headscale
        zstd
      ];
    }
  }/bin";
}
