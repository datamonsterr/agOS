# Box ready

**Must:** a new box is so cheap that an agent never shares one and never hesitates to throw one away.

**Measured:** `agos box run` in a worktree that has no box. It counts only when the box is usable: no root on the machine, the worktree can be
written, the screen answers and a port on localhost opens.

- `one`: p95 of 20 or more, one after the other.
- `ten`: ten worktrees at once. Each box is a sample, p95 of 30 or more.

## Why these targets

- `one` 0.5 s is our choice, near the median of well-known hosted sandboxes: E2B 0.48 s, Daytona 0.64 s, Modal 0.67 s, with the network. The
  fastest one there needs 0.41 s
  ([AIMultiple](https://aimultiple.com/ai-agent-sandbox), December 2026). Ours is a p95 on a computer from 2014, but without a network.
- An exploratory run had 0.72 s, with a box that only ran `true`.
- It is possible as far as the runtime goes: a tuned `crun` starts a container in
  [5.6 ms](https://www.redhat.com/en/blog/speed-containers-podman-raspberry-pi). The rest is Podman, the network, the files and the screen.
- `ten` 3 s: exploratory runs were between 3.6 and 5.4 s, and one of 13.7 s could not be repeated. Our choice: a sixth less
  than the best.

## Limits of this number

The first box after a start of the machine took twice as long (1.4 s). [Boot to work](/agOS/goals/g8-boot/) counts that one.

## Ideas

- Find out what the ten wait for: a lock of Podman's storage, `newuidmap`, the network, the processor or the disk.
- Red Hat's article lists the network and the seccomp profile as costs.
- A spare box that is ready and gets its worktree later. Its memory then counts in [Idle](/agOS/goals/g7-idle/).

## Tried

Nothing yet.
