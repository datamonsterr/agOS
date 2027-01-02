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
  imageWriter,
  # What only its maker may give away.
  forbidden,
  ...
}:
let
  version = lib.fileContents ../../version.txt;
  label = "AGOS-INSTALL";
  # A picture of one color, for the two boot menus. They have the look of the page.
  picture =
    name: width: height: color:
    pkgs.runCommand name { nativeBuildInputs = [ pkgs.python3 ]; } ''
      python3 - <<'PY'
      import os, struct, zlib
      part = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
      line = b"\0" + bytes.fromhex("${color}") * ${toString width}
      open(os.environ["out"], "wb").write(b"\x89PNG\r\n\x1a\n" + part(b"IHDR", struct.pack(">IIBBBBB", ${toString width}, ${toString height}, 8, 2, 0, 0, 0))
          + part(b"IDAT", zlib.compress(line * ${toString height})) + part(b"IEND", b""))
      PY
    '';
  # Cage and Chromium both show an arrow in the middle of the screen, before there is a page, and it stays until
  # somebody moves the mouse. So their arrow is one pixel without a color. The page has its own.
  noArrow = pkgs.runCommand "no-arrow" { nativeBuildInputs = [ pkgs.python3 ]; } ''
    mkdir -p $out/default/cursors
    python3 - <<'PY'
    import os, struct
    # The file format of Xcursor: a header, a list with one picture, and the picture.
    numbers = [0x72756358, 16, 0x10000, 1, 0xFFFD0002, 24, 28, 36, 0xFFFD0002, 24, 1, 1, 1, 0, 0, 0, 0]
    for name in ("default", "left_ptr"):
        open(f"{os.environ['out']}/default/cursors/{name}", "wb").write(struct.pack(f"<{len(numbers)}I", *numbers))
    PY
  '';
  background = picture "background.png" 1024 768 "10201e";
  menuTheme = pkgs.writeText "theme.txt" ''
    title-text: ""
    desktop-color: "#10201e"
    + label { left = 12% top = 14% text = "agOS" font = "agOS Bold 44" color = "#ffffff" }
    + boot_menu {
      left = 12% top = 32% width = 76% height = 48%
      item_font = "agOS Regular 26" item_color = "#cfdcd6" selected_item_color = "#ffffff"
      selected_item_pixmap_style = "selected_*.png"
      item_height = 46 item_padding = 16 item_spacing = 6 item_icon_space = 0 icon_width = 0 icon_height = 0
      scrollbar = false
    }
    + label { left = 12% top = 86% width = 76% id = "__timeout__" text = "It starts by itself in %d s" font = "agOS Regular 26" color = "#cfdcd6" }
  '';
  grubTheme = pkgs.runCommand "agos-grub-theme" { nativeBuildInputs = [ pkgs.grub2_efi ]; } ''
    fonts=${pkgs.atkinson-hyperlegible-next}/share/fonts/opentype/AtkinsonHyperlegibleNext
    mkdir $out
    grub-mkfont --name agOS --size 26 --output $out/regular.pf2 $fonts-Regular.otf
    grub-mkfont --name agOS --size 44 --output $out/bold.pf2 $fonts-Bold.otf
    cp ${menuTheme} $out/theme.txt
    for side in w c e; do cp ${picture "selected.png" 16 8 "0a5a47"} $out/selected_$side.png; done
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
  closure = pkgs.callPackage ./closure.nix { } forbidden;
  # Omarchy-style pre-built XFS root image: base-uefi + base-bios + all default open-source tools
  # and agents, pre-registered in Nix's SQLite DB and wrapped in a sealed zstd squashfs.
  # Streamed directly onto the target root partition by agos-image-write, then grown with xfs_growfs.
  rootImage = import ./root-image.nix {
    inherit pkgs closure imageWriter;
    roots = bases ++ packages;
  };
  # What stays the same after an edit of the installer or of the base system. The default target
  # packages live inside rootImage (/iso/agos-root.sfs) with zero duplication on the stick.
  heavy = closure "agos-stick-heavy" (
    [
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
  all = closure "agos-stick-all" (config.isoImage.storeContents ++ bases);
  cacheWarm = pkgs.writeShellScript "agos-cache-warm" ''
    set -euo pipefail
    image=/iso/agos-root.sfs
    [[ -f $image ]] || exit 0
    mem_avail_kb=$(${pkgs.gawk}/bin/awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
    [[ -n $mem_avail_kb ]] || exit 0
    half_kb=$((mem_avail_kb / 2))
    headroom_kb=$((mem_avail_kb - 2097152))
    budget_kb=$((headroom_kb > half_kb ? headroom_kb : half_kb))
    ((budget_kb > 262144)) || exit 0
    size_kb=$(${pkgs.coreutils}/bin/du -k -- "$image" | ${pkgs.coreutils}/bin/cut -f1)
    ((size_kb <= budget_kb)) || exit 0
    ${pkgs.coreutils}/bin/cat -- "$image" >/dev/null 2>&1 || true
  '';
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
    inherit grubTheme;
    syslinuxTheme = ''
      MENU TITLE agOS
      MENU RESOLUTION 800 600
      MENU CLEAR
      MENU AUTOBOOT It starts by itself in # s
      MENU ROWS 6
      MENU MARGIN 8
      MENU VSHIFT 4
      MENU TIMEOUTROW 18
      MENU CMDLINEROW 18
      MENU TABMSGROW 20
      MENU HELPMSGROW 22
      MENU HELPMSGENDROW -1
      MENU COLOR BORDER      30;44   #00000000 #00000000 none
      MENU COLOR SCREEN      37;40   #ffcfdcd6 #00000000 none
      MENU COLOR TITLE       1;36;44 #ffffffff #00000000 none
      MENU COLOR UNSEL       37;44   #ffcfdcd6 #00000000 none
      MENU COLOR SEL         7;37;40 #ffffffff #ff0a5a47 none
      MENU COLOR TABMSG      31;40   #ffcfdcd6 #00000000 none
      MENU COLOR TIMEOUT     1;37;40 #ffffffff #00000000 none
      MENU COLOR TIMEOUT_MSG 37;40   #ffcfdcd6 #00000000 none
      MENU COLOR CMDMARK     1;36;40 #ffcfdcd6 #00000000 none
      MENU COLOR CMDLINE     37;40   #ffffffff #00000000 none
    '';
    splashImage = background;
    efiSplashImage = background;
    appendToMenuLabel = "";
    prependToMenuLabel = "Install ";
    contents = [
      {
        source = heavyStore;
        target = "/packages.squashfs";
      }
      {
        source = "${rootImage}/agos-root.sfs";
        target = "/agos-root.sfs";
      }
      {
        source = "${rootImage}/agos-root.sfs.b3";
        target = "/agos-root.sfs.b3";
      }
      {
        source = "${rootImage}/agos-root.paths";
        target = "/agos-root.paths";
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
  # not let us read or write the partition for the settings. Only a CD has no partition, so there it is the
  # disk.
  boot.initrd.services.udev.rules = ''
    SUBSYSTEM=="block", ENV{ID_FS_LABEL}=="${label}", ENV{DEVTYPE}=="partition", SYMLINK+="agos-install"
    SUBSYSTEM=="block", ENV{ID_FS_LABEL}=="${label}", KERNEL=="sr*", SYMLINK+="agos-install"
  '';
  # All of it: NixOS overrides the whole entry, so a new device alone is dropped without a word.
  fileSystems."/iso" = lib.mkOverride 40 {
    device = "/dev/agos-install";
    fsType = "iso9660";
    neededForBoot = true;
    noCheck = true;
  };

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

  # Omarchy-style I/O scheduling: BFQ on USB/optical/eMMC boot media so idle background verification
  # and page-cache warming yield to the live UI; none/mq-deadline on internal NVMe/SATA targets for
  # full O_DIRECT parallel streaming throughput.
  services.udev.extraRules = ''
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", ENV{ID_BUS}=="usb", ATTR{queue/scheduler}="bfq"
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="sr[0-9]*|mmcblk[0-9]*", ATTR{queue/scheduler}="bfq"
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="nvme*|vd*|sd*", SUBSYSTEMS!="usb", TEST=="mq/1", ATTR{queue/scheduler}="none"
    ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="nvme*|vd*|sd*", SUBSYSTEMS!="usb", TEST!="mq/1", ATTR{queue/scheduler}="mq-deadline"
  '';

  # Verify the bundled root image in the background while the user confirms the disk. Reading it
  # sequentially also warms the page cache when RAM has room.
  systemd.services.agos-root-image-verify = {
    description = "Verify the agOS root image on the install stick";
    wantedBy = [ "multi-user.target" ];
    after = [ "agos-screen.service" ];
    unitConfig.ConditionPathExists = "/iso/agos-root.sfs.b3";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      WorkingDirectory = "/iso";
      ExecStart = "${lib.getExe pkgs.b3sum} --no-mmap --num-threads 1 --check --quiet agos-root.sfs.b3";
      Nice = 19;
      IOSchedulingClass = "idle";
      IOAccounting = true;
    };
  };

  systemd.services.agos-cache-warm = {
    description = "Warm the agOS root image into page cache while waiting for confirmation";
    wantedBy = [ "multi-user.target" ];
    after = [ "agos-root-image-verify.service" ];
    unitConfig.ConditionPathExists = "/iso/agos-root.sfs";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = cacheWarm;
      Nice = 19;
      IOSchedulingClass = "idle";
    };
  };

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
    unitConfig = {
      StartLimitIntervalSec = 60;
      StartLimitBurst = 5;
      OnFailure = "agos-no-installer.service";
    };
    # A service has none, and Nix and the check of the configuration keep files there.
    environment.HOME = "/root";
    serviceConfig = {
      # The page starts when this can answer it.
      Type = "notify";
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
      XCURSOR_PATH = noArrow;
      XDG_CACHE_HOME = "/run/agos-screen";
      XDG_CONFIG_HOME = "/run/agos-screen";
      HOME = "/run/agos-screen";
    };
    serviceConfig = {
      # -m last: one screen when there are two. -s: Ctrl+Alt+F2 opens a console.
      ExecStart = ''
        ${lib.getExe pkgs.cage} -s -m last -- ${lib.getExe pkgs.chromium} --kiosk --ozone-platform=wayland \
          --enable-logging=stderr \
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
  systemd.services.agos-no-installer = {
    description = "Say that the installer does not start";
    conflicts = [ "agos-screen.service" ];
    after = [ "agos-screen.service" ];
    serviceConfig = {
      Type = "oneshot";
      StandardOutput = "tty";
      TTYPath = "/dev/tty1";
    };
    script = ''
      printf '\n\n  The installer does not start, so nothing more happens on this machine.\n\n'
      printf '  Restart to try it again. For the cause, press Ctrl+Alt+F2 and type:\n'
      printf '  journalctl -b -u agos-installer\n\n'
    '';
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
