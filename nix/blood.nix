# The official Blood release, patched to find its libraries on NixOS.
{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  makeWrapper,
  clang,
  mold,
  writeShellScript,
}:
let
  pin = lib.importJSON ../blood-toolchain.json;
  # Linking is most of the time after an edit: 0.45 s with the usual linker, 0.25 s with this one.
  cc = writeShellScript "cc" ''exec ${lib.getExe clang} --ld-path=${lib.getExe' mold "mold"} "$@"'';
in
stdenv.mkDerivation {
  pname = "blood";
  inherit (pin) version;
  src = fetchurl {
    url = "https://github.com/anomalyco/blood/releases/download/v${pin.version}/blood-${pin.version}-linux-x86_64.tar.gz";
    inherit (pin) sha256;
  };
  sourceRoot = ".";
  nativeBuildInputs = [
    autoPatchelfHook
    makeWrapper
  ];
  buildInputs = [ stdenv.cc.cc.lib ];
  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;
  installPhase = ''
    runHook preInstall
    mkdir -p $out/libexec/blood $out/bin
    cp -r . $out/libexec/blood/
    makeWrapper $out/libexec/blood/blood $out/bin/blood --set-default BLOOD_CC ${cc}
    runHook postInstall
  '';
  meta = {
    description = "The Blood compiler";
    homepage = "https://blood-lang.org";
    license = lib.licenses.mit;
    mainProgram = "blood";
    platforms = [ "x86_64-linux" ];
  };
}
