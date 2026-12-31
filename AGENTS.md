# agOS

A Linux distribution for a fleet on which coding agents work alone. [SPEC.md](SPEC.md) holds the use
case, the goals and the decisions. Each criterion has an ID, and a ✅ one has a test that reports it.

## Work toward a goal

1. Look at `gh issue list --label broken` first: what is broken on `main` comes before anything new.
2. Take the first milestone in SPEC.md that has a ⬜. `dev/goals M1` lists each ⬜ of it, and its branch. Take
   the first one without a branch, or whose branch had no commit for 24 hours.
3. Make a branch that starts with the ID, such as `s3.4-two-agents`. Push it with an empty commit, because
   GitHub needs one, and open a draft pull request. Now it is yours.
4. Write the test first, so that it prints `FAIL <ID> <name>`. A test must fail when the sentence in SPEC.md
   is not true: break the thing once, and see it fail. While a part of the sentence has no test, print `-`
   and not the ID.
5. Make it pass, then mark it ✅ in SPEC.md. CI fails when a mark and its test disagree.
6. `dev/merge` waits for a green `ci` and merges. Then delete the branch and the worktree, and go on.

The milestone is done when all of it is ✅ and `ci` is green. Ask the owner only when SPEC.md
does not decide it, when a goal cannot be reached, or before you erase a disk or spend money.

## Loop

`nix develop` has every tool but `gh` and npm. Without Nix, `setup/blood.sh DIR` gives you Blood, which is enough for
`setup/generate.sh`.

```sh
setup/generate.sh     # after an edit in config/. Never edit generated/ by hand
dev/check             # all static checks. Or one of: config, nix, docs (after npm ci --prefix docs)
dev/vm                # switch the running VM to your code and check it
dev/vm test PART      # one file of dev/tests/, in a new VM. Run those that test your change. CI runs all
dev/rules             # before a push: what is on GitHub stays public
dev/why               # why is CI red? Every failure of the last run
dev/merge             # the only way into main
dev/try               # keep the last commit only if it is faster. For a search through many ideas
dev/stick test        # after a change in installer/
dev/goals             # does SPEC.md tell the truth? Reads the results of dev/check and dev/vm test
```

Every failure is printed at once: fix them together, then run again. Without Nix or KVM here, put
`dev/remote HOST` in front of `dev/check` and `dev/vm`. Each worktree has its own VM. Leave it running
between runs, and run `dev/vm down` when you finish.

## Where things go

| Path | Holds |
|---|---|
| `config/` | The machines, in Blood. Today only the test VM |
| `schema/` | What a machine can have. A new setting needs a check, a message and a test |
| `compose/` | Makes the system from the base, the config and the package index |
| `core/` | Our fork of the NixOS core, in the layout of nixpkgs. It only shrinks, as areas move to Blood |
| `boxes/` | `agos box`: a place with a screen for each worktree, where agents try things |
| `nix/` | Builds the base system: the core, the list of packages that a config can name (`nix/index.json`, and `nix/downloads.json` for what only its maker may give away), and the `agos-*` commands (`nix/agos/`) |
| `dev/` | The loop, the goals and the rules. CI runs these scripts, so put checks here |
| `setup/` | Blood, the updates from upstream, and the settings of the GitHub repository |

Skills: `blood`, `nixos`, and `agent-machine` for what agents need from a machine.

## Rules that no script can check

- Merge the release pull request when a milestone is done, or when `main` needs a new release to work.
- Titles with `feat:`, `fix:` and `perf:` go into the changelog. Write them for the owner of a machine.
- Before you add a part from another project, look for it under "Parts" in SPEC.md.

A mistake that happened twice gets a check, in `dev/rules` or a test. Text is for the rest.
