# The box of an agent: a small agOS with a screen of its own (S8 in SPEC.md). All of it is in the base
# system, so a box needs no image and no download.
{
  lib,
  buildEnv,
  runCommand,
  writeShellScriptBin,
  writeText,
  bash,
  bashInteractive,
  cacert,
  coreutils,
  dejavu_fonts,
  libx11,
  makeFontsConf,
  nix-ld,
  noto-fonts-color-emoji,
  openbox,
  podman,
  python3,
  removeReferencesTo,
  scrot,
  socat,
  systemd,
  tigervnc,
  xdotool,
  xmodmap,
  xprop,
  xterm,
  xwininfo,
}:
let
  # The config of the machine has the browser, because it is bigger than all of the rest. Its own sandbox
  # stays on: it works in a box. No questions at the first start, and the whole screen.
  browser = writeShellScriptBin "chromium" ''
    [[ -e ${config}/bin/chromium ]] ||
      { echo 'There is no browser. Add "chromium" to the packages of this machine, and run agos apply' >&2; exit 127; }
    exec ${config}/bin/chromium --no-first-run --no-default-browser-check --password-store=basic \
      --ozone-platform=x11 --start-maximized "$@"
  '';
  # Only this program of TigerVNC. The viewer in the same package brings 900 MB with it.
  screen = runCommand "agos-box-xvnc" { nativeBuildInputs = [ removeReferencesTo ]; } ''
    mkdir -p $out/bin
    cp ${tigervnc}/bin/Xvnc $out/bin
    chmod u+w $out/bin/Xvnc
    remove-references-to -t ${tigervnc} $out/bin/Xvnc
  '';
  # The same for the window manager: 55 MB that only its developers need.
  windows = runCommand openbox.name { } ''
    cp -r ${openbox} $out
    chmod -R u+w $out
    rm -r $out/{nix-support,libexec,lib/pkgconfig}
    # Both names are equally long, so this works in a program too.
    grep -rlZ ${openbox} $out | xargs -0 sed -i "s|${openbox}|$out|g"
  '';
  # Only what the machine does not have. The rest comes from its own system, so versions are the same.
  tools = buildEnv {
    name = "agos-box-tools";
    paths = [
      browser
      scrot
      screen
      socat
      windows
      xdotool
      xmodmap
      xprop
      xterm
      xwininfo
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
    BROWSER=chromium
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
  fonts = makeFontsConf {
    fontDirectories = [
      dejavu_fonts
      noto-fonts-color-emoji
    ];
  };
  # The files that a program expects outside of the Nix store.
  skeleton = runCommand "agos-box-skeleton" { } ''
    mkdir -p $out/{bin,usr/bin,lib64,etc/fonts,etc/ssl/certs,home/agent,nix/store,root,run,proc,sys,dev,tmp,var/tmp}
    chmod 1777 $out/tmp $out/var/tmp
    ln -s ${lib.getExe bashInteractive} $out/bin/sh
    ln -s ${lib.getExe bashInteractive} $out/bin/bash
    ln -s ${coreutils}/bin/env $out/usr/bin/env
    ln -s ${nix-ld}/libexec/nix-ld $out/lib64/ld-linux-x86-64.so.2
    ln -s ${cacert}/etc/ssl/certs/ca-bundle.crt $out/etc/ssl/certs/ca-certificates.crt
    ln -s ${fonts} $out/etc/fonts/fonts.conf
    printf 'root:x:0:0::/root:/bin/sh\nagent:x:1000:100::/home/agent:/bin/sh\n' >$out/etc/passwd
    printf 'root:x:0:\nusers:x:100:\n' >$out/etc/group
    touch $out/etc/{hostname,hosts,resolv.conf}
    install -m 755 ${./start.sh} $out/start
  '';
in
runCommand "agos-box"
  {
    nativeBuildInputs = [ python3.pkgs.pyflakes ];
    meta.mainProgram = "agos-box";
  }
  ''
    code=$out/lib/agos-box
    mkdir -p $code $out/bin
    cp ${./__main__.py} $code/__main__.py
    cp ${./box.py} $code/box.py
    cp ${./screen.py} $code/screen.py
    cp ${./mcp.py} $code/mcp.py
    cp ${./LICENSE.t3os} $code/LICENSE.t3os
    substituteInPlace $code/box.py --replace-fail @coreutils@ ${coreutils}/bin \
      --replace-fail @environment@ ${environment} --replace-fail @podman@ ${lib.getExe podman} \
      --replace-fail @skeleton@ ${skeleton} --replace-fail @systemd@ ${systemd}/bin --replace-fail @tools@ ${tools}/bin
    substituteInPlace $code/screen.py --replace-fail @libx11@ ${lib.getLib libx11}/lib --replace-fail @tools@ ${tools}/bin
    pyflakes $code
    # Python starts in half of the time without the folders of other packages.
    ${lib.getExe python3} -m compileall -q $code
    printf '#!%s\nexec %s -ESs %s "$@"\n' ${lib.getExe bash} ${lib.getExe python3} $code >$out/bin/agos-box
    chmod +x $out/bin/agos-box
  ''
