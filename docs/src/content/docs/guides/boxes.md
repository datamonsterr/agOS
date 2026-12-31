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

## Drive Chromium

```sh
agos box open https://example.org/
agos box windows
agos box shot
```

Chromium keeps its profile inside the box. Use the screenshot to pick a point inside the browser. Replace `X Y` in `agos box click X Y` with its pixel coordinates to focus the window. Then navigate with the keyboard:

```sh
agos box key ctrl+l
agos box type 'https://example.org/'
agos box key Return
agos box shot
```

Use `agos box move X Y` to hover, `agos box scroll X Y down 3` to scroll and `agos box drag X1 Y1 X2 Y2` to select text. Check a fresh screenshot after the page moves.

## Watch or connect an agent

Run `agos box watch` to see the worktree screen and take over the mouse and keyboard. To watch another box, pass its full name from `agos box list`. With a display and `vncviewer`, the viewer opens locally. Otherwise the command prints connection instructions.

For an MCP client, set the server command to `agos box mcp` and start it in the worktree. The screenshot tool returns the image directly.

## Compare two screens

```sh
agos box --name second run --memory 4G --detach -- xterm
agos box --name second shot
```

The extra name selects another box for the same files. A new box defaults to 2G. `--memory` sets the limit at startup or changes it on a running box. Outside Git you must supply a name and get no worktree mount.

## Clean up

The cleanup timer discards a box, its installed apps and its default screenshot when the worktree disappears or after 30 minutes without use. A foreground command counts as use until it exits.

Check `agos box list` first. Run `agos box --name second rm` for the extra screen and `agos box rm` for the default one. Avoid `rm --all` on a shared machine because it includes other agents’ boxes.
