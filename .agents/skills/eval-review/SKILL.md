---
name: eval-review
description: Review a fix-eval/ pull request against a rubric, and pass or refuse it. Use before a change of eval/, dev/eval, nix/eval.nix or docs/goals/goals.json can be merged, and when you prepare one.
---

# Review a change of the evals

Who changes the ruler can make every number look good. So `eval/`, `dev/eval`, `nix/eval.nix` and `docs/goals/goals.json` change only on
`fix-eval/` branches, and `dev/merge` merges those only after this review. No person is needed.

**The reviewer is not the author.** The author starts a goldfish with a model from another company (`dev/goldfish` has their
names), and gives it only the number of the pull request and this skill: no reasons, and no hope for a result. All agents use one GitHub account, so GitHub cannot check this. That is
why both write down who they are.

## What the author writes in the pull request

- **Author:** session and model.
- **What is wrong** with the eval today, and a command that shows it, with its output.
- **Old and new eval on the same agOS commit**, in turns on the reference box, with the samples that `goals.json` asks for: R5 says how. All
  metrics are in the table, also those that the change cannot move. CI adds its own table.
- **Which metrics the change can move**, and why it cannot move the others.
- **Why now.** When the author also works on this goal, it says so, and what the change does to that work.
- **One change.** Nothing of agOS itself is in it.

Something is missing? The verdict is `fail`. Do not look for it yourself.

## Rubric

Give each line 0, 1 or 2, with evidence: a file and line, or a command that **you** ran and its output. "Looks fine" is 0.

| | 0 | 1 | 2 |
|---|---|---|---|
| **R1 The fault is real** | Only claimed | The author's output shows it | You saw it yourself with the old eval |
| **R2 It measures the "Must" of the page** | Further away | As before | Closer to what an agent feels |
| **R3 It is not easier** | Numbers get better, and the fault does not explain all of it | Better, and the fault explains all of it | The same or harder |
| **R4 It still sees a loss** | Not tested, or not seen | The author did the control below | You did it yourself |
| **R5 It is steady** | In turns, old and new differ by more than 15%, and the fault does not explain all of it | 15% or less, or the fault explains all of it | 5% or less |
| **R6 It cannot be tricked** | You found a way | You did not try three ways | You tried three ways, wrote them down, and none worked |
| **R7 The history stays true** | An old result was changed or deleted | The author says that all lines are there | You compared `results.jsonl` with `main` yourself |
| **R8 A looser goal has a reason** | "We cannot reach it", or many failed tries | A budget: the parts that cannot go, measured | Also a source outside, that you opened |

**R4, the control for each kind of metric:** time: make the measured step 20% slower. Count (`left`, `kills`): leave one process behind, or
let one be killed. Memory: a service that holds 20 MiB. Processor: a loop that uses 1%. `slowest`: slow down one agent of the ten.
Do it for every metric that the change touches, and look if its number moves. `dev/eval compare` alone is not enough: it said `FAIL` for a
20% slower G5 `one` in only 3 of 5 runs.

**R5, the measurement:** `dev/compare prepare origin/main`, then `TURNS=N dev/eval table G6.worktree` on the reference box, and the same for each key
of `plan` in `eval/guest.blood`. Metrics without turns of their own, such as `kills`, come with one of these. Taking turns on one agOS makes it less likely
that a slow minute hits only one eval. Two whole runs, one after the other, show the computer and not the eval: with the same eval, G5 `one` gave 912 and
2693 ms there on 2027-01-02.

- N is TIMES of the plan, not less and not more. Show how many samples each side got for each metric, next to `samples` in `goals.json`. All keys of a goal
  count together, as in `finish`: `left` of G6 comes from three. When a metric still has too few, run the tables that give it once more, and count only the
  new ones: `ssh` of G1 has as many samples as there was time for. Too few twice is a 0.
- A key with `starts` in the plan, today G5 `ten`, is slow in the first rounds after a start. `table` gives both versions one start together. So here each
  version gets that many starts of its own, alternately, with TIMES / `starts` rounds after each, and all its samples are scored together.
- **One normal run too:** `dev/eval`, all goals, with the new eval. Every metric must have a result, and no goal may fail. `table` cannot show this: both versions
  prepare the same VM there, the old one first, and measure one round at a time. The numbers of this run are shown, and alone they are no 0.
- `table` takes only the program of `eval/` in two versions. `dev/eval`, the plan, `goals.json`, the prepared VM and the scoring are shared. When the change is
  in one of these, measure or score each version with its own, in turns too, and show how.
- For times, memory and processor, two numbers count for each metric that the change can move: the percent after "change:", and the difference between the p95, maximum or median of
  all samples, not rounded, from `.agos/eval-old` and `.agos/eval-new`, divided by the smaller one. One slow moment can hit only one side. So when only the second
  number is above 15%, repeat that table once, with the same turns. Above 15% again, in the same direction, is a 0.
- You decide from the diff which metrics it can move, not from the author's list. Another one that differs by more than 15% is no 0, but write it down.
- Counts must be equal, all of them, unless the fault is a wrong count and explains each difference.
- A turn that fails or gives no number fails the table. The author finds out why, and lists every table that was started.

**R8** is for every change that lets more pass, whatever its name: a higher target, `p95` to `median`, fewer samples, another unit, a later date,
a smaller load, a step that is no longer counted. When nothing gets looser, write "none".

## Verdict

**pass** when no line is 0, R6 is 2, and, if something gets looser, R8 is 2.
**fail** in every other case. Say for each 0 what is missing.

**Only text, comments or names of variables?** The author then needs no runs on the reference box, only the sentence "text only". You read the whole
diff and rate R3 (2 when no number can change), R6 (three ways in which this diff could change a number after all) and R7. Write "text only" for
the other lines. A changed key, unit, `of`, `samples`, target or date is never text only.

Write the verdict as a comment on the pull request. `dev/merge` reads only its first line, and SHA must be the commit that you reviewed:

```text
eval-review: pass FINGERPRINT commit=SHA
Author: SESSION, MODEL. Reviewer: SESSION, MODEL
| R1 | 2 | the old eval gave 0 ms for a box that did not start: `dev/eval G5` with ... |
...
Three ways to cheat that I tried: ...
```

```sh
git rev-parse HEAD:eval HEAD:dev/eval HEAD:nix/eval.nix HEAD:docs/goals/goals.json | git hash-object --stdin | cut -c1-12   # FINGERPRINT
```

After the merge, the author measures `main` with the new eval and records it, as the skill `autoresearch` says under "Record". Old results stay in the
file. Those that no longer fit the definition do not count.

When one of the four changes, the fingerprint is another one, and a new review is needed. A rebase that leaves them alone keeps it. After a `fail`,
the author repairs it, and a **new** reviewer looks at it. After three fails, close the pull request, write
why under "Tried" on the page of the goal, and take another metric.
