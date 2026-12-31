# The program that makes a new system from the base system and the config. See compose/.
{
  lib,
  runCommand,
  blood,
}:
runCommand "agos-compose"
  {
    nativeBuildInputs = [ blood.withClang ];
    meta.mainProgram = "compose";
    # Not the machines, so that an edit of one builds nothing.
    src = lib.fileset.toSource {
      root = ../.;
      fileset = lib.fileset.unions (
        map (lib.fileset.fileFilter (f: f.hasExt "blood" && !lib.hasSuffix "_tests.blood" f.name)) [
          ../schema
          ../compose
        ]
      );
    };
  }
  ''
    export HOME=$PWD
    cp -r --no-preserve=mode $src src
    cd src
    echo 'Workspace { members: ["schema", "compose"] }' >workspace.blood
    mkdir -p $out/bin
    blood build compose.main -o $out/bin/compose
  ''
