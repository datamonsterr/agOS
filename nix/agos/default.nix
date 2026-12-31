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
  diffutils,
  findutils,
  gawk,
  gnugrep,
  gnused,
  gnutar,
  iproute2,
  iptables,
  jq,
  nix,
  openssh,
  podman,
  systemd,
  util-linux,
  zstd,
  blood,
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
  helloScreen = writeShellApplication {
    name = "agos-hello";
    runtimeInputs = [
      coreutils
      gawk
      gnugrep
      iproute2
      jq
      systemd
    ];
    text = builtins.readFile ./hello.sh;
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
      iproute2
      openssh
      systemd
      util-linux
    ];
    runtimeEnv = {
      FOREIGN = foreign;
      SHELL_ROOT = busybox-sandbox-shell;
    };
    text = builtins.readFile ./check.sh;
  };
  apply = writeShellApplication {
    name = "agos-apply";
    runtimeInputs = [
      activate
      evaluate
      coreutils
      findutils
      nix
      util-linux
    ];
    text = builtins.readFile ./apply.sh;
  };
  evaluate = writeShellApplication {
    name = "agos-evaluate";
    runtimeInputs = [
      blood
      coreutils
      findutils
      gnutar
      jq
      util-linux
    ];
    # Without its tests: Blood would compile them at each change of a config.
    runtimeEnv.SCHEMA = lib.cleanSourceWith {
      src = ../../schema;
      filter = path: _: lib.hasSuffix ".blood" path && !lib.hasSuffix "_tests.blood" path;
    };
    text = builtins.readFile ./evaluate.sh;
  };
  undo = writeShellApplication {
    name = "agos-undo";
    runtimeInputs = [ activate ];
    text = builtins.readFile ./undo.sh;
  };
  search = writeShellApplication {
    name = "agos-search";
    runtimeInputs = [
      coreutils
      gawk
      gnugrep
      gnused
    ];
    text = builtins.readFile ./search.sh;
  };
  activate = writeShellApplication {
    name = "agos-activate";
    runtimeInputs = [
      coreutils
      diffutils
      findutils
      gnugrep
      iptables
      nix
      systemd
      util-linux
    ];
    text = builtins.readFile ./activate.sh;
  };
  update = writeShellApplication {
    name = "agos-update";
    runtimeInputs = [
      coreutils
      curl
      gnutar
      nix
      zstd
    ];
    text = builtins.readFile ./update.sh;
  };
}
