# Turns one machine from generated/fleet.json into NixOS settings.
# Choices about a machine belong in config/*.blood, not here.
{
  config,
  lib,
  pkgs,
  utils,
  machine,
  nixpkgsPath,
  ...
}:
let
  bios = machine.boot.Bios or null;
  steps = pkgs.writeScript "agos-steps" ''
    #!${lib.getExe pkgs.python3} -IS
    ${builtins.readFile ./agos/steps.py}
  '';
  memory = {
    MemoryMax = "${toString machine.agent_memory_percent}%";
    MemorySwapMax = "1G";
  };
  agos = pkgs.callPackage ./agos { };
  box = pkgs.callPackage ../boxes { podman = config.virtualisation.podman.package; };
  # The user's config and the session can override these defaults.
  codex = pkgs.writeText "codex-config.toml" ''
    approval_policy = "never"
    sandbox_mode = "danger-full-access"

    [mcp_servers.box]
    command = "agos-box"
    args = ["mcp"]
    default_tools_approval_mode = "approve"
  '';
  # Only the usbmuxd binary: nixpkgs's package propagates -dev outputs (4.3 MB unused at runtime).
  usbmuxd = pkgs.runCommand pkgs.usbmuxd.name { } ''
    mkdir -p $out/bin
    cp ${pkgs.usbmuxd}/sbin/usbmuxd $out/bin/usbmuxd
  '';
  # Keep just the static arm64 interpreter, without its symbol table or unused locale paths.
  qemuAarch64 =
    pkgs.runCommand "agos-qemu-aarch64-static"
      {
        __structuredAttrs = true;
        unsafeDiscardReferences.out = true;
      }
      ''
        install -Ds --strip-program=${pkgs.binutils}/bin/strip \
          ${pkgs.pkgsStatic.qemu-user}/bin/qemu-aarch64 $out/bin/qemu-aarch64
      '';
  downloads = import ./downloads.nix { inherit lib pkgs; };
  # What a config can name: every package that the official cache has, and our downloads. setup/index.sh
  # makes the big list, and compose/index.blood has the format.
  index = pkgs.runCommand "agos-packages" {
    __structuredAttrs = true;
    # The names are no reason to have a package. "agos apply" downloads what a config asks for.
    unsafeDiscardReferences.out = true;
    src = pkgs.fetchurl { inherit (lib.importJSON ./index.json) url hash; };
    ours = builtins.unsafeDiscardStringContext (
      lib.concatStrings (lib.mapAttrsToList (name: d: "${name}\t${d}\t${d.program}\n") downloads)
    );
    nativeBuildInputs = [ pkgs.zstd ];
  } "{ printf %s \"$ours\"; zstd -dc \"$src\"; } | LC_ALL=C sort -s -u -t $'\\t' -k 1,1 >\"$out\"";
  # How to get each download, by the name that it has in the store. Not the download itself.
  recipes = pkgs.linkFarm "agos-downloads" (
    lib.mapAttrsToList (_: d: {
      name = builtins.unsafeDiscardStringContext (baseNameOf d);
      path = builtins.unsafeDiscardOutputDependency d.drvPath;
    }) downloads
  );
  startProfile = entries: ''
    ${
      lib.getExe (
        pkgs.writeShellApplication {
          name = "start-profile";
          runtimeInputs = [
            pkgs.coreutils
            pkgs.gnugrep
            pkgs.gnused
          ];
          text = builtins.readFile ./start-profile.sh;
        }
      )
    } "$1" ${entries}
  '';
  # The format is in compose/ports.blood. Before the first apply only SSH is open, and only when the machine has it.
  # The base of the installer opens no port, because it does not know its machine yet.
  portRules =
    input: forward:
    pkgs.writeText "agos-ports" ''
      *filter
      :agos-ports - [0:0]
      :agos-forward - [0:0]
      ${input}-A agos-forward -i podman+ -j RETURN
      -A agos-forward -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
      ${forward}-A agos-forward -j DROP
      COMMIT
    '';
  openSsh = "-A agos-ports -p tcp --dport 22 -j ACCEPT\n";
  forwardSsh = "-A agos-forward -p tcp -m conntrack --ctstate DNAT --ctorigdstport 22 -j RETURN\n";
  # Only SSH, or nobody could repair the list. With "ssh: false" no server is behind it. RETURN opens nothing and
  # tells agos-check that the list did not load. A successful restore replaces the whole chain, including these
  # rules, also on "agos apply" and undo.
  closedPorts = portRules (openSsh + "-A agos-ports -j RETURN\n-A nixos-fw -j agos-ports\n") "";
  # A bad list fails activation, but must leave firewall.service running with closedPorts.
  loadPorts = "-${lib.getExe agos.loadPorts} /run/current-system/agos/ports";
  refreshKeys = {
    # The watcher can be waiting for the lock held by the switch itself.
    restartIfChanged = false;
    startLimitIntervalSec = 0;
    path = [ pkgs.systemd ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe pkgs.python3} -IS ${./agos/keys.py}";
    };
  };
  # What NixOS does for /etc in each activation, for the folder in $1. It does not follow a link there, and
  # would find nothing and delete /etc/sudoers and the SSH keys.
  setupEtc = replace "${setupEtcScript}" "${liveSetupEtcScript}" (
    replace "${config.system.build.etc}/etc" "\"$(realpath \"$1\")\"" upstreamSetupEtc
  );
  upstreamSetupEtc = config.system.build.etcActivationCommands;
  # A new nixpkgs can change the text, and then nothing would be replaced. With the overlay, NixOS has no such script.
  replace =
    from: to: text:
    let
      new = lib.replaceStrings [ from ] [ to ] text;
      lost = new == text && !config.system.etc.overlay.enable;
    in
    lib.throwIf lost "nix/machine.nix: NixOS no longer has this text: ${from}" new;
  # Use the files of the NixOS module, with one link per file even in the base.
  # An undo must never try to replace a folder holding a hand-written rule with a link.
  entries = target: {
    inherit target;
    source = "${config.environment.etc.${target}.source}/*";
  };
  fonts = config.environment.etc.fonts.source;
  setupEtcScript = ../core/nixos/modules/system/etc/setup-etc.pl;
  # NixOS deletes a link to a folder before it makes the new one. Here systemd reads its units at the same time.
  # Without /etc/systemd/system it loses D-Bus, and nobody can log in. Rename replaces such a link in one step.
  liveSetupEtcScript = builtins.toFile "setup-etc.pl" (
    replace "-l $_ && -d $target" "-l $_ && -d $target && ! -l $target" (
      builtins.readFile setupEtcScript
    )
  );
