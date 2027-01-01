# Clean up

**Must:** what an agent leaves is gone at once and completely, so the machine is as fast after a month as on the first day.

**Measured:**

- `rm`: `agos box rm` of a box with Chromium and a server. The worst of 10 or more.
- `ten`: ten boxes with a server at once. Each is a sample, p95 of 30 or more.
- `worktree`: from the end of `git worktree remove` until nothing of its box is left. The worst of 5 or more.
- `left`: processes, mounts, containers, network namespaces, listening ports and files of the boxes. Counted at the moment when `rm` returns, so
  work that goes on in the background counts as left. With ten boxes it is counted once, right after the last of the ten commands has ended: a look
  after each one would disturb the times of the others. The worst of 10 or more.
- The first box after a start of the machine may leave what all boxes share: one Podman process, the D-Bus of the user, the store with images and
  layers, and caches. Nothing that has the name of a box.

## Why these targets

- `left` 0 is S8.5. Podman can keep a mount after a failed start
  ([issue 30256](https://github.com/podman-container-tools/podman/issues/30256)), so it needs its own count.
- `rm` 0.2 s is what [Test an app by hand](/agOS/goals/g3-manual-test/) has left for it. The only exploratory run took 0.49 s.
- `ten` 2 s is our choice. Two exploratory runs had 3.3 s and 8.3 s, and nobody knows yet why they differ.
- `worktree` 5 s is our choice. Today a timer looks every 5 minutes, so a box can live 300 s too long, and one with Chromium held 438 MB. An event
  instead of a timer needs no more than `rm` and a short wait.

## Limits of this number

It covers boxes. Old systems, caches and build folders on a full disk are S6.3, a separate criterion of the specification.

## Ideas

- Watch the worktrees with a systemd path unit instead of a timer.
- End the whole control group at once instead of asking each process.
- One `podman rm` for many boxes, if they wait for the same lock.

## Tried

Nothing yet.
