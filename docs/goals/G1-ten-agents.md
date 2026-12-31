# Ten agents at once

**Must:** ten agents work on 4 processor threads and 4 GiB of memory. None waits long, none is killed, and a person can still log in.

**Measured:** ten worktrees run the commands that agents use (`grep`, `cat`, `sed`, `git status`...) at the same time, in at least
5 rounds. Each agent also holds 150 MiB of memory. It is a replay without a model, so it costs nothing and repeats.

- `command`: p95 of one command. A time and not a ratio, because a slower single agent would make a ratio better.
- `fair`: the slowest agent's time for its list, divided by the median agent's. The worst round counts.
- `ssh`: p95 of a new login from outside during the work.
- `kills`: processes that the kernel killed for memory, in any round.

## Why these targets

- Tools take 59.8% of the time in which an agent answers ([TraceLab](https://arxiv.org/abs/2606.30560), 4,265 sessions of
  Claude Code and Codex). Shell commands are 56.9% of the tool calls
  ([breakdown](https://tracelab.cs.washington.edu/exp/tool_calls/bash_command_breakdown/)).
- `command` 150 ms: an exploratory run had 210 ms with ten agents and 49 ms with one. It held no memory, so the true start is
  probably worse. 150 ms is our choice: about 30% less than that run.
- `ssh` 1 s is S6.1. `kills` 0 follows from the "Must".
- `fair` 1.5 is our choice. S6.1 allows an agent to fall to half of its fair share, which is 2.

## Limits of this number

Ten agents that never think are more crowded than real ones. Builds and tests are not in it: S6.2 is about those.

## Ideas

- Weights for each agent in systemd slices (S6.1), and a queue for heavy jobs (S6.2).
- Make `git status` cheap: `core.fsmonitor` or `core.untrackedCache`.

## Tried

Nothing yet.
