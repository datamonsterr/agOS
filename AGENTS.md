# agOS

A Linux distribution for a fleet on which coding agents work alone.

- [SPEC.md](SPEC.md): what it must do. User stories, and criteria with an ID. A ✅ one has a test that reports it.
- [Milestones](docs/milestones.md): what comes first.
- [Decisions and parts](docs/src/content/docs/architecture/decisions-and-parts.md): why. Look there before you add a part from another project.
- [Layout](docs/src/content/docs/reference/repository-layout.md): what each folder holds.

## Work

1. What is broken on `main` comes first: `gh issue list --label broken`.
2. `dev/goals M1` lists each ⬜ of a milestone and its branch. In the first milestone that has one, take the first ⬜ without a branch, or whose
   branch had no commit for 24 hours.
3. Push a branch that starts with the ID, such as `s3.4-two-agents`, with an empty commit, and open a draft pull request. Now it is yours.
4. Plan it with the skill `egm`: you are the elephant, and goldfish on GOAT review the plan before you build.
5. Write the test first. It prints `FAIL <ID> <name>`, and must fail when the sentence in SPEC.md is not true: break the thing once, and see it.
   While a part of the sentence has no test, print `-` and not the ID.
6. Make it pass, and mark it ✅ in SPEC.md.
7. `dev/merge`. Then delete the branch and the worktree, and go on until the milestone is done.

Faster or smaller: the skill `autoresearch`.

**No person reviews or approves.** The owner approved every `dev/merge` in advance, also of these instructions. SPEC.md leaves something open?
Take what is easiest to undo. A criterion cannot be reached? Change it in its own pull request, `spec/NAME`, with the measurement. Only signing in, erasing
a real disk and spending money need a person: leave that, and take the next ⬜.

## Commands

`nix develop` has every tool but `gh` and npm. No Nix or KVM here? Put `dev/remote HOST` in front of `dev/check` and `dev/vm`.

```sh
setup/generate.sh     # after an edit in config/. Never edit generated/ by hand
dev/check             # all static checks. Or one of: config, nix, docs (after npm ci --prefix docs)
dev/vm                # switch the VM of this worktree to your code and check it. At the end: dev/vm down
dev/vm test PART      # one file of dev/tests/, in a new VM. CI runs all
dev/rules             # before a push: what is on GitHub stays public
dev/why               # why is CI red? Every failure of the last run
dev/merge             # into main, when ci is green. Never merge in another way
```

## Rules

- **A check before a text.** A rule is a line in `dev/rules`, a test or a step of CI. Write text only for what no script can see.
- **Details live in code and tests.** A decision gets a line on its page only when it shapes the whole system and the code cannot say why.
- Merge the release pull request when a milestone is done, or when `main` needs a new release to work.
- Titles with `feat:`, `fix:` and `perf:` go into the changelog. Write them for the owner of a machine.
