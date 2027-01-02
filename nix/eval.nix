# The program that measures agOS for the goals, see eval/. Without libraries of its own, so that a computer
# without Nix can also start it, with the results that dev/remote brings back.
{
  lib,
  runCommand,
  blood,
  clang,
  glibc,
  writeShellScript,
}:
runCommand "agos-eval"
  {
    nativeBuildInputs = [ blood.withClang ];
    BLOOD_CC = writeShellScript "cc" ''exec ${lib.getExe clang} -static -L${glibc.static}/lib "$@"'';
    src = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.fileFilter (
        f: f.hasExt "blood" && !lib.hasSuffix "_tests.blood" f.name
      ) ../eval;
    };
  }
  ''
    export HOME=$PWD
    cp -r --no-preserve=mode $src src
    cd src/eval
    mkdir -p $out/bin
    blood build eval.main -o $out/bin/eval
    cp ${../eval/processes.py} $out/bin/processes.py
  ''
