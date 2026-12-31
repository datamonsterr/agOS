# Clean up

**Must:** what an agent leaves is gone at once and completely, so the machine is as fast after a month as on the first day.

**Measured:** `agos box rm` of a box with Chromium and a server. Ten at once. A deleted worktree, until its box is gone by itself.
And the number of processes, mounts, files and ports that are left.

## Why this target

- The first measurement was 0.51 s for one box and **8.3 s** for ten at once.
- A timer looks for deleted worktrees every 5 minutes, so today a box can live 300 s too long. A box with Chromium holds 438 MB.
- Podman keeps a mount after a failed start (its issue 30256), so "nothing left" needs its own count.

## Ideas

- Watch the worktrees with a systemd path unit instead of a timer.
- End the control group at once, and delete the files afterwards in the background. But count them as left until they are gone.
- One `podman rm` for many boxes, if they wait for the same lock.
