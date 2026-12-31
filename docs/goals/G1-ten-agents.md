# Ten agents at once

**Must:** ten agents work on an 8 GB computer with 4 processor threads. None is killed, and a person can still log in.

**Measured:** the commands that agents use most (`grep`, `cat`, `sed`, `git status`...) run in one worktree and then in ten
at once. The headline is p95 of ten divided by p95 of one. It is a replay: no real Claude, so it costs nothing and repeats.

## Why this target

- Tools take 59.8% of the time an agent needs to answer, and the model 41.0% ([TraceLab](https://arxiv.org/abs/2606.30560),
  4,265 sessions of Claude Code and Codex). So a slow machine costs more than a slow model.
- Shell commands are 56.9% of the tool calls there, led by `grep` and `sed`
  ([breakdown](https://tracelab.cs.washington.edu/exp/tool_calls/bash_command_breakdown/)).
- Ten busy agents on 4 threads cannot be faster than 10 / 4 = 2.5x. The first measurement was 4.3x.

## Limits of this number

The agents of the replay never think, so real work is less crowded. The memory of real agent programs is not in it.

## Ideas

- Weights for each agent in systemd slices (S6.1), and a queue for heavy jobs (S6.2).
- One Git worktree setting that makes `git status` cheap: `core.fsmonitor` or `core.untrackedCache`.
- zswap instead of zram (see "Parts" in the specification).
