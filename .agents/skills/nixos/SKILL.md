---
name: nixos
description: Change or debug the Nix side of agOS - core/, nix/*.nix, flake.nix, packages, services, a failed build or switch, or a slow rebuild. Use before you edit a .nix file here.
---

# NixOS in agOS

- A choice about one machine goes in `config/*.blood`. `compose/` makes the system from it and the base, and
  what is not in `compose/` yet is in `nix/machine.nix`.
- `core/nixos` is our fork of the NixOS modules. Change it freely, but it may only shrink.
- Packages come unchanged from nixpkgs. A changed package misses the official cache and compiles for hours.
- Something is missing in the fork? Build it in Blood (S2.5). To see how NixOS does it, look in nixpkgs.

## Look it up, do not guess

Option and package names change with each release. Search the version that we use:

```sh
np=$(nix eval --raw --impure --expr '(builtins.getFlake "path:'$PWD'").inputs.nixpkgs.outPath')
grep -rn 'inotify' core/nixos/modules "$np/nixos/modules" | head   # our fork, and all of NixOS
ls -d "$np"/pkgs/by-name/ri/ripgrep                    # is there a package
nix eval --json .#nixosConfigurations.vm.config.systemd.slices.user.sliceConfig   # the final value
```

## When it fails

| You see | Do |
|---|---|
| `The option ... does not exist` | It was renamed. Search for it in `$np/nixos/modules` and in `rename.nix` |
| `The option ... has conflicting definition values` | Find the other place first. Use `lib.mkForce` only if you replace it on purpose |
| `infinite recursion` | A module reads `config` to decide its own `imports`. Use `lib.mkIf` in the values |
| `hash mismatch` | The download changed. Check why before you accept the new hash |
| A build log is cut off | `nix log <the .drv path>` |
| A new file is "not found" | Flakes see only files in Git. Use `path:$PWD#...`, as `dev/vm` does |
| A downloaded program says `No such file or directory` | It wants a normal Linux loader. `nix-ld` gives it one. If it needs more, use Podman |
| `sshd -T` prints nothing | It needs its full path. Test what a login does instead |

## Speed

- Nix builds only the base system. Its evaluation takes about 3.6 s on the reference box, so what changes often
  belongs in `compose/`, which needs none.
- `dev/vm metric` prints the milliseconds that 95% of 20 edits stay under. `dev/try` keeps only what is faster.
- `nix eval` shows errors faster than a build. `dev/check nix` does it for every machine.
