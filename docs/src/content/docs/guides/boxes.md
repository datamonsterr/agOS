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

## Install an app

```sh
agos search calculator
agos box add galculator
agos box run --detach -- galculator
```

`agos box add` takes a package from the official NixOS cache, by the name that `agos search` prints. npm, pip and AppImages work as on any Linux:

```sh
agos box run -- npm install --global electron
agos box run -- pip install PySide6-Essentials
agos box run --detach -- ./Some.AppImage
```

Apps go into the home of the box and leave with it. Downloads stay in the caches of the machine, so the next box installs faster. An app that draws with OpenGL needs `agos box add mesa` once in its box.

The libraries for npm, pip and AppImages come with `chromium` in the packages of the machine.

## Work in a second worktree

Two worktrees of one project have two boxes. Both can use port 3000, and each has its own mouse. `git commit` works in a box, with your name and address from outside:

```sh
git worktree add ../app-two && cd ../app-two
agos box run --detach -- python3 -m http.server 3000
agos box open http://localhost:3000
```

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

The extra name selects another box for the same files. A new box defaults to 2G. `--memory` sets the limit at startup or changes it on a running box. When a box has no memory left, its biggest program ends, the command says so, and the rest of the box goes on. `agos box list` shows what each box uses and how many programs ended this way. Outside Git you must supply a name and get no worktree mount.

## Clean up

The cleanup timer discards a box, its installed apps and its default screenshot when the worktree disappears or after 30 minutes without use. A foreground command counts as use until it exits.

A box goes on when the program that started it restarts, when the machine gets an update or a cleanup, and when somebody runs `podman system reset`. A restart of the machine ends all boxes.

Check `agos box list` first. Run `agos box --name second rm` for the extra screen and `agos box rm` for the default one. Avoid `rm --all` on a shared machine because it includes other agents’ boxes.
