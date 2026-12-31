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
        config.allowUnfreePredicate = p: lib.getName p == "claude-code";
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
      fleet = lib.listToAttrs (
        # The packages of a machine are not part of its base system, see compose/.
        map (m: lib.nameValuePair m.name (m // { packages = [ ]; })) (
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
    in
    {
      nixosConfigurations = lib.mapAttrs (_: settings: ours settings [ ]) fleet;

      # Two machines and the test VM, built from our core and from the NixOS that it came from.
      coreTest =
        lib.mapAttrs
          (
            _: core:
            let
              build = extra: (machine core everything fleet.vm [ extra ]).config.system.build;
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
        # dev/vm starts the first and switches it to the second.
        dev-vm = dev.vm;
        dev-key = dev.testKey;
        dev-system = dev.toplevel;
        # For the tests of agos-activate: a good change, and one that locks you out.
        dev-good = (devVm { environment.etc."agos/good".text = ""; }).toplevel;
        dev-lockout = (devVm { services.openssh.enable = lib.mkForce false; }).toplevel;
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
            openssh
            procps
            shellcheck
            util-linux
            zizmor
          ];
        };
        site = pkgs.runCommand "agos-site" { nativeBuildInputs = [ pkgs.mdbook ]; } ''
          mkdir src
          cp ${./README.md} src/README.md
          cp ${./SPEC.md} src/SPEC.md
          cp ${./CHANGELOG.md} src/CHANGELOG.md
          printf '# agOS\n\n- [agOS](README.md)\n- [Specification](SPEC.md)\n- [Changelog](CHANGELOG.md)\n' >src/SUMMARY.md
          printf '[book]\ntitle = "agOS"\n[output.html]\ngit-repository-url = "https://github.com/datamonsterr/agOS"\n' >book.toml
          mdbook build --dest-dir $out
        '';
      };

      devShells.${system}.default = pkgs.mkShellNoCC {
        packages = [ self.packages.${system}.tools ];
      };
    };
}
