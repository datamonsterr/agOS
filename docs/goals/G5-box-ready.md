# Box ready

**Must:** a new box is so cheap that an agent never shares one and never hesitates to throw one away.

**Measured:** `agos box run -- true` in a worktree that has no box, 20 times. Then ten worktrees at once.

## Why this target

- Hosted sandboxes need, at the median and with the network: E2B 0.48 s, Daytona 0.64 s, Modal 0.67 s. For a burst of
  ten, E2B needs 0.53 s and Modal 1.13 s ([AIMultiple](https://aimultiple.com/ai-agent-sandbox), December 2026).
- The first measurement here was 0.72 s for one, on a computer from 2014, and **13.7 s** for ten at once.
- `crun` itself starts a container in [5.6 ms](https://www.redhat.com/en/blog/speed-containers-podman-raspberry-pi). So nearly all of
  the time is around it.

## Limits of this number

The first box after a start of the machine takes longer (1.4 s). [Boot to work](/agOS/goals/g8-boot/) counts that one.

## Ideas

- Find out what the ten wait for: a lock of Podman's storage, `newuidmap`, the network, or the disk.
- `--network` setup is a known cost. Red Hat's article lists it with the seccomp profile.
- A spare box that is ready, and gets its worktree when it is needed.
