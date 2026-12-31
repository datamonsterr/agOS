---
name: eval-review
description: Review a fix-eval/ pull request against a rubric, and pass or refuse it. Use before a change of eval/, dev/eval or docs/goals/goals.json can be merged, and when you prepare one.
---

# Review a change of the evals

Who changes the ruler can make every number look good. So `eval/`, `dev/eval` and `docs/goals/goals.json` change only on `fix-eval/`
branches, and `dev/merge` merges those only after this review. No person is needed.

**The reviewer is not the author.** Start a new agent, best with a model from another company, and give it only the pull request number
and this skill. Not your reasons, and not the result that you hope for. All agents use one GitHub account, so GitHub cannot check this:
the comment names the session and the model of both.

## What the author must bring

- **What is wrong** with the eval today, and a way to see it: a command and its output.
- **Old and new eval on the same agOS commit**, on the reference box, 20 samples or more for each metric. CI adds its own table.
- **Why now.** When the author also works on this goal, it says so, and what the change does to that work.
- **One change.** Nothing of agOS itself is in it.

Something is missing? The verdict is `fail`. Do not look for it yourself.

## Rubric

Give each line 0, 1 or 2, with evidence: a file and line, or a command that **you** ran and its output. "Looks fine" is 0.

| | 0 | 1 | 2 |
|---|---|---|---|
| **R1 The fault is real** | Only claimed | Shown by the author | You saw it yourself with the old eval |
| **R2 It measures what the goal says** | It moves away from the "Must" of the page | The same as before | Closer to what an agent feels |
| **R3 It is not easier** | Numbers get better, and nobody says why | Better, and the fault explains all of it | The same or harder |
| **R4 It still sees a loss** | Not tested | The author slowed agOS down, and the eval saw it | You slowed it down by 20%, and the eval saw it |
| **R5 It is steady** | Two runs differ by more than 10% | 10% or less | 5% or less, or better than before |
| **R6 It cannot be tricked** | agOS can notice the eval, or skip work that is not counted | You looked for a way and found only a small one, and it is written down | You tried to cheat, and failed |
| **R7 The history stays true** | Old results were changed or deleted | New hash, old lines untouched | Also: the newest agOS was measured again with the new eval |

For a change of a **target** in `goals.json`, also:

| | 0 | 1 | 2 |
|---|---|---|---|
| **R8 The target has a reason** | "We cannot reach it" | A measurement of the limit, or a source that you opened | Both |

A target gets easier only with a measurement that shows a limit of physics or of the hardware. Many failed tries are no such
measurement.

## Verdict

**pass**: no 0, and 2 for R3 or R6. For a change of a target, also 2 for R8.
**fail**: all else. Say what is missing for each 0.

A change that only corrects a text, a name or a comment and gives the same numbers needs R3, R4 and R7 only.

Write the verdict as a comment on the pull request:

```text
eval-review: pass tree=TREE goals=GOALS
Author: SESSION, MODEL. Reviewer: SESSION, MODEL
| R1 | 2 | the old eval gave 0 ms for a box that did not start: `dev/eval G5` with ... |
...
What I tried in order to cheat: ...
```

`TREE` is `git rev-parse HEAD:eval | cut -c1-12` and `GOALS` is `git hash-object docs/goals/goals.json | cut -c1-12`. When the content changes, the
comment does not count any more, and a new review is needed. After a `fail`, the author repairs it, and a **new** reviewer looks at it.
After three fails, ask the owner.
