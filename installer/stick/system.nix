# The system on the USB stick: it starts one full screen page, which installs a machine. See __main__.py.
{
  config,
  lib,
  pkgs,
  modulesPath,
  # The finished systems and packages that an install copies. The stick never builds or evaluates.
  bases,
  packages,
  installer,
  # Store paths that only their maker may give away.
  forbidden,
  ...
}:
let
  version = lib.fileContents ../../version.txt;
  label = "AGOS-INSTALL";
  # One color, so that the letters of the menu are easy to read.
  background = pkgs.runCommand "background.png" { nativeBuildInputs = [ pkgs.python3 ]; } ''
    python3 - <<'PY'
    import os, struct, zlib
    part = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    line = b"\0" + bytes([16, 32, 30]) * 1024
    open(os.environ["out"], "wb").write(b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", 1024, 768, 8, 2, 0, 0, 0))
        + part(b"IDAT", zlib.compress(line * 768)) + part(b"IEND", b""))
    PY
  '';
  # A folder for the choices of the owner. Mac and Windows open it too.
  settings =
    pkgs.runCommand "settings.img"
      {
        nativeBuildInputs = [
          pkgs.dosfstools
          pkgs.mtools
        ];
      }
      ''
        mkdir agos
        sed 's/$/\r/' ${./README.txt} >agos/README.txt
        truncate -s 16M $out
        mkfs.vfat --invariant -F 16 -n AGOS-STICK $out
        mcopy -s -m -i $out agos ::
      '';
  # The paths that these need, in the format of "nix-store --load-db". Not closureInfo of nixpkgs: for a
  # recipe it also takes what the recipe makes. So Claude Code would be on the stick, and its license does
  # not allow that.
  closure =
    name: roots:
    pkgs.runCommand name
      {
        __structuredAttrs = true;
        exportReferencesGraph.closure = roots;
        nativeBuildInputs = [ pkgs.jq ];
        inherit forbidden;
      }
      ''
        mkdir $out
        jq -r '.forbidden as $no | .closure | sort_by(.path)[] | select(.path | IN($no[]) | not) | .path' \
          "$NIX_ATTRS_JSON_FILE" >$out/store-paths
        jq -r '.forbidden as $no | .closure | sort_by(.path)[] | select(.path | IN($no[]) | not)
          | (.path, .narHash, .narSize, "", (.references | length), .references[])' "$NIX_ATTRS_JSON_FILE" >$out/registration
      '';
  # What stays the same after an edit of the installer or of the base system. It takes minutes to
  # compress, so it is in a file of its own.
  heavy = closure "agos-stick-heavy" (
    packages
    ++ [
      config.hardware.firmware
      config.nix.package
      config.system.modulesTree
      config.systemd.package
    ]
    ++ (with pkgs; [
      blood
      cage
      chromium
      grub2
      grub2_efi
      perl
      podman
      python3
      syslinux
    ])
  );
  squashfs = "-no-hardlinks -keep-as-directory -all-root -b 1048576 -comp zstd -Xcompression-level 19 -processors $NIX_BUILD_CORES -root-mode 0755";
  heavyStore =
    pkgs.runCommand "agos-stick-packages.squashfs"
      {
        nativeBuildInputs = [ pkgs.squashfs-tools ];
        __structuredAttrs = true;
        unsafeDiscardReferences.out = true;
      }
      ''
        SOURCE_DATE_EPOCH=0 mksquashfs $(cat ${heavy}/store-paths) $out ${squashfs}
      '';
  all = closure "agos-stick-all" (config.isoImage.storeContents ++ bases ++ packages);
