# The box of an agent: a small agOS with a screen of its own (S8 in SPEC.md). All of it is in the base
# system, so a box needs no image and no download.
{
  lib,
  buildEnv,
  runCommand,
  writeText,
  writers,
  bashInteractive,
  cacert,
  coreutils,
  dejavu_fonts,
  makeFontsConf,
  nix-ld,
  openbox,
  podman,
  scrot,
  systemd,
  tigervnc,
  xterm,
}:
let
  # Only what the machine does not have. The rest comes from its own system, so versions are the same.
  tools = buildEnv {
    name = "agos-box-tools";
    paths = [
      openbox
      scrot
      tigervnc
      xterm
    ];
    pathsToLink = [
      "/bin"
      "/share"
    ];
  };
  # The tools of the config, and then the base system.
  config = "/run/current-system/tools";
  system = "/run/current-system/sw";
  environment = writeText "agos-box-environment" ''
    DISPLAY=:1
    HOME=/home/agent
    USER=agent
    LANG=C.UTF-8
    PATH=${tools}/bin:${config}/bin:${system}/bin
    NIX_REMOTE=daemon
    NIX_LD=${system}/share/nix-ld/lib/ld.so
    NIX_LD_LIBRARY_PATH=${system}/share/nix-ld/lib
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
    NIX_SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
    TERMINFO_DIRS=${system}/share/terminfo
    XDG_DATA_DIRS=${tools}/share:${config}/share:${system}/share
  '';
  # The files that a program expects outside of the Nix store.
  skeleton = runCommand "agos-box-skeleton" { } ''
    mkdir -p $out/{bin,usr/bin,lib64,etc/fonts,etc/ssl/certs,home/agent,nix/store,root,run,proc,sys,dev,tmp,var/tmp}
    chmod 1777 $out/tmp $out/var/tmp
    ln -s ${lib.getExe bashInteractive} $out/bin/sh
    ln -s ${lib.getExe bashInteractive} $out/bin/bash
    ln -s ${coreutils}/bin/env $out/usr/bin/env
    ln -s ${nix-ld}/libexec/nix-ld $out/lib64/ld-linux-x86-64.so.2
    ln -s ${cacert}/etc/ssl/certs/ca-bundle.crt $out/etc/ssl/certs/ca-certificates.crt
    ln -s ${makeFontsConf { fontDirectories = [ dejavu_fonts ]; }} $out/etc/fonts/fonts.conf
    printf 'root:x:0:0::/root:/bin/sh\nagent:x:1000:100::/home/agent:/bin/sh\n' >$out/etc/passwd
    printf 'root:x:0:\nusers:x:100:\n' >$out/etc/group
    touch $out/etc/{hostname,hosts,resolv.conf}
    install -m 755 ${./start.sh} $out/start
  '';
in
writers.writePython3Bin "agos-box" { flakeIgnore = [ "E501" ]; } (
  builtins.replaceStrings
    [ "@coreutils@" "@environment@" "@podman@" "@skeleton@" "@systemd@" "@tools@" ]
    [
      "${coreutils}/bin"
      "${environment}"
      (lib.getExe podman)
      "${skeleton}"
      "${systemd}/bin"
      "${tools}/bin"
    ]
    (builtins.readFile ./box.py)
)
