# What dev/vm adds to the "vm" machine. It never goes on a real machine.
{
  config,
  lib,
  pkgs,
  modulesPath,
  nixpkgsPath,
  ...
}:
let
  # curl gets them here, and not Nix itself: that hangs now and then while it also copies from the cache, see
  # agos/apply.sh. The name and the hash are the same, so it is the same file in the store.
  downloads = lib.mapAttrs (
    name: d:
    let
      file = pkgs.fetchurl {
        inherit (d) name url;
        hash = d.outputHash;
        executable = true;
      };
    in
    assert lib.assertMsg (file.outPath == d.outPath) "${name}: not the path of a machine";
    file
  ) (import ./downloads.nix { inherit lib; });
  keys = import "${nixpkgsPath}/nixos/tests/ssh-keys.nix" pkgs;
  # For the releases that dev/tests/update.sh makes.
  releaseKey = pkgs.runCommand "test-release-key" { nativeBuildInputs = [ pkgs.nix ]; } ''
    mkdir $out
    export HOME=$PWD NIX_CONFIG="extra-experimental-features = nix-command"
    nix key generate-secret --key-name agos-test-1 >$out/secret
    nix key convert-secret-to-public <$out/secret >$out/public
  '';
in
{
  imports = [ (modulesPath + "/virtualisation/qemu-vm.nix") ];
  virtualisation = {
    graphics = false;
    cores = 4;
    memorySize = 2048;
    diskSize = 8192;
    # The VM reads the store of the host, so a new system is there without a copy. What the VM adds
    # itself goes on its own disk.
    writableStore = true;
    writableStoreUseTmpfs = false;
    # Ready in the VM, so that the tests measure agOS and not the network: the tools of the config, and
    # what dev/tests/compose.sh adds. Not "figlet", because a test downloads it.
    additionalPaths = lib.concatMap (
      name:
      if downloads ? ${name} then
        [ downloads.${name} ]
      else
        map (o: pkgs.${name}.${o}) pkgs.${name}.meta.outputsToInstall
    ) ([ "hello" ] ++ lib.concatMap (m: m.packages) (lib.importJSON ../generated/fleet.json));
  };
  # A public test key. It is safe here: dev/vm opens the SSH port only to the host itself.
  # QEMU gives everything from this computer one address. A few early tries during a start, and SSH would
  # refuse all of it for a while.
  services.openssh.settings.PerSourcePenalties = "no";
  # A real machine does refuse. dev/tests/guard.sh asks for that in this file, and an option wins over the settings.
  # Not with "Include": agos apply takes no such sshd_config.
  systemd.services.sshd.serviceConfig = {
    EnvironmentFile = "-/var/lib/agos-test/sshd";
    ExecStart = lib.mkForce "${lib.getExe' config.services.openssh.package "sshd"} -D -f /etc/ssh/sshd_config $OPTIONS";
  };
  users.users.agent.openssh.authorizedKeys.keys = [ keys.snakeOilEd25519PublicKey ];
  environment.etc."agos/release.pub".source = "${releaseKey}/public";
  system.build.releaseKey = releaseKey;
  system.build.testKey = keys.snakeOilEd25519PrivateKey;
  # For a change that replaces the key.
  system.build.otherKey = keys.snakeOilPrivateKey;
  system.build.otherPublicKey = keys.snakeOilPublicKey;
  # QEMU starts the kernel itself, and the disk has no place for GRUB. Its menu is still written.
  boot.loader.grub.device = lib.mkOverride 5 "nodev";
}
