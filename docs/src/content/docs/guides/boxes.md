---
title: Run a graphical app in a box
description: Start a graphical app in a worktree box, capture its screen and remove the box.
kind: how-to
tags: [boxes, podman, screen, worktrees, cli]
sidebar: { order: 2 }
---

On agOS, run these commands as the agent user in a Git worktree. The box mounts that directory at the same path, writable. Removing the box leaves edits in place.

## Start and inspect

```sh
agos box run --detach -- xterm
agos box list
agos box shot
```

The first run starts a user systemd unit and rootless Podman. `boxes/start.sh` starts Xvnc on display `:1` and Openbox. The screenshot command prints the path to a 1440 × 900 PNG. Copy it out before removing the box.

## Compare two screens

```sh
agos box --name second run --memory 4G --detach -- xterm
agos box --name second shot
```

The extra name selects another box for the same files. A new box defaults to 2G. `--memory` sets the limit at startup or changes it on a running box. Outside Git you must supply a name and get no worktree mount.

## Clean up

The cleanup timer discards a box, its installed apps and its default screenshot when the worktree disappears or after 30 minutes without use. A foreground command counts as use until it exits.

Check `agos box list` first. Run `agos box --name second rm` for the extra screen and `agos box rm` for the default one. Avoid `rm --all` on a shared machine because it includes other agents’ boxes.
