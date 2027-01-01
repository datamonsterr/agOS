# The agos-* commands on each machine.
{
  lib,
  writeScriptBin,
  writeShellApplication,
  runCommand,
  patchelf,
  busybox-sandbox-shell,
  coreutils,
  curl,
  findutils,
  gawk,
  gnugrep,
  gnused,
  gnutar,
  iproute2,
  iptables,
  iputils,
  jq,
  kmod,
  nix,
  openssh,
  podman,
  python3,
  systemd,
  util-linux,
  zstd,
  blood,
}:
let
  # A program built for a normal Linux, which only starts with nix-ld. It is C++, like many from npm and pip.
  foreign = runCommand "foreign-program" { nativeBuildInputs = [ patchelf ]; } ''
    install -m 755 ${lib.getExe patchelf} $out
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
      iptables
      openssh
      systemd
      util-linux
      watchdog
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
      guard
      coreutils
      findutils
      nix
      python3
      util-linux
    ];
    runtimeEnv.HOME_FOLDERS = "${./folders.py}";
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
    # Blood reads the schema on each apply. Its own tests run in dev/check.
    runtimeEnv.SCHEMA = lib.fileset.toSource {
      root = ../../schema;
      fileset = lib.fileset.fileFilter (
        f: f.hasExt "blood" && !lib.hasSuffix "_tests.blood" f.name
      ) ../../schema;
    };
    text = builtins.readFile ./evaluate.sh;
  };
  home = writeScriptBin "agos-home" ''
    #!${lib.getExe python3} -IS
    RUNUSER = "${lib.getExe' util-linux "runuser"}"
    ${builtins.readFile ./home.py}
  '';
  guard = writeScriptBin "agos-guard" ''
    #!${lib.getExe python3} -IS
    import os
    os.environ["PATH"] = "${
      lib.makeBinPath [
        coreutils
        iproute2
        iptables
        iputils
        openssh
        systemd
        util-linux
      ]
    }"
    ${builtins.readFile ./guard.py}
  '';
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
  loadPorts = writeShellApplication {
    name = "agos-load-ports";
    runtimeInputs = [ iptables ];
    text = ''
      # One COMMIT, and only our own chains. Even --noflush replaces a chain named by a colon.
      prefix=$1
      shift
      header=$'^\\*filter\n:agos-ports - \\[0:0\\]\n'
      input=$'(-A agos-ports [[:print:]]+\n)*'
      forward=$':agos-forward - \\[0:0\\]\n'
      format=$header$forward$input$'(-A agos-forward [[:print:]]+\n)*-A agos-forward -j DROP\nCOMMIT$'
      legacy=
      if [[ -e $prefix ]]; then
        legacy=1
        format=$header$input'COMMIT$'
      fi
      failed=0
      for family in 4 6; do
        restore=iptables-restore
        [[ $family == 4 ]] || restore=ip6tables-restore
        file=$prefix$family
        [[ -z $legacy ]] || file=$prefix
        if ! rules=$(<"$file") || [[ ! $rules =~ $format ]]; then
          echo "Cannot load $file with $restore. Expected one filter list for the agOS chains." >&2
          failed=1
          continue
        fi
        # Before ports4 and ports6, published ports were left to Podman.
        [[ -z $legacy ]] || rules="''${rules/:agos-ports/$':agos-forward - [0:0]\n:agos-ports'}"
        if ! message=$("$restore" -w 5 --noflush "$@" <<<"$rules" 2>&1) || [[ -n $message ]]; then
          echo "$restore could not load $file: $message" >&2
          failed=1
        fi
      done
      exit "$failed"
    '';
  };
  activate = writeShellApplication {
    name = "agos-activate";
    runtimeInputs = [
      check
      coreutils
      findutils
      gnugrep
      guard
      kmod
      loadPorts
      nix
      openssh
      python3
      systemd
      util-linux
      watchdog
    ];
    runtimeEnv = {
      LIVE_FILES = "${./live.py}";
      SSHD = "${lib.getExe' openssh "sshd"}";
      SYSTEMD_SYSCTL = "${systemd}/lib/systemd/systemd-sysctl";
      UDEV_LIB = "${systemd}/lib/udev";
    };
    text = builtins.readFile ./live.sh + builtins.readFile ./activate.sh;
  };
  watchdog = writeShellApplication {
    name = "agos-watchdog";
    runtimeInputs = [
      coreutils
      gnused
      systemd
    ];
    text = builtins.readFile ./watchdog.sh;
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
