# Ten agents at once

**Must:** ten agents work on 4 processor threads and 4 GiB of memory. None waits long, none is killed, and a person can still log in.

**Measured:** ten worktrees run the commands that agents use (`grep`, `cat`, `sed`, `git status`...) at the same time, in at least
5 rounds. Each agent also holds 150 MiB of memory. It is a replay without a model, so it costs nothing and repeats.

- `command`: p95 of one command, from 1000 or more. All times here are absolute, because a ratio gets better when
  the other side of it gets slower.
- `slowest`: the mean time of a command for the slowest agent of a round. The worst round counts, so no agent may starve.
- `ssh`: p95 of a new login from outside during the work, from 20 or more.
- `kills`: processes that the kernel killed for memory, in any round.

## Why these targets

- Tools take 59.8% of the time in which an agent answers ([TraceLab](https://arxiv.org/abs/2606.30560), 4,265 sessions of
  Claude Code and Codex). Shell commands are 56.9% of the tool calls
  ([breakdown](https://tracelab.cs.washington.edu/exp/tool_calls/bash_command_breakdown/)).
- `command` 150 ms: an exploratory run had 210 ms with ten agents and 49 ms with one. It held no memory, so the true start is
  probably worse. 150 ms is our choice: about 30% less than that run.
- `ssh` 1 s is S6.1. `kills` 0 follows from the "Must".
- `slowest` 100 ms is our choice: two thirds of the p95. Fair shares are a separate criterion of the specification, S6.1.

## Limits of this number

Ten agents that never think are more crowded than real ones. Builds and tests are not in it: S6.2 is about those.

## Ideas

- Weights for each agent in systemd slices (S6.1), and a queue for heavy jobs (S6.2).
- Make `git status` cheap: `core.fsmonitor` or `core.untrackedCache`.

## Tried

Nothing yet.
