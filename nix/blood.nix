# The official Blood release, patched to find its libraries on NixOS. A machine only checks and
# evaluates its config, and needs no C compiler for that. "withClang" also builds programs.
{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  clang,
  mold,
  writeShellScript,
  writeShellScriptBin,
}:
let
  pin = lib.importJSON ../blood-toolchain.json;
  # Linking is most of the time after an edit: 0.45 s with the usual linker, 0.25 s with this one.
  cc = writeShellScript "cc" ''exec ${lib.getExe clang} --ld-path=${lib.getExe' mold "mold"} "$@"'';
in
stdenv.mkDerivation (blood: {
  pname = "blood";
  inherit (pin) version;
  src = fetchurl {
    url = "https://github.com/anomalyco/blood/releases/download/v${pin.version}/blood-${pin.version}-linux-x86_64.tar.gz";
    inherit (pin) sha256;
  };
  sourceRoot = ".";
  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib ];
  dontConfigure = true;
  dontBuild = true;
  dontStrip = true;
  installPhase = ''
    runHook preInstall
    mkdir -p $out/libexec/blood $out/bin
    # A file of Nix, which would keep the 150 MB of the download on every machine.
    rm env-vars
    cp -r . $out/libexec/blood/
    ln -s ../libexec/blood/blood $out/bin/blood
    runHook postInstall
  '';
  passthru.withClang = writeShellScriptBin "blood" ''
    export BLOOD_CC=''${BLOOD_CC-${cc}}
    exec ${blood.finalPackage}/bin/blood "$@"
  '';
  meta = {
    description = "The Blood compiler";
    homepage = "https://blood-lang.org";
    license = lib.licenses.mit;
    mainProgram = "blood";
    platforms = [ "x86_64-linux" ];
  };
})
