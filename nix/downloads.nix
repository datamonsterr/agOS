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
      tar) tar --no-same-owner --delay-directory-restore -xf "$src" -C "$tmp" ;;
      tar.gz | tgz) gzip -dc "$src" | tar --no-same-owner --delay-directory-restore -xf - -C "$tmp" ;;
      tar.xz | txz) xz -dc "$src" | tar --no-same-owner --delay-directory-restore -xf - -C "$tmp" ;;
      zip) unzip -q "$src" -d "$tmp" ;;
      *)
        echo "unsupported archive format '$archive' in $name" >&2
        exit 1
        ;;
    esac
    root="$tmp"
    if [ "$stripRoot" = "1" ]; then
      set -- "$tmp"/*
      if [ "$#" -ne 1 ] || [ -L "$1" ] || [ ! -d "$1" ]; then
        echo "expected a single top-level directory in $name" >&2
        exit 1
      fi
      root="$1"
    fi
    while [ "''${binPath#./}" != "$binPath" ]; do
      binPath="''${binPath#./}"
    done
    case "$binPath" in
      "" | /* | */)
        echo "invalid bin path '$binPath' in $name" >&2
        exit 1
        ;;
    esac
    case "/$binPath/" in
      */../*)
        echo "invalid bin path '$binPath' in $name" >&2
        exit 1
        ;;
    esac
    if ! root_real=$(readlink -f "$root"); then
      echo "missing extraction root in $name" >&2
      exit 1
    fi
    if ! target=$(readlink -e "$root/$binPath"); then
      echo "missing or dangling executable '$binPath' in $name" >&2
      exit 1
    fi
    case "$target" in
      "$root_real"/*) ;;
      *)
        echo "executable '$binPath' escapes extraction root in $name" >&2
        exit 1
        ;;
    esac
    if [ ! -f "$target" ]; then
      echo "executable '$binPath' is not a regular file in $name" >&2
      exit 1
    fi
    mkdir -p "$out"
    cp -a "$root"/. "$out/"
    chmod -R u+w "$out"
    chmod +x "$out/$binPath"
    if [ "$binPath" != "bin/$program" ]; then
      mkdir -p "$out/bin"
      chmod u+w "$out/bin"
      ln -s "../$binPath" "$out/bin/$program"
    fi
  '';
  validProgram =
    program:
    builtins.isString program
    && program != "."
    && program != ".."
    && builtins.match "[A-Za-z0-9._+-]+" program != null;
  archiveTools =
    archive:
    if archive == "tar" then
      [ pkgs.gnutar ]
    else if archive == "tar.gz" || archive == "tgz" then
      [
        pkgs.gnutar
        pkgs.gzip
      ]
    else if archive == "tar.xz" || archive == "txz" then
      [
        pkgs.gnutar
        pkgs.xz.bin
      ]
    else
      [ pkgs.unzip ];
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
        else if !validProgram d.program then
          throw "downloads.${name}: invalid program name '${d.program}'"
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
            # Avoid builtin:fetchurl inside multi-input archive recipes: Nix forks for builtin:fetchurl,
            # which can deadlock with concurrent cache copies (Issue #51). Use curl + cacert from base.
            src = derivation {
              name = "${name}-${d.version}-src";
              system = pkgs.stdenv.hostPlatform.system;
              builder = "${pkgs.bash}/bin/sh";
              args = [
                "-euo"
                "pipefail"
                "-c"
                ''
                  exec "${pkgs.curl.bin}/bin/curl" --fail --location --silent --show-error --retry 3 \
                    --proto '=https,http' --proto-redir '=https,http' --connect-timeout 30 \
                    --speed-limit 1 --speed-time 300 -o "$out" -- "$url"
                ''
              ];
              inherit (d) url;
              outputHash = d.hash;
              outputHashMode = "flat";
              impureEnvVars = lib.fetchers.proxyImpureEnvVars;
              SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
              preferLocalBuild = true;
              allowSubstitutes = false;
            };
          in
          derivation {
            name = "${name}-${d.version}";
            system = pkgs.stdenv.hostPlatform.system;
            builder = "${pkgs.bash}/bin/sh";
            args = [
              "-euo"
              "pipefail"
              "-c"
              unpack
            ];
            preferLocalBuild = true;
            allowSubstitutes = false;
            inherit src archive;
            inherit (d) program;
            binPath = d.bin or d.program;
            stripRoot = if d.stripRoot or false then "1" else "0";
            toolPath = lib.makeBinPath ([ pkgs.coreutils ] ++ archiveTools archive);
          }
          // {
            inherit (d) program;
          };
    in
    if archive == null then single else packed;
in
lib.mapAttrs build entries
