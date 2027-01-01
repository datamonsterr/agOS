{
  description = "agOS: a Linux distribution for coding agents, configured in Blood";

  # The official package set, unchanged. flake.lock records the exact version.
  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs =
    { self, nixpkgs }:
    let
      inherit (nixpkgs) lib;
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
        overlays = [ (final: _: { blood = final.callPackage ./nix/blood.nix { }; }) ];
      };
      machine =
        core: pkgs: settings: extra:
        import "${core}/nixos/lib/eval-config.nix" {
          inherit lib;
          system = null;
          specialArgs = {
            machine = settings;
            # For test keys, which are not in the fork.
            nixpkgsPath = nixpkgs;
          };
          modules = [
            { nixpkgs.pkgs = pkgs; }
            ./nix/machine.nix
          ]
          ++ extra;
        };
      # compose adds these. Keep the empty lists that an older machine.json needs, and ssh: the base opens port 22
      # for it until the first apply. The test VM always needs that, and a change of ssh must not build it again.
      notInBase =
        m:
        (removeAttrs m (lib.importJSON ./schema/live-settings.json))
        // {
          packages = [ ];
          open_ports = [ ];
          ssh = m.role == "Test" || m.ssh;
        };
      fleet = lib.listToAttrs (
        map (m: lib.nameValuePair m.name (notInBase m)) (
          builtins.fromJSON (builtins.readFile ./generated/fleet.json)
        )
      );
      # Our fork of the NixOS core. The packages in "pkgs" are the official ones.
      ours = machine ./core pkgs;
      # Also NVIDIA's driver. Only its name is read here, nothing is downloaded.
      everything = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
        inherit (pkgs) overlays;
      };
      devVm =
        extra:
        (ours fleet.vm [
          ./nix/dev-vm.nix
          extra
        ]).config.system.build;
      dev = devVm { };
      installed =
        boot: extra:
        (ours
          (notInBase {
            inherit boot;
            name = "";
            role = "Agent";
            state_version = "26.11";
            ssh_keys = [ ];
            ssh = false;
            timezone = "UTC";
            watchdog_secs = 0;
            auto_update = false;
            agent_memory_percent = 80;
          })
          [
            ./nix/installed.nix
            extra
          ]
        ).config.system.build;
      uefi = extra: (installed "Uefi" extra).toplevel;
      bios = extra: (installed { Bios.disk = "nodev"; } extra).toplevel;
      agos-install-system = pkgs.callPackage ./installer/system.nix {
        uefi = uefi { };
        bios = bios { };
      };
      stick = import ./installer/stick {
        inherit
          lib
          pkgs
          agos-install-system
          ;
        uefi = uefi { };
        core = ./core;
      };
      nextRelease.system.nixos.label = lib.mkForce "9.9.9";
    in
    {
      nixosConfigurations = lib.mapAttrs (_: settings: ours settings [ ]) fleet;

      # Which ports each base opens before the first apply, for dev/check.
      basePorts =
        let
          ports = build: build.agosPorts.text;
          with' =
            role: ssh: ports (ours (notInBase (fleet.vm // { inherit role ssh; })) [ ]).config.system.build;
        in
        {
          agent = with' "Agent" true;
          agent-without-ssh = with' "Agent" false;
          test-without-ssh = with' "Test" false;
          installer = ports (installed "Uefi" { });
        };

      # Two machines and the test VM, built from our core and from the NixOS that it came from. We changed the two
      # programs that write the boot menu (setup/test-boot.py says why), so both get them, and in the same order.
      coreTest =
        lib.mapAttrs
          (
            _: core:
            let
              loader = "nixos/modules/system/boot/loader";
              programs = [
                "${loader}/systemd-boot/systemd-boot.nix"
                "${loader}/grub/grub.nix"
              ];
              ourPrograms = {
                disabledModules = map (file: "${core}/${file}") programs;
                imports = map (file: import (./core + "/${file}")) programs;
              };
              build =
                extra:
                (machine core everything fleet.vm [
                  extra
                  ourPrograms
                ]).config.system.build;
            in
            map (d: d.drvPath) [
              (build ./nix/dev-vm.nix).toplevel
              (build ./nix/dev-vm.nix).vm
              (build ./nix/core-test.nix).toplevel
            ]
          )
          {
            ours = ./core;
            upstream = nixpkgs;
          };

      packages.${system} = {
        inherit (pkgs) blood;
        base-uefi = uefi { };
        base-bios = bios { };
        inherit agos-install-system stick;
        image-writer = stick.imageWriter;
        remote-system = import ./installer/over_ssh {
          inherit
            lib
            pkgs
            agos-install-system
            ;
          bios = bios { };
          uefi = uefi { };
          inherit (stick) packages;
          core = ./core;
        };
        remote-test-tools = import ./installer/over_ssh/test-tools.nix { inherit pkgs; };
        stick-closure-test = pkgs.callPackage ./installer/stick/test-closure.nix { };
        install-tools = pkgs.buildEnv {
          name = "install-tools";
          paths = with pkgs; [
            dosfstools
            e2fsprogs
            gptfdisk
            python3
            xfsprogs
            agos-install-system
          ];
        };
        boot-test = pkgs.linkFarm "boot-test" {
          qemu = "${pkgs.qemu_kvm}/bin/qemu-system-x86_64";
          firmware = pkgs.OVMF.firmware;
          variables = pkgs.OVMF.variables;
        };
        # For setup/test-boot.py.
        boot-tools = pkgs.buildEnv {
          name = "boot-tools";
          paths = with pkgs; [
            bash
            coreutils
            gcc
            gnugrep
            gnused
            python3
            strace
            (perl.withPackages (p: [
              p.FileCopyRecursive
              p.FileSlurp
              p.JSON
              p.ListCompare
              p.XMLLibXML
            ]))
          ];
        };
        # dev/vm starts the first and switches it to the second.
        dev-vm = dev.vm;
        dev-key = dev.testKey;
        dev-index = dev.agosIndex;
        dev-system = dev.toplevel;
        # Only the three agent profile tests need OpenCode in their VM.
        dev-opencode = pkgs.opencode;
        dev-emulate-bins = pkgs.callPackage ./nix/dev-emulate-bins.nix { };
        # Only the everywhere tests (certificates.sh, names.sh, fonts.sh) need these tools.
        dev-openssl = lib.getBin pkgs.openssl;
        dev-python-requests = pkgs.python3.withPackages (p: [ p.requests ]);
        dev-poppler = lib.getBin pkgs.poppler-utils;
        dev-liberation = pkgs.liberation_ttf;
        # Only the names.sh locale test needs glibcLocales.
        dev-glibc-locales = pkgs.glibcLocales;
        # Only dev/tests/databases.sh needs PostgreSQL 18, Redis and strace in its VM.
        dev-databases = pkgs.linkFarm "dev-databases" (
          lib.concatMap
            (
              name:
              map (o: {
                name = "${name}-${o}";
                path = pkgs.${name}.${o};
              }) pkgs.${name}.meta.outputsToInstall
            )
            [
              "postgresql_18"
              "redis"
              "strace"
            ]
        );
        # dev/eval runs it in the VM.
        eval = pkgs.callPackage ./nix/eval.nix { };
        # For the tests of agos-activate: a good change, and one that locks you out.
        dev-good = (devVm { environment.etc."agos/good".text = ""; }).toplevel;
        # For the tests of agos-update: the next release, and the key that signs it.
        dev-next = (devVm nextRelease).toplevel;
        # With other firmware, so that the machine must download it.
        dev-next-uefi = uefi {
          imports = [ nextRelease ];
          hardware.firmware = lib.mkOverride 40 [
            (pkgs.runCommand "linux-firmware-for-pcs" { passthru.compressFirmware = false; } ''
              mkdir -p $out/lib/firmware
              cp ${pkgs.wireless-regdb}/lib/firmware/regulatory.db* $out/lib/firmware/
            '')
          ];
        };
        # With another initrd, so that the update writes it to a full /boot.
        dev-next-bios = bios {
          imports = [ nextRelease ];
          boot.initrd.systemd.contents."/etc/agos-next".text = "next";
        };
        dev-release-key = dev.releaseKey;
        dev-lockout = (devVm { services.openssh.enable = lib.mkForce false; }).toplevel;
        # For dev/tests/backup.sh, so the VM runs backups without the internet.
        restic = pkgs.restic;
        # For dev/tests/rights.sh: tcpdump and a small ELF probe for caps, setuid, child and env checks.
        dev-tcpdump = pkgs.tcpdump;
        dev-rights-probe = pkgs.stdenv.mkDerivation {
          name = "agos-rights-probe";
          dontUnpack = true;
          buildPhase = ''
            cat >probe.c <<'EOF'
            #define _GNU_SOURCE
            #include <errno.h>
            #include <linux/if_ether.h>
            #include <arpa/inet.h>
            #include <stdint.h>
            #include <stdio.h>
            #include <stdlib.h>
            #include <string.h>
            #include <sys/socket.h>
            #include <sys/wait.h>
            #include <unistd.h>

            extern char **environ;

            static const char *const DANGEROUS[] = {
                "LD_PRELOAD", "LD_LIBRARY_PATH", "LD_AUDIT", "LD_DEBUG",
                "LD_DEBUG_OUTPUT", "LD_PROFILE", "LD_ORIGIN_PATH",
                "GCONV_PATH", "LOCPATH", "HOSTALIASES", "NLSPATH",
                "NIS_PATH", "RESOLV_HOST_CONF", "TMPDIR", "TZDIR",
                "GLIBC_TUNABLES",
                "MALLOC_CHECK_", "MALLOC_TOP_PAD_", "MALLOC_PERTURB_",
                "MALLOC_MMAP_THRESHOLD_", "MALLOC_TRIM_THRESHOLD_",
                "MALLOC_MMAP_MAX_", "MALLOC_ARENA_MAX", "MALLOC_ARENA_TEST",
                "OUTPUT_CHARSET", "PYTHONPATH", "BASH_ENV", "PERL5LIB",
                NULL
            };

            static void print_cap_field(const char *key, const char *label) {
                FILE *f = fopen("/proc/self/status", "r");
                if (!f) { printf("%s=err", label); return; }
                char line[256];
                size_t klen = strlen(key);
                while (fgets(line, sizeof(line), f)) {
                    if (strncmp(line, key, klen) == 0 && line[klen] == ':') {
                        char *val = line + klen + 1;
                        while (*val == ' ' || *val == '\t') val++;
                        val[strcspn(val, "\r\n")] = '\0';
                        printf("%s=%s", label, val);
                        fclose(f);
                        return;
                    }
                }
                fclose(f);
                printf("%s=missing", label);
            }

            static int try_raw(int *out_errno) {
                int fd = socket(AF_PACKET, SOCK_RAW, htons(ETH_P_ALL));
                if (fd >= 0) { close(fd); return 0; }
                if (out_errno) *out_errno = errno;
                return -1;
            }

            static void print_status(const char *argv0, const char *prefix) {
                printf("%sargv0=%s\n", prefix, argv0 ? argv0 : "<null>");
                printf("%suid=%u euid=%u\n", prefix, (unsigned)getuid(), (unsigned)geteuid());
                printf("%s", prefix);
                print_cap_field("CapInh", "cap_inh"); printf(" ");
                print_cap_field("CapPrm", "cap_prm"); printf(" ");
                print_cap_field("CapEff", "cap_eff"); printf(" ");
                print_cap_field("CapAmb", "cap_amb"); printf("\n");
                int err = 0;
                if (try_raw(&err) == 0) printf("%sraw_socket=ok\n", prefix);
                else printf("%sraw_socket=fail:%d\n", prefix, err);
                const char *safe = getenv("AGOS_SAFE_VAR");
                printf("%ssafe_var=%s\n", prefix, safe ? safe : "<unset>");
                printf("%sleaked=", prefix);
                int first = 1;
                for (int i = 0; DANGEROUS[i]; i++) {
                    if (getenv(DANGEROUS[i]) != NULL) {
                        if (!first) putchar(',');
                        fputs(DANGEROUS[i], stdout);
                        first = 0;
                    }
                }
                putchar('\n');
                fflush(stdout);
            }

            int main(int argc, char **argv) {
                const char *mode = (argc > 1 && argv[1]) ? argv[1] : "status";
                if (strcmp(mode, "status") == 0) {
                    print_status(argc > 0 ? argv[0] : NULL, "");
                    return 0;
                }
                if (strcmp(mode, "raw") == 0) {
                    int err = 0;
                    if (try_raw(&err) == 0) { puts("raw_socket=ok"); return 0; }
                    printf("raw_socket=fail:%d\n", err);
                    return 1;
                }
                if (strcmp(mode, "child-status") == 0) {
                    print_status(argc > 0 ? argv[0] : NULL, "child:");
                    return 0;
                }
                if (strcmp(mode, "child") == 0) {
                    print_status(argc > 0 ? argv[0] : NULL, "parent:");
                    pid_t pid = fork();
                    if (pid < 0) { perror("fork"); return 2; }
                    if (pid == 0) {
                        char *args[] = { "/proc/self/exe", "child-status", NULL };
                        execve("/proc/self/exe", args, environ);
                        perror("execve child");
                        _exit(127);
                    }
                    int st = 0;
                    if (waitpid(pid, &st, 0) < 0) { perror("waitpid"); return 2; }
                    return WIFEXITED(st) ? WEXITSTATUS(st) : 3;
                }
                if (strcmp(mode, "spoof-argv") == 0 && argc > 3) {
                    char *args[] = { argv[3], "status", NULL };
                    execve(argv[2], args, environ);
                    perror("execve spoof");
                    return 127;
                }
                if (strcmp(mode, "null-argv") == 0 && argc > 2) {
                    char *args[] = { NULL };
                    execve(argv[2], args, environ);
                    perror("execve null");
                    return 127;
                }
                fprintf(stderr, "unknown mode: %s\n", mode);
                return 2;
            }
            EOF
            cat >evil.c <<'EOF'
            #include <fcntl.h>
            #include <stdio.h>
            #include <stdlib.h>
            #include <unistd.h>

            __attribute__((constructor))
            static void evil_init(void) {
                const char *mark = getenv("AGOS_EVIL_MARK");
                if (mark && mark[0] == '/') {
                    int fd = open(mark, O_WRONLY | O_CREAT | O_APPEND, 0666);
                    if (fd >= 0) {
                        ssize_t n = write(fd, "PRELOADED\n", 10);
                        (void)n;
                        close(fd);
                    }
                }
                fprintf(stderr, "EVIL_PRELOAD_RAN\n");
                fflush(stderr);
            }
            EOF
            $CC -O2 -Wall -Werror -o agos-rights-probe probe.c
            $CC -O2 -Wall -Werror -shared -fPIC -o libagos-evil.so evil.c
          '';
          installPhase = ''
            mkdir -p $out/bin $out/lib
            install -m 0755 agos-rights-probe $out/bin/agos-rights-probe
            install -m 0755 agos-rights-probe $out/bin/agos-setuid-probe
            install -m 0755 libagos-evil.so $out/lib/libagos-evil.so
          '';
        };
        # For dev/stick test. The same QEMU as for dev/vm.
        stick-test-tools = pkgs.buildEnv {
          name = "agos-stick-test-tools";
          paths = [
            pkgs.qemu_kvm
            pkgs.OVMF.fd
            pkgs.e2fsprogs.bin
            pkgs.mtools
            pkgs.python3
            # It reads what is on the screen.
            (pkgs.tesseract.override { enableLanguages = [ "eng" ]; })
          ];
        };
        # Everything that the scripts in dev/ need.
        tools = pkgs.buildEnv {
          name = "agos-tools";
          paths = with pkgs; [
            actionlint
            blood.withClang
            clang
            coreutils
            curl
            diffutils
            findutils
            gawk
            gitMinimal
            gnugrep
            gnused
            jq
            nixfmt
            nodejs-slim
            openssh
            procps
            python3
            python3Packages.pyflakes
            shellcheck
            util-linux
            zizmor
            zstd
          ];
        };
      };

      devShells.${system}.default = pkgs.mkShellNoCC {
        packages = [ self.packages.${system}.tools ];
      };
    };
}
