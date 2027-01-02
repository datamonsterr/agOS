# The box of an agent: a small agOS with a screen of its own (S8 in SPEC.md). All of it is in the base
# system, so a box needs no image and no download.
{
  lib,
  pkgs,
  buildEnv,
  runCommand,
  writeShellScriptBin,
  writeText,
  appimageTools,
  bash,
  bashInteractive,
  cacert,
  cairo,
  coreutils,
  dejavu_fonts,
  ffmpeg,
  glib,
  gsettings-desktop-schemas,
  gtk3,
  libnotify,
  libsecret,
  libx11,
  libxcb-cursor,
  libxcb-keysyms,
  libxcb-wm,
  libxscrnsaver,
  libxxf86vm,
  makeFontsConf,
  mesa,
  nix-ld,
  noto-fonts-color-emoji,
  openbox,
  pango,
  patchelf,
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
  # stays on: it works in a box. No questions at the first start, the whole screen, and local CDP on 9222.
  browser = writeShellScriptBin "chromium" ''
    [[ -e ${config}/bin/chromium ]] ||
      { echo 'There is no browser. Add "chromium" to the packages of this machine, and run agos apply' >&2; exit 127; }
    extra=()
    has_dir=0 has_cdp=0
    for arg in "$@"; do
      case $arg in
        --user-data-dir=* | --user-data-dir) has_dir=1 ;;
        --remote-debugging-port=* | --remote-debugging-pipe) has_cdp=1 ;;
      esac
    done
    ((has_dir)) || extra+=(--user-data-dir="$HOME/.config/chromium-box")
    ((has_cdp)) || [[ ''${AGOS_CDP_PORT:-9222} == 0 ]] || extra+=(--remote-debugging-port="''${AGOS_CDP_PORT:-9222}")
    exec ${config}/bin/chromium --no-first-run --no-default-browser-check --password-store=basic \
      --ozone-platform=x11 --start-maximized "''${extra[@]}" "$@"
  '';
  # Only the name of a package. The base system does not get it, because the config asks for it.
  later = builtins.unsafeDiscardStringContext;
  # Programs from npm, pip and AppImages expect the libraries of a normal desktop. This is the list that
  # nixpkgs keeps for AppImages. Most of them come with "chromium" from the config, so here are only links
  # to them. Without the browser, the links lead nowhere.
  desktop = buildEnv {
    name = "agos-box-desktop";
    paths = map lib.getLib ([ gtk3 ] ++ appimageTools.defaultFhsEnvArgs.multiPkgs pkgs);
    pathsToLink = [ "/lib" ];
    ignoreCollisions = true;
    derivationArgs.unsafeDiscardReferences.out = true;
  };
  # What Chromium does not need, and apps do: 3 MB.
  more = buildEnv {
    name = "agos-box-more-libraries";
    paths = map lib.getLib [
      libnotify
      libsecret
      libxcb-cursor
      libxcb-keysyms
      libxcb-wm
      libxscrnsaver
      libxxf86vm
    ];
    pathsToLink = [ "/lib" ];
  };
  # GTK ends an app that opens a file dialog without these.
  schemas = lib.concatMapStringsSep ":" (p: later "${p}/share/gsettings-schemas/${p.name}") [
    gtk3
    gsettings-desktop-schemas
  ];
  # The Python of nixpkgs has a loader of its own, which does not find those libraries. So many packages
  # from pip do not start. With the loader for programs from elsewhere, they do.
  python = buildEnv {
    name = "agos-box-python";
    paths = [
      python3
      python3.pkgs.pip
    ];
    nativeBuildInputs = [ patchelf ];
    postBuild = ''
      real=$out/bin/python${python3.pythonVersion}
      # This file forbids "pip install". A box may break.
      rm $out/lib/python${python3.pythonVersion}/EXTERNALLY-MANAGED $out/bin/{python,python3,pip*} $real
      cp ${python3}/bin/python${python3.pythonVersion} $real
      chmod +w $real
      patchelf --set-interpreter /lib64/ld-linux-x86-64.so.2 $real
      ln -s $real $out/bin/python
      ln -s $real $out/bin/python3
      printf '#!/bin/sh\nexec %s -m pip "$@"\n' $real >$out/bin/pip
      chmod +x $out/bin/pip
      ln -s pip $out/bin/pip3
    '';
  };
  # Only this program of TigerVNC. The viewer in the same package brings 900 MB with it.
  screen = runCommand "agos-box-xvnc" { nativeBuildInputs = [ removeReferencesTo ]; } ''
    mkdir -p $out/bin
    cp ${tigervnc}/bin/Xvnc $out/bin
    chmod u+w $out/bin/Xvnc
    remove-references-to -t ${tigervnc} $out/bin/Xvnc
  '';
  # Only the program. Its libraries are in the base system already, because Xvnc needs them.
  encoder =
    runCommand "agos-box-ffmpeg" { }
      "install -D ${lib.getBin ffmpeg}/bin/ffmpeg $out/bin/ffmpeg";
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
      python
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
    HOME=/home/box
    USER=agent
    LANG=C.UTF-8
    PATH=/home/box/.local/bin:/home/box/.nix-profile/bin:${tools}/bin:${config}/bin:${system}/bin
    NIX_REMOTE=daemon
    NIX_PATH=nixpkgs=flake:nixpkgs
    NIX_LD=${system}/share/nix-ld/lib/ld.so
    NIX_LD_LIBRARY_PATH=${more}/lib:${desktop}/lib:${system}/share/nix-ld/lib
    NPM_CONFIG_PREFIX=/home/box/.local
    APPIMAGE_EXTRACT_AND_RUN=1
    GIT_CONFIG_SYSTEM=/run/box/gitconfig
    SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
    NIX_SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
    TERMINFO_DIRS=${system}/share/terminfo
    XDG_DATA_DIRS=/home/box/.nix-profile/share:${tools}/share:${config}/share:${system}/share:${schemas}
  '';
  fonts = makeFontsConf {
    fontDirectories = [
      dejavu_fonts
      noto-fonts-color-emoji
    ];
  };
  # The files that a program expects outside of the Nix store.
  skeleton = runCommand "agos-box-skeleton" { } ''
    mkdir -p $out/{bin,usr/bin,lib64,etc/fonts,etc/ssl/certs,home/box/{.cache,.config,.local/{bin,share,state}},nix/store,root,run,proc,sys,dev,tmp,var/tmp}
    chmod 1777 $out/tmp $out/var/tmp
    ln -s ${lib.getExe bashInteractive} $out/bin/sh
    ln -s ${lib.getExe bashInteractive} $out/bin/bash
    ln -s ${coreutils}/bin/env $out/usr/bin/env
    ln -s ${nix-ld}/libexec/nix-ld $out/lib64/ld-linux-x86-64.so.2
    ln -s ${cacert}/etc/ssl/certs/ca-bundle.crt $out/etc/ssl/certs/ca-certificates.crt
    ln -s ${fonts} $out/etc/fonts/fonts.conf
    # "agos box add mesa" makes this a real one, for apps that draw with OpenGL.
    ln -s ${later "${mesa}"} $out/run/opengl-driver
    ln -s /run $out/var/run
    ln -s /run/current-system/etc/nix $out/etc/nix
    ln -s /run/current-system/etc/{localtime,zoneinfo} $out/etc/
    printf 'root:x:0:0::/root:/bin/sh\nagent:x:1000:100::/home/box:/bin/sh\n' >$out/etc/passwd
    printf 'root:x:0:\nusers:x:100:\n' >$out/etc/group
    touch $out/etc/{hostname,hosts,resolv.conf}
    install -m 755 ${./start.sh} $out/start
  '';
