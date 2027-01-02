# Only for dev/tests/emulate.sh. Neither the cross compiler nor the AppImage goes in the base.
{ pkgs }:
let
  cc = pkgs.pkgsCross.aarch64-multiplatform-musl.stdenv.cc;
  runtime = pkgs.fetchurl {
    url = "https://github.com/AppImage/type2-runtime/releases/download/20251108/runtime-x86_64";
    hash = "sha256-L8qLRDySUQ8Ug6iD9gBhrQm0a5eLJjHIB82HOkfsJg0=";
  };
in
pkgs.runCommand "dev-emulate-bins" { } ''
  mkdir -p $out/bin app
  ${cc}/bin/${cc.targetPrefix}cc -static -Os -s -o $out/bin/arm64 -x c - <<'C'
  #include <stdio.h>
  #include <stdlib.h>
  #include <unistd.h>

  int main(void) {
      const char *out = getenv("out");
      if (out) {
          if (!freopen(out, "w", stdout)) return 1;
          puts("built-by-arm64");
          return fclose(stdout) != 0;
      }
      printf("%u:%u\n", getuid(), geteuid());
      return 0;
  }
  C

  printf '#!/bin/sh\necho appimage-42\n' >app/AppRun
  chmod +x app/AppRun
  ${pkgs.squashfsTools}/bin/mksquashfs app app.squashfs -all-root -processors 1
  cat ${runtime} app.squashfs >$out/bin/tiny.AppImage
  chmod +x $out/bin/tiny.AppImage
''