in
{
  # This is the base system. "agos apply" adds the part that is in the config, see compose/.
  system.build.agosIndex = index;
  system.build.agosPorts = portRules (lib.optionalString machine.ssh openSsh) (
    lib.optionalString machine.ssh forwardSsh
  );
  system.systemBuilderCommands = ''
    mkdir $out/agos
    mkdir -p $out/home/agents/codex
    ln -s ${codex} $out/home/agents/codex/config.toml
    ln -s ${index} $out/agos/packages
    ln -s ${recipes} $out/agos/downloads
    ln -s ${builtins.toFile "machine.json" (builtins.toJSON machine)} $out/agos/machine.json
    ln -s ${lib.getExe (pkgs.callPackage ./compose.nix { })} $out/agos/compose
    ln -s ${lib.getExe pkgs.openssl} $out/agos/openssl
    # Archive download recipes in nix/downloads.nix point SSL_CERT_FILE at plain pkgs.cacert.
    ln -s ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt $out/agos/ca-bundle.crt
    ln -s ${config.system.build.agosPorts} $out/agos/ports4
    ln -s ${config.system.build.agosPorts} $out/agos/ports6
    ln -s ${./agos/nix.py} $out/agos/nix.py
    ln -s ${pkgs.writeShellScript "agos-setup-etc" setupEtc} $out/agos/setup-etc
    ln -s ${steps} $out/agos/run-steps
    find -L ${config.system.build.modulesClosure}/lib/modules -name '*.ko*' -printf '%f\n' \
      | sed 's/\.ko.*//;s/-/_/g' | sort -u >$out/agos/initrd-modules
    ln -s ${box.more}/lib $out/agos/more-libs
    ln -s ${box.desktop}/lib $out/agos/desktop-libs
  '';
  environment.etc."udev/rules.d".enable = false;
  environment.etc."agos-rules" = entries "udev/rules.d";
  environment.etc."dbus-1".enable = false;
  environment.etc."agos-bus" = entries "dbus-1";
  fonts.packages = [
    pkgs.dejavu_fonts
    pkgs.noto-fonts-color-emoji
  ];
  # The NixOS aliases bind more strongly than a <prefer> in the machine's conf.d.
  fonts.fontconfig.defaultFonts = {
    sansSerif = [ ];
    serif = [ ];
    monospace = [ ];
  };
  environment.etc.fonts.enable = false;
  environment.etc."fonts/fonts.conf".source = "${fonts}/fonts.conf";
  environment.etc."fonts/2.11".source = "${fonts}/2.11";
  environment.etc."fonts/conf.d".source = "${fonts}/conf.d/*";
  services.dbus.packages = [
    "/run/current-system/tools"
    "/run/current-system"
  ];
  # The lock of a switch. It is there from the start, so that nobody who only asks for it makes a new file later.
  systemd.tmpfiles.settings.agos-lock."/run/agos-activate.lock".f = {
    mode = "0600";
    user = "root";
    group = "root";
  };
  # The files of an unconfirmed system must not yet delete anything.
  systemd.services.systemd-tmpfiles-clean.serviceConfig.ExecCondition =
    "${lib.getExe' pkgs.util-linux "flock"} --nonblock /run/agos-activate.lock ${lib.getExe' pkgs.coreutils "true"}";
  # Once activation has set current-system, the links in /etc can follow it through later switches.
  boot.postBootCommands = "ln -sfnT /run/current-system/etc /etc/static";
  # The services of the config, before those of the base.
  boot.extraSystemdUnitPaths = [ "/run/current-system/units" ];
  systemd.slices.agos.sliceConfig = memory;
  systemd.tmpfiles.rules = [
    "d /run/agos/keys 0700 root root -"
    "L /run/systemd/user - - - - /run/current-system/home/units"
  ];
  systemd.paths.agos-keys = {
    wantedBy = [ "paths.target" ];
    pathConfig.PathChanged = "/run/agos/keys";
    startLimitIntervalSec = 0;
  };
  systemd.services.agos-keys = refreshKeys // {
    description = "Start services with their new keys";
    onSuccess = [ "agos-keys-check.service" ];
  };
  # PathChanged can miss a rename between the last stat and the exit of the service.
  # Check once with the path watching again, before handling the next notification.
  systemd.services.agos-keys-check = refreshKeys // {
    description = "Check for keys replaced during a restart";
    before = [ "agos-keys.service" ];
  };
  # firewall-start runs with -e and has yet to block anything. Only link a closed chain here.
  # Some bad rules load in a chain but then prevent the jump from INPUT. Load the config after
  # that jump is in place, both on start and on reload.
  networking.firewall.extraCommands = ''
    jump() {
      "$table" -w -C FORWARD "$@" -j agos-forward 2>/dev/null || "$table" -w -I FORWARD "$@" -j agos-forward
    }
    for table in iptables ip6tables; do
      "$table-restore" -w --noflush <${closedPorts} || { echo "$table-restore could not link agos-ports" >&2; continue; }
      jump -o podman+
      jump -m conntrack --ctstate DNAT
    done
  '';
  # Drop references to chains like nixos-fw-accept before NixOS recreates them.
  networking.firewall.extraStopCommands = "ip46tables -F agos-ports 2>/dev/null || true";
  systemd.services.firewall.serviceConfig = {
    ExecStartPost = loadPorts;
    ExecReload = lib.mkAfter [ loadPorts ];
  };
  # Not on a machine: what evaluates or installs NixOS, and the manual of Nix.
  system.disableInstallerTools = true;
  documentation.doc.enable = false;
  documentation.info.enable = false;
  # The tools of the config. After what a user installed, and before the base system.
  environment.profiles = lib.mkOrder 1400 [ "/run/current-system/tools" ];
  # libmount searches sw/bin (not tools/bin) for mount/umount filesystem helpers.
  environment.extraSetup = ''
    for helper in mount.nfs mount.nfs4 umount.nfs umount.nfs4 mount.cifs mount.smb3; do
      ln -sfn "/run/current-system/tools/bin/$helper" "$out/bin/$helper"
    done
  '';

  system.nixos.label = lib.trim (builtins.readFile ../version.txt);
  environment.etc."agos/version".text = config.system.nixos.label;
  environment.etc."agos/server".source = ./server.sh;
  environment.etc."agos/maker-agents".source = ./maker-agents.sh;
  environment.etc."agos/maker-agents.json".text = builtins.toJSON (
    lib.importJSON ./downloads.json // lib.importJSON ./maker-agents.json
  );
  environment.etc."agos/tailscale".source = ./tailscale.sh;
  environment.etc."agos/db-lib.sh".source = ./db-lib.sh;
  environment.etc."agos/postgres".source = ./postgres.sh;
  environment.etc."agos/postgres-setup".source = ./postgres-setup.sh;
  environment.etc."agos/redis".source = ./redis.sh;
  # Who may sign a release. setup/github.sh makes the key.
  environment.etc."agos/release.pub".source = lib.mkDefault ./release.pub;
  # A global setting that the agent writes must still win.
  environment.etc.gitconfig.text = ''
    [include]
      path = /run/current-system/home/git/config
  '';
  # These read the active profile before each shell reads the user's own files.
  environment.etc."bashrc.local".source = ./shell/bashrc;
  environment.etc."agos/bash-env".source = ./shell/bash-env;
  environment.etc."zshenv.local".source = ./shell/zshenv;
  environment.etc.zshrc.source = ./shell/zshrc;
  environment.etc."fish/config.fish".source = ./shell/config.fish;
  environment.etc."systemd/user-environment-generators/20-agos".source =
    pkgs.writeShellScript "agos-user-environment" (builtins.readFile ./shell/user-environment);
  # After NixOS sets PATH in 50-systemd-path.conf, before the user's later overrides.
  environment.etc."environment.d/60-agos.conf".text = ''PATH="$__AGOS_PATH$PATH"'';
  # OpenSSH rejects group/world-writable or non-owner/non-root ~/.ssh/config; including the
  # profile's outbound SSH config here keeps ~/.ssh/config unmanaged and writable for user
  # overrides (which OpenSSH reads first and applies before /etc/ssh/ssh_config).
  programs.ssh.extraConfig = ''
    Include /etc/ssh/ssh_config.d/00-agos-build.conf
    Include /etc/ssh/ssh_config.d/*.conf
    Include /run/current-system/home/ssh/config
    Host *
      GlobalKnownHostsFile /etc/ssh/ssh_known_hosts /run/current-system/home/ssh/known_hosts
  '';
  systemd.services."user@".after = [ "agos-home.service" ];
  systemd.services.agos-home = {
    description = "Link the home files of the running system";
    wantedBy = [ "multi-user.target" ];
    before = [
      "network.target"
      "sshd.service"
    ];
    serviceConfig = {
      Type = "oneshot";
      User = "agent";
      TimeoutStartSec = 30;
      ExecStart = "${lib.getExe agos.home} link /run/current-system";
    };
  };
  # The updater installs a release only if agos-check passes on it, and goes back if not.
  systemd.services.agos-update = {
    description = "Install the newest agOS release";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    # A switch must not stop the update that does it.
    restartIfChanged = false;
    stopIfChanged = false;
    serviceConfig = {
      Type = "oneshot";
      ExecStart = lib.getExe agos.update;
    };
  };
  systemd.timers.agos-update = {
    enable = machine.auto_update;
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "2min";
      OnUnitActiveSec = "10min";
      RandomizedDelaySec = "1min";
    };
  };

  # How agents hear about boxes.
  environment.etc."claude-code/CLAUDE.md".source = ../boxes/for-agents.md;
  # Compose adds the profile's links next to the machine's own files.
  environment.etc."codex/config.toml".source = "/run/current-system/home/agents/codex/config.toml";
  # Throws away the boxes that nobody needs, and after a power cut what is left of them.
  systemd.user.services.agos-box-clean = {
    description = "Throw away old boxes";
    unitConfig.ConditionPathExists = "%h/.local/share/agos-box";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${lib.getExe box} clean";
    };
  };
  systemd.user.timers.agos-box-clean = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnStartupSec = "1s";
      OnUnitActiveSec = "5min";
    };
  };

  networking.hostName = machine.name;
  time.timeZone = "UTC";
  system.stateVersion = machine.state_version;
  environment.systemPackages = [
    pkgs.blood
    agos.main
    agos.helloScreen
    agos.apply
    agos.evaluate
    agos.home
    agos.mcp
    agos.undo
    agos.check
    agos.activate
    agos.search
    agos.update
    box
  ];

  boot.loader = {
    grub = lib.mkIf (bios != null) {
      enable = true;
      device = bios.disk;
      configurationLimit = 20;
      extraInstallCommands = startProfile "/boot/grub/grub.cfg";
    };
    systemd-boot = lib.mkIf (bios == null) {
      enable = true;
      configurationLimit = 20;
      # A new system that does not start three times gives way to the last good one.
      bootCounting.enable = true;
      extraInstallCommands = startProfile "/boot/loader/entries/nixos-*.conf";
    };
    efi.canTouchEfiVariables = bios == null;
  };
  fileSystems = {
    "/" = {
      device = "/dev/disk/by-label/agos-root";
      fsType = "xfs"; # cheap file copies for worktrees
    };
  }
  // lib.optionalAttrs (bios == null) {
    "/boot" = {
      device = "/dev/disk/by-label/AGOS-BOOT";
      fsType = "vfat";
      options = [ "umask=0077" ];
    };
  };

  # Access: SSH with a key. Agents are root on their own machine.
  services.openssh = {
    openFirewall = false;
    enable = true;
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      # agos-check tries logins that must fail. Without this, sshd blocks the machine itself after some.
      PerSourcePenaltyExemptList = "127.0.0.1,::1";
    };
  };
  users.mutableUsers = false;
  users.groups.plugdev = { };
  users.groups.adbusers = { };
  users.users.agent = {
    isNormalUser = true;
    linger = true; # services go on after logout
    extraGroups = [
      "wheel"
      "kvm"
      "video"
      "render"
      "plugdev"
      "adbusers"
      "dialout"
    ];
    openssh.authorizedKeys.keys = machine.ssh_keys;
  };
  # Android USB access (supplements systemd's built-in 70-uaccess.rules for dc0201/ff4201/ff4203;
  # android-udev-rules was removed in nixpkgs 26.11).
  # iOS usbmuxd rules activate usbmuxd.service on demand so it never idles at boot.
  services.udev.extraRules = ''
    SUBSYSTEM=="usb", ENV{ID_USB_INTERFACES}=="*:ff4201:*|*:ff4203:*|*:dc0201:*", MODE="0660", GROUP="adbusers", TAG+="uaccess"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="18d1", MODE="0660", GROUP="adbusers", TAG+="uaccess"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="04e8", MODE="0660", GROUP="adbusers", TAG+="uaccess"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="22b8", MODE="0660", GROUP="adbusers", TAG+="uaccess"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="0bb4", MODE="0660", GROUP="adbusers", TAG+="uaccess"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="2717", MODE="0660", GROUP="adbusers", TAG+="uaccess"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="2a70", MODE="0660", GROUP="adbusers", TAG+="uaccess"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ATTR{idVendor}=="12d1", MODE="0660", GROUP="adbusers", TAG+="uaccess"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ENV{PRODUCT}=="5ac/12[9a][0-9a-f]/*|5ac/190[1-5]/*|5ac/8600/*", TAG+="systemd"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ENV{PRODUCT}=="5ac/12[9a][0-9a-f]/*|5ac/190[1-5]/*", ACTION=="add", ENV{USBMUX_SUPPORTED}="1", ATTR{bConfigurationValue}="0", OWNER="usbmux", ENV{SYSTEMD_WANTS}="usbmuxd.service"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ENV{PRODUCT}=="5ac/8600/*", ACTION=="add", ENV{USBMUX_SUPPORTED}="1", ATTR{bConfigurationValue}="1", OWNER="usbmux", ENV{SYSTEMD_WANTS}="usbmuxd.service"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ENV{PRODUCT}=="5ac/12[9a][0-9a-f]/*|5ac/190[1-5]/*|5ac/8600/*", ACTION=="bind", ENV{USBMUX_SUPPORTED}="1", OWNER="usbmux"
    SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_device", ENV{PRODUCT}=="5ac/12[9a][0-9a-f]/*|5ac/190[1-5]/*|5ac/8600/*", ACTION=="remove", RUN+="${usbmuxd}/bin/usbmuxd -x"
  '';
  services.usbmuxd = {
    enable = true;
    package = usbmuxd;
  };
  systemd.services.usbmuxd = {
    # Activated on demand by udev when an Apple USB device attaches; stays inactive at boot.
    wantedBy = lib.mkForce [ ];
    serviceConfig = {
      ExecStartPre = lib.mkForce [ ];
      ExecStart = lib.mkForce "${usbmuxd}/bin/usbmuxd --user usbmux --systemd";
    };
  };
  # Static ARM64 binfmt handler with fixBinary so containers and builds run aarch64-linux natively.
  boot.binfmt.registrations.aarch64-linux = utils.binfmtMagics.aarch64-linux // {
    interpreter = "${qemuAarch64}/bin/qemu-aarch64";
    preserveArgvZero = true;
    fixBinary = true;
    wrapInterpreterInShell = false;
  };
  security.sudo.wheelNeedsPassword = false;
  security.sudo.extraConfig = ''
    Defaults secure_path="/run/wrappers/bin:/run/current-system/tools/bin:/nix/var/nix/profiles/default/bin:/run/current-system/sw/bin"
    @includedir /etc/sudoers.d
  '';
  # A test machine may have no key and no password.
  users.allowNoPasswordLogin = machine.role == "Test";
  # Append after the include so an owner's extra-platforms still leaves arm64 available.
  nix.extraOptions = ''
    !include agos.conf
    extra-extra-platforms = aarch64-linux
  '';
  nix.settings = {
    experimental-features = [
      "nix-command"
      "flakes"
    ];
    trusted-users = [ "agent" ];
  };
  # "nixpkgs" means the version of this system, for "nix shell nixpkgs#gimp" and "nix-shell -p gimp". So
  # they download only what the machine does not have.
  nix.registry.nixpkgs.to = {
    type = "github";
    owner = "NixOS";
    repo = "nixpkgs";
    inherit (nixpkgsPath) rev narHash;
  };
  nix.nixPath = [ "nixpkgs=flake:nixpkgs" ];

  environment.etc."claude-code/managed-settings.json".text = builtins.toJSON {
    # The system updates Claude Code. By itself it would put a second one in the home folder.
    env = {
      DISABLE_UPDATES = "1";
      DISABLE_INSTALLATION_CHECKS = "1";
      FORCE_AUTOUPDATE_PLUGINS = "1";
    };
    # It runs a command without a question, and the mode of a session wins (--permission-mode). Not
    # "denyInsteadOfPrompting": that also turns off the questions that GOAT answers itself.
    permissions.defaultMode = "bypassPermissions";
    skipDangerousModePermissionPrompt = true;
  };

  # Foreign scripts often use #!/bin/bash. A symlink costs nothing (unlike envfs).
  system.activationScripts.binbash = lib.stringAfter [ "stdio" ] ''
    mkdir -p /bin
    chmod 0755 /bin
    ln -sfn "${pkgs.bashInteractive}/bin/bash" /bin/.bash.tmp
    mv /bin/.bash.tmp /bin/bash
  '';

  # Programs that are not from nixpkgs, such as npm, pip/uv, Playwright, and Android SDK downloads, find a loader
  # and the libraries they expect in interactive, SSH, and PAM sessions. Reuse the box's desktop library links
  # via /run/current-system/agos/ (unsafeDiscardReferences keeps chromium and mesa out of the base closure, and
  # symlinks follow updates/rollbacks for lingering user services) plus core libraries already in the base closure.
  programs.nix-ld = {
    enable = true;
    libraries = with pkgs; [
      expat
      glib
      ncurses
      sqlite
    ];
  };
  environment.sessionVariables = {
    NIX_LD_LIBRARY_PATH = lib.mkForce (
      lib.concatStringsSep ":" [
        "/run/current-system/agos/more-libs"
        "/run/current-system/agos/desktop-libs"
        "/run/current-system/sw/share/nix-ld/lib"
        "/run/opengl-driver/lib"
      ]
    );
    PLAYWRIGHT_BROWSERS_PATH = "$HOME/.cache/ms-playwright";
    # Keep uv off nixpkgs python3 so standalone Python uses /lib64/ld-linux-x86-64.so.2 (nix-ld).
    UV_PYTHON_PREFERENCE = "only-managed";
    APPIMAGE_EXTRACT_AND_RUN = "1";
  };
  virtualisation.podman = {
    enable = true;
    dockerCompat = true;
    defaultNetwork.settings.dns_enabled = true;
  };
  # Point Docker-API tools (Compose, Testcontainers, SDKs) at the rootless Podman socket.
  # systemd.user.sockets.podman keeps it listening with default 5 s idle exit on podman.service.
  environment.extraInit = ''
    if [ -z "''${DOCKER_HOST:-}" ] && [ -n "''${XDG_RUNTIME_DIR:-}" ] && [ -S "$XDG_RUNTIME_DIR/podman/podman.sock" ] && [ "$(id -u)" != 0 ]; then
      export DOCKER_HOST="unix://$XDG_RUNTIME_DIR/podman/podman.sock"
    fi
  '';
  # Scope systemd --user DOCKER_HOST to non-root sessions (cannot check socket here: it binds later).
  environment.etc."systemd/user-environment-generators/60-podman-docker-host".source =
    pkgs.writeShellScript "60-podman-docker-host" ''
      if [ -z "''${DOCKER_HOST:-}" ] && [ -n "''${XDG_RUNTIME_DIR:-}" ] && [ "$(${lib.getExe' pkgs.coreutils "id"} -u)" != 0 ]; then
        printf 'DOCKER_HOST=unix://%s/podman/podman.sock\n' "$XDG_RUNTIME_DIR"
      fi
    '';

  # It ends programs by its own rules. The limits above decide instead.
  systemd.oomd.enable = false;

  # The option manual takes seconds to build, and agents search the modules instead.
  documentation.nixos.enable = false;

  # Nobody is there to wake it or restart it.
  systemd.sleep.settings.Sleep = {
    AllowSuspend = false;
    AllowHibernation = false;
    AllowHybridSleep = false;
    AllowSuspendThenHibernate = false;
  };
  services.logind.settings.Login.HandleLidSwitch = "ignore";
  powerManagement.cpuFreqGovernor = "performance";
  systemd.settings.Manager = {
    DefaultLimitNOFILE = "65536:1048576";
  }
  // lib.optionalAttrs (machine.watchdog_secs > 0) {
    RuntimeWatchdogSec = "${toString machine.watchdog_secs}s";
    RebootWatchdogSec = "2min";
  };
  boot.kernel.sysctl = {
    "kernel.panic" = 10;
    "kernel.panic_on_oops" = 1;
    "fs.inotify.max_user_watches" = 524288;
    "fs.inotify.max_user_instances" = 1024;
    "vm.max_map_count" = 1048576;
  };

  # Agents fill /tmp, so it stays on the disk.
  boot.tmp.useTmpfs = false;
  boot.tmp.cleanOnBoot = true;
  zramSwap.enable = true;
  systemd.services.agos-swap-clean = {
    description = "Remove unused agOS swap files and prepare a configured swap file";
    wantedBy = [ "swap.target" ];
    before = [ "swap.target" ];
    after = [ "systemd-remount-fs.service" ];
    unitConfig = {
      DefaultDependencies = false;
      ConditionPathExists = "|/run/current-system/agos/swap";
      ConditionPathExistsGlob = "|/var/lib/agos/swap-*";
    };
    path = [
      pkgs.coreutils
      pkgs.util-linux
    ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "agos-swap-clean" ''
        set -euo pipefail
        keep=""
        keep_gb=""
        if [[ -f /run/current-system/agos/swap ]]; then
          while read -r kind a b _; do
            if [[ $kind == file ]]; then
              keep=$a
              keep_gb=$b
            fi
          done </run/current-system/agos/swap
        fi
        active_swap() {
          local dev _
          while read -r dev _; do
            [[ $dev == "$1" ]] && return 0
          done </proc/swaps
          return 1
        }
        shopt -s nullglob
        for f in /var/lib/agos/swap-*; do
          [[ $f != "$keep" ]] || continue
          active_swap "$f" && continue
          rm -f "$f"
        done
        if [[ -n $keep && ! -e $keep ]]; then
          read -r size avail < <(df -B1 --output=size,avail / | tail -n 1)
          need=$((keep_gb * 1024 * 1024 * 1024))
          if ((avail > need && (avail - need) * 4 >= size)); then
            install -d -m 0755 /var/lib/agos
            tmp="$keep.new"
            rm -f "$tmp"
            trap 'rm -f "$tmp"' EXIT
            fallocate -l "$need" "$tmp"
            chmod 0600 "$tmp"
            mkswap -q "$tmp" >/dev/null
            sync "$tmp"
            mv -fT "$tmp" "$keep"
            sync /var/lib/agos
            trap - EXIT
          fi
        fi
      '';
    };
  };
  # A runaway program dies, and SSH lives on. What agents start runs in one of three places: their own
  # programs, containers of root, and Nix builds, where one dead build must not stop the others.
  # Protect system.slice (systemd and sshd) from reclaim while a slice swaps to disk.
  systemd.slices.system.sliceConfig = {
    MemoryLow = "128M";
  };
  systemd.slices.user.sliceConfig = memory;
  systemd.slices.machine.sliceConfig = memory;
  systemd.services.nix-daemon.serviceConfig = memory // {
    OOMPolicy = "continue";
  };
}
