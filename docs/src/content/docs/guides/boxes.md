---
title: Run a graphical app in a box
description: Start a graphical app in a worktree box, capture its screen and remove the box.
kind: how-to
tags: [boxes, podman, screen, video, worktrees, cli]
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

Chromium keeps its profile inside the box and exposes the Chrome DevTools Protocol (CDP) on box loopback port `9222` with its sandbox enabled. Use `agos box cdp` to forward it to `127.0.0.1` on the host and print the JSON `url` and `webSocketDebuggerUrl` for Playwright or `chrome-devtools-mcp`. Pass `--profile NAME` to keep Chromium’s profile in `~/.local/share/agos-box-profiles/NAME` across box restarts; default boxes stay ephemeral.

Use the screenshot to pick a point inside the browser. Replace `X Y` in `agos box click X Y` with its pixel coordinates to focus the window. Then navigate with the keyboard:

```sh
agos box key ctrl+l
agos box type 'https://example.org/'
agos box key Return
agos box shot
```

Use `agos box move X Y` to hover, `agos box scroll X Y down 3` to scroll and `agos box drag X1 Y1 X2 Y2` to select text. Check a fresh screenshot after the page moves.

## Forward a port

```sh
agos box run --detach -- python3 -m http.server 3000
agos box forward 3000
agos box forward --list
agos box forward --stop 3000
```

Each forwarded port goes through a Unix socket inside the box’s `/run/box` directory, so two boxes running on port `3000` do not collide on the host: the second box automatically receives a free ephemeral port on `127.0.0.1`. Pass a second argument (`agos box forward 3000 3001`) to pick a specific host port, or `--stay` to run in the foreground. All forwards stop automatically when the box is removed or ends.

## Show a feature in a video

An agent records its steps, and a person reviews the feature in half a minute:

```sh
agos box record start "Dark mode"
agos box open http://localhost:3000
agos box click 1210 631 --say "The switch is in the settings"
agos box look 1195 520 180 130 --say "The choice stays"
agos box record say "It also works after a restart"
agos box record stop demo.mp4
```

The video is made from single pictures, so recording costs nothing between two steps. The pointer moves to its place, and the view goes near a click, an area that you mark with `look`, or a new message on the screen. `--say` is the subtitle of a step. Without it, the subtitle says what was done, such as “Click”. The action, such as “Click”, “Typing…” or the keys of `agos box key`, appears in the top right corner just before its effect, and fades away. Four or more plain characters in a row show as dots, because they can be a password.

A subtitle never repeats a text that was typed, but the picture shows what the app shows. Do not type a secret into a visible field while you record. `record stop` prints the path, the length and the size, and deletes the pictures. Without a path, the video goes away with the box.

Ten steps take about 5 s to render, and 2 MB or less. A page that moves all the time makes each recorded step up to 1.5 s longer, because the recorder waits until the screen is still.

## Watch or connect an agent

Run `agos box watch` to see the worktree screen and take over the mouse and keyboard. To watch another box, pass its full name from `agos box list`. With a display and `vncviewer`, the viewer opens locally. Otherwise the command prints connection instructions.

For an MCP client, set the server command to `agos box mcp` and start it in the worktree. The screenshot tool returns the image directly.

## Compare two screens

```sh
agos box --name second run --memory 4G --detach -- xterm
agos box --name second shot
```

The extra name selects another box for the same files. A new box defaults to 2G. `--memory` sets the limit at startup or changes it on a running box. When a box has no memory left, its biggest program ends, the command says so, and the rest of the box goes on. `agos box list` shows what each box uses and how many programs ended this way. Outside Git you must supply a name and get no worktree mount.

## Devices and phones

`agos box run` accepts repeatable `--device` flags to pass host hardware or phone sockets into a new box:

- `--device kvm` passes `/dev/kvm` for Android emulators or nested QEMU.
- `--device gpu` passes `/dev/dri` for GPU acceleration.
- `--device usbmux` bridges `/run/usbmuxd` (or `/var/run/usbmuxd`) into the box for iOS tooling, surviving `usbmuxd` restarts on reconnect (`usbmuxd` starts on demand via udev when an Apple USB device attaches).
- `--device adb` bridges the host ADB server (`ADB_SERVER_SOCKET` or `127.0.0.1:5037`) into `/run/box/adb.sock` and sets `ADB_SERVER_SOCKET` inside the box.

Boxes started without `--device` pass no extra devices, start no bridge process and incur no overhead. Adding a device to an already-running box requires `agos box rm` or `--name`.

## Clean up

The cleanup timer discards a box, its installed apps and its default screenshot when the worktree disappears or after 30 minutes without use. A foreground command counts as use until it exits.

A box goes on when the program that started it restarts, when the machine gets an update or a cleanup, and when somebody runs `podman system reset`. A restart of the machine ends all boxes.

Check `agos box list` first. Run `agos box --name second rm` for the extra screen and `agos box rm` for the default one. Avoid `rm --all` on a shared machine because it includes other agents’ boxes.
