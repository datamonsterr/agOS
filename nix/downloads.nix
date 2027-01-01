# Programs that only their maker may give away, so they are not in the official cache and not in our
# releases. Each is a single file or an archive (tar, tar.gz, tar.xz, zip). Nix downloads it on the
# machine, checks this hash, and for archives extracts it so bin/<program> sits under $out.
{
  lib,
  pkgs ? null,
  entries ? lib.importJSON ./downloads.json,
}:
let
  unpack = ''
    export PATH="$toolPath"
    tmp="$PWD/unpacked"
    mkdir -p "$tmp"
    case "$archive" in
      tar) tar -xf "$src" -C "$tmp" ;;
      tar.gz | tgz) gzip -dc "$src" | tar -xf - -C "$tmp" ;;
      tar.xz | txz) xz -dc "$src" | tar -xf - -C "$tmp" ;;
      zip) unzip -q "$src" -d "$tmp" ;;
      *)
        echo "unsupported archive format '$archive' in $name" >&2
        exit 1
        ;;
    esac
    root="$tmp"
    if [ "$stripRoot" = "1" ]; then
      set -- "$tmp"/*
      if [ "$#" -ne 1 ] || [ ! -d "$1" ]; then
        echo "expected a single top-level directory in $name" >&2
        exit 1
      fi
      root="$1"
    fi
    case "$binPath" in
      "" | /* | .. | ../* | */.. | */..*)
        echo "invalid bin path '$binPath' in $name" >&2
        exit 1
        ;;
    esac
    if [ ! -e "$root/$binPath" ]; then
      echo "missing executable '$binPath' in $name" >&2
      exit 1
    fi
    mkdir -p "$out"
    cp -a "$root"/. "$out/"
    chmod +x "$out/$binPath"
    if [ "$binPath" != "bin/$program" ]; then
      mkdir -p "$out/bin"
      chmod u+w "$out/bin"
      ln -s "../$binPath" "$out/bin/$program"
    fi
  '';
  build =
    name: d:
    let
      archive = d.archive or null;
      single =
        import <nix/fetchurl.nix> {
          name = "${name}-${d.version}";
          inherit (d) url hash;
          executable = true;
        }
        // {
          inherit (d) program;
        };
      packed =
        if pkgs == null then
          throw "downloads.${name}: archive '${archive}' requires pkgs"
        else if
          !lib.elem archive [
            "tar"
            "tar.gz"
            "tgz"
            "tar.xz"
            "txz"
            "zip"
          ]
        then
          throw "downloads.${name}: unsupported archive format '${archive}' (expected tar, tar.gz, tar.xz, or zip)"
        else
          let
            src = import <nix/fetchurl.nix> {
              name = "${name}-${d.version}-src";
              inherit (d) url hash;
            };
          in
          derivation {
            name = "${name}-${d.version}";
            system = pkgs.stdenv.hostPlatform.system;
            builder = "${pkgs.bash}/bin/sh";
            args = [
              "-euc"
              unpack
            ];
            preferLocalBuild = true;
            allowSubstitutes = false;
            inherit src archive;
            inherit (d) program;
            binPath = d.bin or d.program;
            stripRoot = if d.stripRoot or false then "1" else "0";
            toolPath = lib.makeBinPath (
              [ pkgs.coreutils ]
              ++ (
                if archive == "zip" then
                  [ pkgs.unzip ]
                else
                  [
                    pkgs.gnutar
                    pkgs.gzip
                    pkgs.xz.bin
                  ]
              )
            );
          }
          // {
            inherit (d) program;
          };
    in
    if archive == null then single else packed;
in
lib.mapAttrs build entries
