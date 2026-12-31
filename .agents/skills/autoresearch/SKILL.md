---
name: autoresearch
description: Search alone for changes that bring agOS to its goals in docs/goals, measure each one, keep what is better, and update the charts. Use when asked to improve a goal (G1 to G8), to make agOS faster or smaller, or to research all night.
---

# Autoresearch

You change agOS, measure, keep what is better, take back the rest, and go on. All goals in `docs/goals/goals.json` must be
met. None is more important than another, and one never pays for another.

## Start

1. `dev/eval status` shows every goal. Take one that is not met and that no open pull request works on (`gh pr list`).
   Prefer one that was met and got lost, then the one furthest from its target.
2. Read its page `docs/goals/G*.md`, the pull requests that name its ID, and `.agos/tries.tsv`. Do not try again what failed.
3. Make a worktree and a branch `goal/G5-SHORT-NAME`.
4. Measure where the time or memory goes before you change anything. Write the parts down with their numbers. An idea that
   aims at 5% of the time cannot reach the goal.

## Loop

1. One idea, one commit. Say in the message what you expect and why: `perf: ... (G5: the lock is 60% of the time)`.
2. `dev/try --goal G5 HOST`. HOST is the reference box, because only it counts. It checks everything, compares old and new
   in turns, and keeps or takes back the commit.
3. Read the log also after a success. When the gain is not where you expected it, you do not understand it yet: find out.
4. Five tries in a row without a gain: measure the parts again, or look how others solve it. After ten, stop with this goal, write
   what you learned under "Ideas" on its page, and take the next one.

Look at "Parts" in `SPEC.md` before you add something from another project.

## Never

- Change `eval/`, `dev/eval` or `goals.json` on a `goal/` branch, or make code that notices that it is measured. When an eval is
  wrong, stop, and make a `fix-eval/` branch with the skill `eval-review`.
- Make a number better by doing less: a check left out, a limit removed, a cleanup that comes later and is not counted.
- Take the best of many runs, or leave out a bad one.
- Run two measurements at once on one computer, or measure while others use it: look at `uptime` first.

## Finish a goal or a session

1. `dev/remote HOST dev/eval` measures all goals, not only yours. Then `dev/eval record` adds the lines to
   `docs/goals/results.jsonl`. Add also a result that got worse: the chart must be true.
2. Look at the charts: `npm ci && npm run dev` in `docs/`, page `/agOS/goals/`. Your dot is there, with the status that you expect.
3. Correct the page of the goal: remove ideas that are done, add what you learned. No numbers that the chart has.
4. `dev/check` and `dev/vm test`, then a pull request with this text:

   | | |
   |---|---|
   | Goal | G5, `one`: 718 ms to 540 ms, target 300 ms |
   | Proof | faster in 23 of 24 pairs on the reference box |
   | Why it is faster | one or two sentences about the cause |
   | Other goals | the output of `dev/eval compare` |
   | Tried, and taken back | from `.agos/tries.tsv` |

5. `dev/merge` when `ci` is green. The docs site builds itself after the merge: check that the page shows the new result.
6. `dev/vm down` here and on HOST, and delete the worktree and the branch. Then start again.

You are done when `dev/eval status` ends with 0. When a goal seems impossible, show the measurement that says so, and ask the
owner. Do not change the target yourself.
