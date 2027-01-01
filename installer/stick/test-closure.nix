# A stick with the recipe of a program that only its maker may give away: a computer that never had the program
# can build it, and the program is not on it.
{
  callPackage,
  linkFarm,
  runCommand,
}:
let
  program = derivation {
    name = "only-its-maker-gives-this-away";
    system = "x86_64-linux";
    builder = "/bin/sh";
    args = [
      "-c"
      "echo program >$out"
    ];
  };
  recipe = builtins.unsafeDiscardOutputDependency program.drvPath;
  recipes = linkFarm "recipes" [
    {
      name = "recipe";
      path = recipe;
    }
  ];
  list = callPackage ./closure.nix { } [ program ] "list" [ recipes ];
in
runCommand "test-closure" { } ''
  grep -qx ${recipe} ${list}/store-paths
  grep -qx ${recipe} ${list}/registration
  if grep -r ${builtins.unsafeDiscardStringContext "${program}"} ${list}; then
    echo "the program is on the stick"
    exit 1
  fi
  touch $out
''
