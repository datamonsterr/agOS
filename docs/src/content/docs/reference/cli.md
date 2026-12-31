---
title: Command reference
description: Look up development scripts, machine checks and box commands.
kind: reference
tags: [cli, boxes, dev, setup]
sidebar: { order: 1 }
---

## In the checkout

| Command | Effect |
| --- | --- |
| `setup/generate.sh` | Evaluate the fleet and write `generated/fleet.json` |
| `setup/index.sh FILE` | Write the package index for the official cache |
| `setup/update.sh nixpkgs` | Update the pinned nixpkgs and package index. Use `setup/update.sh blood` for Blood |
| `setup/pack.sh KEY FILE MACHINE=SYSTEM...` | Pack the finished base systems of machines into the signed file of a release, and their firmware into `firmware.tar.zst` next to it |
| `setup/github.sh` | Apply repository settings as admin. Add `--check` to inspect only |
| `setup/blood.sh DIR` | Download and verify the pinned Linux x86-64 toolchain |
| `setup/generate.sh --check` | Compare generated JSON with the checked-in fleet |
| `dev/check` | Run all static checks, including docs when npm and dependencies are present |
| `dev/check config` | Run Blood checks and supporting tests |
| `dev/check nix` | Check the fork, package plan, workflows and machine evaluation |
| `dev/check docs` | Build docs with installed dependencies and check output |
| `dev/vm` | Start or switch the worktree VM and check it |
| `dev/vm ssh` | Open a guest shell or run the supplied command |
| `dev/vm down` | Stop the VM and delete its disk |
| `dev/vm edit` | Time one change to the guest tools in milliseconds |
| `dev/vm metric [N]` | Report the 95th percentile over N edits (default 20) |
| `dev/vm test [PART]` | Run all parts in fresh VMs or select one file from `dev/tests/` by basename without the extension |
| `dev/stick` | Build the image of the USB stick that installs agOS: `.agos/agos-stick.iso` |
| `dev/stick write DEVICE` | Erase a USB stick and write the image on it. Refuses any other disk |
| `dev/stick test [PART...]` | Install virtual machines from the image: `first`, `again`, `second`, `data`. Takes 30 minutes, so CI does not run it |
| `installer/remote USER@HOST` | Look at a machine that runs another Linux and print what an install of agOS would do. Changes nothing |
| `installer/remote USER@HOST --erase SERIAL` | [Install agOS over SSH](/agOS/start/install-over-ssh/) on that disk. Run it again to go on after a failure. `--config FOLDER` takes your own config |
| `dev/vm test remote` | Do that to virtual machines with a stock Ubuntu. Takes more than an hour, so CI does not run it. `AGOS_PARTS="bios-install"` selects parts |
| `dev/compare` | Alternate edits against the baseline prepared with `dev/compare prepare REF` |
| `dev/try [HOST]` | Test the latest commit and take it back unless it passes and improves speed |
| `dev/goals` | Compare specification marks with recorded test results |
| `dev/rules` | Check repository rules. Set `BASE=origin/main` to compare commits |
| `dev/merge` | Rebase the branch, wait for green CI and merge the pull request by squash |
| `dev/remote HOST --remove` | Delete the remote development container, downloads and cached copies |
| `dev/goals tests M0` | List criteria missing a test in M0 |
| `dev/remote HOST dev/vm` | Run the VM loop on a disposable Docker and KVM host |

See the [machine schema](/agOS/reference/config-schema/) for fields checked during generation.

## On agOS

`agos` lists commands. `agos NAME` dispatches to `agos-NAME`.

| Command | Effect |
| --- | --- |
| `agos hello` | Show the machine name, addresses, SSH access, the state of each server and sign-ins to check |
| `agos-install-system --check CONFIG_FOLDER` | On the installer, say what is wrong with a config. Touches no disk and needs no root |
| `agos-install-system ROOT CONFIG_FOLDER` | On the installer as root, fill a mounted disk and install its boot loader |
| `agos-activate SYSTEM` | Test a system store path and make it the boot default on success |
| `agos apply [FOLDER]` | Evaluate and switch the local machine. Use `--base SYSTEM` before the folder to replace the base |
| `agos undo` | Restore the previous system generation |
| `agos search WORD` | Search the local index by package or program name |
| `agos evaluate [FOLDER]` | Print fleet JSON from a config directory (default current directory) |
| `agos-check` | Print each check with status, ID, name and time |
| `agos-check --all` | Also start a container and exercise memory exhaustion |
| `sudo agos-update` | Check the latest release and switch if eligible |
| `agos box run -- COMMAND` | Run in the worktree’s box, creating it if needed |
| `agos box add NAME` | Install a package from the official NixOS cache in the box |
| `agos box shot [FILE]` | Write a PNG and print its path |
| `agos box open URL` | Open a page in the box’s Chromium profile |
| `agos box windows` | List x, y, width, height and title for each window |
| `agos box move X Y` | Move the pointer without clicking |
| `agos box click X Y [BUTTON] [COUNT]` | Click once with the left button by default. Use `left 2` for a double click, or choose `middle` or `right` |
| `agos box drag X1 Y1 X2 Y2` | Drag between points with the left button held |
| `agos box scroll X Y [DIRECTION] [AMOUNT]` | Scroll up, down, left or right at a point. Defaults to three steps down |
| `agos box type TEXT` | Type into the focused window. A newline presses Return |
| `agos box key KEYS` | Send a chord such as `alt+Tab` or a sequence such as `"ctrl+a BackSpace"` |
| `agos box watch [BOX]` | Watch and control the current box or one named by `agos box list` |
| `agos box mcp` | Serve box tools over MCP, including screenshots |
| `agos box list` | List boxes with the memory that each uses and may use |
| `agos box clean` | Remove unused boxes |
| `agos box rm` | Discard the selected box |

For [boxes](/agOS/guides/boxes/), `--name` accepts 1–20 ASCII letters, digits or hyphens. `run --root` selects root inside the box. Files that it writes into the worktree belong to another user outside. Launch the CLI without sudo.
