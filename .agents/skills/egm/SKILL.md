---
name: egm
description: Google's Elephant-Goldfish Model, fitted to agOS. The goal session is the elephant and plans with all its context. Fresh goldfish on GOAT, who know nothing, review the plan before anything is built. Use in each /goal and autoresearch session before you build a criterion or search for a goal. CI asks for the result.
---

# Elephant and goldfish

Who wrote a plan shares its blind spots. So somebody who never saw the conversation reads it, before it is code.

- **Elephant:** you, the main session of a `/goal` or an `autoresearch`. You hold the context, plan, decide on each finding, build and merge.
- **Goldfish:** new GOAT tasks that only read. `dev/goldfish` has their models and instructions.

No person is part of this.

## Steps

1. `dev/goldfish plan S3.4` starts `.agos/plan.md`. Fill it in: one page, about the design and not the code. Nothing of the conversation.
2. `dev/goldfish ask` checks it and prints two tasks. Start them in one `goat_run`, then end your turn. GOAT wakes you.

   ```js
   const tasks = [/* the output */]
   for (const t of tasks) await goat.call("task.create", t)
   ```

   It names open pull requests that change the same files? Take other work, or keep out of those files. Neither is possible: write into
   "Risks" who goes first.

   A model has no quota left? `WITHOUT=terra dev/goldfish ask`, and say so in the pull request. No model at all? Take work that needs no plan.
   Never review your own plan.
3. `dev/goldfish same`. Then open the place that each finding names. Real: change the plan. Not real: write down the `file:line` or the output that refutes
   it. "Unlikely" refutes nothing. When a finding shows that `SPEC.md` leaves something open, take what is easiest to undo, and say so in
   the pull request.
4. A blocker changed the plan? Ask once more. What is left then is a known risk, and stands in the pull request.
5. A worker builds it and not you? `dev/goldfish ask worker` first. The plan is then the brief.
6. Write into the pull request `Goldfish: 9 findings, 6 taken`, and why not, for each blocker and major one that you refused. When there was nothing to
   decide: `Goldfish: none, REASON`. CI refuses the branch of a criterion or a goal without this line, each new ✅ and
   each change of a criterion.

In autoresearch, the plan is the budget and the ideas of one metric. Ask before the first try, and again after five without a gain. Not for each try: that
one is measured.

The personas in `agents/` and the standards in `resources/` are from [google/elephant-goldfish-model](https://github.com/google/elephant-goldfish-model),
unchanged. `setup/update.sh egm` gets a newer version. Google's own steps wait for a person at each stage, so these here are ours.

The plan is one file in each worktree and never committed, so plans cannot conflict or get old. `SPEC.md` and the tests stay. OpenSpec, which EGM
can use, would keep a second copy of each criterion.
