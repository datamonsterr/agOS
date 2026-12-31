# The agos-* commands on each machine.
{
  lib,
  writeShellApplication,
  runCommand,
  patchelf,
  hello,
  busybox-sandbox-shell,
  coreutils,
  curl,
  gnugrep,
  gnused,
  jq,
  nix,
  openssh,
  podman,
  systemd,
  util-linux,
  packages,
}:
let
  # A program built for a normal Linux, which only starts with nix-ld.
  foreign = runCommand "foreign-program" { nativeBuildInputs = [ patchelf ]; } ''
    install -m 755 ${lib.getExe hello} $out
    patchelf --remove-rpath --set-interpreter /lib64/ld-linux-x86-64.so.2 $out
  '';
in
rec {
  main = writeShellApplication {
    name = "agos";
    runtimeInputs = [
      coreutils
      gnused
    ];
    text = builtins.readFile ./agos.sh;
  };
  check = writeShellApplication {
    name = "agos-check";
    # The checks are called by name.
    excludeShellChecks = [ "SC2329" ];
    # Not the tools it looks for: those must come from the agent's own PATH.
    runtimeInputs = [
      coreutils
      gnugrep
      gnused
      openssh
      systemd
      util-linux
    ];
    runtimeEnv = {
      FOREIGN = foreign;
      SHELL_ROOT = busybox-sandbox-shell;
      TOOLS = lib.concatStringsSep " " (map (p: baseNameOf (lib.getExe p)) packages);
    };
    text = builtins.readFile ./check.sh;
  };
  activate = writeShellApplication {
    name = "agos-activate";
    runtimeInputs = [
      coreutils
      nix
      systemd
      util-linux
    ];
    text = builtins.readFile ./activate.sh;
  };
  update = writeShellApplication {
    name = "agos-update";
    runtimeInputs = [
      activate
      coreutils
      curl
      jq
      nix
    ];
    text = builtins.readFile ./update.sh;
  };
}
