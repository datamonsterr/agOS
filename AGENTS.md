# agOS

A Linux distribution for a fleet on which coding agents work alone. [SPEC.md](SPEC.md) holds the use
case, the goals and the decisions. Each criterion has an ID and a test that reports it.

## Work toward a goal

1. `dev/goals M0` lists what is missing in a milestone. Take the newest milestone that is not done.
2. Take the first missing ID. Write its test first, so that it prints `FAIL <ID> <name>`. A test must
   fail when the sentence in SPEC.md is not true: break the thing once, and see it fail.
3. Make it pass, then mark it ✅ in SPEC.md. CI fails when a mark and its test disagree.
4. Open a draft pull request for each ID or small group. `dev/merge` waits for a green `ci` and merges
   it. Then delete its branch and worktree, and go on with the next one.

You are done when `dev/goals` passes for the milestone in CI. Ask the owner only when SPEC.md does not
decide it, when a goal cannot be reached, or before you erase a disk or spend money.

## Loop

```sh
setup/generate.sh     # after an edit in config/. Never edit generated/ by hand
dev/check             # all static checks
dev/vm                # switch the running VM to your code and check it
dev/vm test           # everything, in a new VM. Before a pull request
dev/merge             # this branch into main, when ci is green. Never merge in another way
dev/try               # keep the last commit only if it is faster. For a search through many ideas
dev/stick test        # install VMs from the USB stick, 30 minutes. By hand, after a change in installer/
dev/goals             # does SPEC.md tell the truth? Reads the results of dev/check and dev/vm test
```

Every failure is printed at once: fix them together, then run again. Without Nix or KVM here, put
`dev/remote HOST` in front of `dev/check` and `dev/vm`. Each worktree has its own VM. Leave it running
between runs, and run `dev/vm down` when you finish.

## Where things go

| Path | Holds |
|---|---|
| `config/` | The machines of the fleet, in Blood |
| `schema/` | What a machine can have. A new setting needs a check, a message and a test |
| `compose/` | Makes the system from the base, the config and the package index |
| `core/` | Our fork of the NixOS core, in the layout of nixpkgs. It only shrinks, as areas move to Blood |
| `boxes/` | `agos box`: a place with a screen for each worktree, where agents try things |
| `installer/` | The USB stick that installs agOS: what it offers, its page, the disk rules, and `agos-install-system` |
| `nix/` | Builds the base system: the core, the list of packages that a config can name (`nix/index.json`, and `nix/downloads.json` for what only its maker may give away), and the `agos-*` commands (`nix/agos/`) |
| `dev/` | The loop, the goals and the rules. CI runs these scripts, so put checks here |
| `setup/` | Blood, the updates from upstream, and the settings of the GitHub repository |

Skills: `blood`, `nixos`, and `agent-machine` for what agents need from a machine.

## Rules that no script can check

- For speed work, commit each try and run `dev/try HOST`. It keeps what is faster and takes back the rest.
- Titles with `feat:`, `fix:` and `perf:` go into the changelog. Write them for the owner of a machine.
- Before you add a part from another project, look at "Parts" in SPEC.md: it may be there with a reason.

A rule that a script can check goes in `dev/rules`, not here.