in
{
  imports = [
    # The same drivers as in the machines that it installs.
    ../../nix/installer-hardware.nix
    (modulesPath + "/installer/cd-dvd/iso-image.nix")
    # iso-image.nix asks for this option, and our core does not have its module.
    { options.boot.loader.grub.memtest86.enable = lib.mkEnableOption "Memtest86+"; }
  ];

  image.baseName = lib.mkForce "agos-${version}-stick";
  isoImage = {
    volumeID = label;
    makeEfiBootable = true;
    makeUsbBootable = true;
    grubTheme = null;
    splashImage = background;
    efiSplashImage = background;
    appendToMenuLabel = "";
    prependToMenuLabel = "Install ";
    contents = [
      {
        source = heavyStore;
        target = "/packages.squashfs";
      }
    ];
  };
  system.build.stick = config.system.build.isoImage.overrideAttrs (old: {
    # The program that makes the image has no setting for this partition, but it takes what is here.
    isohybridMbrImage = "${old.isohybridMbrImage} -append_partition 3 0x0e ${settings}";
    squashfsCommand = ''
      cp ${all}/registration nix-path-registration
      comm -23 <(sort ${all}/store-paths) <(sort ${heavy}/store-paths) >light
      SOURCE_DATE_EPOCH=0 mksquashfs nix-path-registration $(cat light) $out ${squashfs}
    '';
  });
  fileSystems."/nix/.packages" = lib.mkImageMediaOverride {
    fsType = "squashfs";
    device = "/sysroot/iso/packages.squashfs";
    options = [
      "loop"
      "threads=multi"
    ];
    neededForBoot = true;
  };
  fileSystems."/nix/store" = lib.mkOverride 40 {
    overlay = {
      lowerdir = [
        "/nix/.ro-store"
        "/nix/.packages"
      ];
      upperdir = "/nix/.rw-store/store";
      workdir = "/nix/.rw-store/work";
    };
  };
  # The label is on the whole disk and on its first partition. When the whole disk is mounted, Linux does
  # not let us write on the partition for the settings. A CD has no partition, so there it is the disk.
  boot.initrd.services.udev.rules = ''
    SUBSYSTEM=="block", ENV{ID_FS_LABEL}=="${label}", ENV{DEVTYPE}=="partition", SYMLINK+="agos-install"
    SUBSYSTEM=="block", ENV{ID_FS_LABEL}=="${label}", ENV{DEVTYPE}=="disk", TEST!="%S%p/%k1", SYMLINK+="agos-install"
  '';
  fileSystems."/iso".device = lib.mkOverride 40 "/dev/agos-install";

  # For a screen that stays black, or shows garbage: the picture that the firmware has made. With BIOS,
  # only this mode of the graphics card gives one.
  specialisation.safe.configuration = {
    isoImage.configurationName = "with safe graphics";
    boot.kernelParams = [
      "nomodeset"
      "vga=791"
    ];
  };

  system.nixos.distroName = "agOS";
  system.nixos.label = version;
  system.stateVersion = "26.11";
  boot.loader.timeout = lib.mkForce 3;
  boot.kernelParams = [ "quiet" ];
  # The disks of this computer are only looked at: nothing on them is opened or put together.
  services.lvm.enable = false;
  # What the installer makes, and what it can find on a disk.
  boot.supportedFilesystems = [
    "vfat"
    "xfs"
    "ext4"
  ];
  # Not on a stick: what evaluates or installs NixOS, and manuals.
  system.disableInstallerTools = true;
  documentation.enable = false;
  environment.defaultPackages = [ ];
  environment.systemPackages = [ installer ];

  networking = {
    hostName = "agos-stick";
    useNetworkd = true;
    useDHCP = true;
    wireless.iwd.enable = true;
  };
  # One network is enough, and the page shows what is missing.
  systemd.network.wait-online.enable = false;
  nix.settings.experimental-features = [ "nix-command" ];

  # A person at the machine can open a console with Ctrl+Alt+F2. The stick holds no key by itself.
  services.getty.autologinUser = "root";
  services.getty.helpLine = lib.mkForce "The installer is on Ctrl+Alt+F1. Its log: journalctl -u agos-installer";
  systemd.services."getty@tty1".enable = false;
  systemd.services."autovt@tty1".enable = false;

  systemd.services.agos-installer = {
    description = "Install agOS";
    wantedBy = [ "multi-user.target" ];
    after = [
      "register-nix-paths.service"
      "systemd-udev-settle.service"
    ];
    wants = [ "systemd-udev-settle.service" ];
    serviceConfig = {
      ExecStart = lib.getExe installer;
      Restart = "always";
      RestartSec = 1;
    };
  };

  # The page. It has a user of its own, because Chromium keeps its sandbox only without root.
  users.users.screen = {
    isSystemUser = true;
    group = "screen";
    extraGroups = [
      "video"
      "input"
    ];
  };
  users.groups.screen = { };
  fonts.packages = [
    pkgs.atkinson-hyperlegible-next
    pkgs.atkinson-hyperlegible-mono
    pkgs.dejavu_fonts
  ];
  fonts.enableDefaultPackages = false;
  security.polkit.enable = true;
  security.pam.services.agos-screen.text = ''
    auth required pam_permit.so
    account required pam_permit.so
    session required ${config.systemd.package}/lib/security/pam_systemd.so class=user
  '';
  systemd.services.agos-screen = {
    description = "The page of the installer, on the screen";
    wantedBy = [ "multi-user.target" ];
    after = [
      "agos-installer.service"
      "systemd-logind.service"
      "systemd-user-sessions.service"
    ];
    conflicts = [ "getty@tty1.service" ];
    unitConfig = {
      # Without any graphics, say so on the console. An install that needs no answer goes on.
      StartLimitIntervalSec = 60;
      StartLimitBurst = 5;
      OnFailure = "agos-no-screen.service";
    };
    environment = {
      # No machine needs a graphics driver for this. Each card can show a plain picture.
      WLR_RENDERER = "pixman";
      # Starts also when the keyboard comes later.
      WLR_LIBINPUT_NO_DEVICES = "1";
      XDG_CACHE_HOME = "/run/agos-screen";
      XDG_CONFIG_HOME = "/run/agos-screen";
      HOME = "/run/agos-screen";
    };
    serviceConfig = {
      # -m last: one screen when there are two. -s: Ctrl+Alt+F2 opens a console.
      ExecStart = ''
        ${lib.getExe pkgs.cage} -s -m last -- ${lib.getExe pkgs.chromium} --kiosk --ozone-platform=wayland \
          --disable-gpu --no-first-run --no-default-browser-check --noerrdialogs --disable-infobars \
          --disable-session-crashed-bubble --password-store=basic --disable-pinch --disable-sync \
          --disable-background-networking --disable-component-update --disable-features=Translate,MediaRouter \
          --user-data-dir=/run/agos-screen/chromium http://127.0.0.1:7878/
      '';
      User = "screen";
      RuntimeDirectory = "agos-screen";
      PAMName = "agos-screen";
      TTYPath = "/dev/tty1";
      TTYReset = true;
      TTYVHangup = true;
      TTYVTDisallocate = true;
      StandardInput = "tty-fail";
      StandardOutput = "journal";
      StandardError = "journal";
      UtmpIdentifier = "tty1";
      UtmpMode = "user";
      Restart = "always";
      RestartSec = 1;
    };
  };
  systemd.services.agos-no-screen = {
    description = "Say that there is no picture";
    serviceConfig = {
      Type = "oneshot";
      StandardOutput = "tty";
      TTYPath = "/dev/tty1";
    };
    script = ''
      printf '\n\n  The installer cannot use the graphics card of this machine.\n\n'
      printf '  Restart, and choose "with safe graphics" in the first menu.\n'
      printf '  A console is on Ctrl+Alt+F2.\n\n'
    '';
  };
}