in
runCommand "agos-box"
  {
    nativeBuildInputs = [ python3.pkgs.pyflakes ];
    meta.mainProgram = "agos-box";
    passthru = { inherit desktop more; };
  }
  ''
    code=$out/lib/agos-box
    mkdir -p $code $out/bin
    cp ${./__main__.py} $code/__main__.py
    cp ${./apps.py} $code/apps.py
    cp ${./box.py} $code/box.py
    cp ${./forward.py} $code/forward.py
    cp ${./screen.py} $code/screen.py
    cp ${./mcp.py} $code/mcp.py
    cp ${./record.py} $code/record.py
    cp ${./video.py} $code/video.py
    cp ${./LICENSE.t3os} $code/LICENSE.t3os
    substituteInPlace $code/box.py --replace-fail @coreutils@ ${coreutils}/bin \
      --replace-fail @environment@ ${environment} --replace-fail @podman@ ${lib.getExe podman} \
      --replace-fail @skeleton@ ${skeleton} --replace-fail @systemd@ ${systemd}/bin --replace-fail @tools@ ${tools}/bin
    substituteInPlace $code/forward.py --replace-fail @systemd@ ${systemd}/bin --replace-fail @tools@ ${tools}/bin
    substituteInPlace $code/screen.py --replace-fail @libx11@ ${lib.getLib libx11}/lib --replace-fail @tools@ ${tools}/bin
    substituteInPlace $code/record.py --replace-fail @coreutils@ ${coreutils}/bin --replace-fail @fonts@ ${fonts}
    substituteInPlace $code/video.py --replace-fail @cairo@ ${lib.getLib cairo}/lib --replace-fail @pango@ ${lib.getLib pango}/lib \
      --replace-fail @glib@ ${lib.getLib glib}/lib --replace-fail @ffmpeg@ ${encoder}/bin/ffmpeg
    pyflakes $code
    # Python starts in half of the time without the folders of other packages.
    ${lib.getExe python3} -m compileall -q $code
    printf '#!%s\nexec %s -ESs %s "$@"\n' ${lib.getExe bash} ${lib.getExe python3} $code >$out/bin/agos-box
    chmod +x $out/bin/agos-box
  ''
