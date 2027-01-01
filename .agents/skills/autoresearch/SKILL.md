---
name: autoresearch
description: Search alone for changes that bring agOS to its goals in docs/goals, measure each one, keep what is better, and update the charts. Use when asked to improve a goal (G1 to G8), to make agOS faster or smaller, or to research all night.
---

# Autoresearch

You change agOS, measure, keep what is better, take back the rest, and go on. All metrics in `docs/goals/goals.json` must be
met. None is more important than another, and one never pays for another. You are the elephant of the skill `egm`.

## Start

1. `dev/eval status` on the newest `main` shows every metric. Are the results mixed or old? Do "Record" first. Then take one that is not met and that no open pull request works on. Prefer one that was
   met and got lost, then the one furthest from its target. It does not need to be the first metric of its goal.
2. Read what was tried: "Tried" on the page `docs/goals/G*.md`, and `gh pr list --state all --search "G5 in:title,body"`. The log
   `.agos/tries.tsv` is only of this worktree and goes with it.
3. Make a worktree and a branch `goal/g5-SHORT-NAME`.
4. Measure where the time or memory goes before you change anything. Write the parts down with their numbers: they are the
   budget. When the parts that cannot go already need more than the target, you know it now.
5. `dev/goldfish plan G5`: the budget and your ideas are the plan. Goldfish review it, as the skill `egm` says.

## Loop

1. One idea, one commit. Say in the message what you expect and why: `perf: ... (G5: the lock is 60% of the time)`.
2. `dev/try --goal G5.ten HOST`. HOST is the reference box, because only it counts. It checks everything, compares old and new
   in turns, and keeps or takes back the commit.
3. Read the log also after a success. When the gain is not where you expected it, you do not understand it yet: find out.
   "the slow end is 23 % worse, too noisy to refuse" means that nobody knows: measure that metric again with more turns.
   A target that was met and is missed in only one of two looks does not drop the commit. The next full run decides.
4. Five tries in a row without a gain: measure the parts again, or look how others solve it, and give the new plan to new goldfish. After ten, write what you learned
   under "Tried" on the page of the goal, finish as below, and take the next metric.

Look at "Parts" in `docs/src/content/docs/architecture/decisions-and-parts.md` before you add something from another project.

## Never

- Change `eval/`, `dev/eval`, `nix/eval.nix` or `goals.json` on a `goal/` branch, or write code that notices that it is measured. When
  an eval is wrong, stop, and make a `fix-eval/` branch with the skill `eval-review`.
- Make a number better by doing less: a check left out, a limit removed, a cleanup that comes later and is not counted.
- Take the best of many runs, or leave out a bad or failed one.
- Measure while others use the computer. `dev/eval` waits for a lock and for quiet. Do not go around it, and stop nobody's work.

## Finish a metric or a session

1. `dev/remote HOST dev/eval` measures all goals, not only yours. Do not record it: `dev/merge` makes another commit out of this one.
2. A metric that was met is not met now? Do not finish. Find the commit, repair it or take it back, and measure again.
3. On the page of the goal: remove ideas that are done, and write each failed idea under "Tried" in one line with its number. This is what the
   next agent reads. Commit it.
4. `dev/check` and `dev/vm test`, then a **draft** pull request with this text:

   | | |
   |---|---|
   | Metric | G5 `ten`: 3.9 s to 2.7 s, target 3 s |
   | Proof | faster in 23 of 24 pairs on the reference box, from `.agos/proof-COMMIT.log` |
   | Why it is faster | one or two sentences about the cause |
   | Other goals | the table of `dev/eval` for the last commit |
   | Tried, and taken back | from `.agos/tries.tsv` |

   Below the table: `Goldfish: 9 findings, 6 taken`, and why not the others.

5. `dev/merge` when `ci` is green. Then record, as below.

## Record

Only a commit of `main` is recorded, so the charts show what the owner has.

1. A new branch `results/DATE-TIME` at the newest `origin/main`, with no other change.
2. `dev/remote HOST dev/eval`, all goals, and then `dev/eval record`. It adds the lines to `docs/goals/results.jsonl`. Add also a result that got
   worse: the chart must be true.
3. Look at the charts: `npm ci && npm run dev` in `docs/`, page `/agOS/goals/`. Your dot is there, with the status that you expect.
4. Commit it as `docs: results of COMMIT`, open a draft pull request, `dev/merge`. It may contain nothing but the results. When `main` moved
   meanwhile, that is fine: the lines name the commit that was measured.
5. The docs site builds itself after the merge: check that the page shows the new result.
6. `dev/vm down` here and on HOST, and delete the worktrees and the branches. Then start again.

## Done

On the newest `main`, `dev/eval status` ends with 0: every metric is met by one and the same commit and eval, and agOS has not changed since. When
all metrics look met and it still does not end with 0, the results are mixed or old: do "Record" and look again.

When a target seems impossible, show the budget that says so in a `fix-eval/` pull request. Never change a target on the way.
