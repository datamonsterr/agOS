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
| `setup/update.sh nixpkgs` | Update the pinned nixpkgs and package index. Use `setup/update.sh blood` or `setup/update.sh claude-code` for the others |
| `setup/pack.sh KEY FILE MACHINE=SYSTEM...` | Pack the finished base systems of machines into the signed file of a release, and their firmware into `firmware.tar.zst` next to it |
| `setup/github.sh` | Apply repository settings as admin. Add `--check` to inspect only |
| `setup/blood.sh DIR` | Download and verify the pinned Linux x86-64 toolchain |
| `setup/test-release.sh` | Install the newest release into an empty store, as a machine does |
| `setup/alarm.sh WORKFLOW CONCLUSION URL` | Open, extend or close the issue of a workflow that broke on `main` |
| `setup/generate.sh --check` | Compare generated JSON with the checked-in fleet |
| `dev/check` | Run all static checks, including docs when npm and dependencies are present |
| `dev/check config` | Run Blood checks and supporting tests |
| `dev/check nix` | Check the fork, package plan, workflows and machine evaluation |
| `dev/check docs` | Build docs with installed dependencies and check output |
| `dev/coverage` | Count the NixOS modules and use cases that the Blood config covers, and list what is missing |
| `dev/coverage check` | Check the coverage tables. `dev/rules` runs it |
| `dev/coverage audit REGEX` | Print the verdicts of the matching modules |
| `dev/vm` | Start or switch the worktree VM and check it |
| `dev/vm ssh` | Open a guest shell or run the supplied command |
| `dev/vm restart` | Cut the power of the VM and start its default system. With `AGOS_VM_MB=4096` it gets that much memory |
| `dev/vm off` | Cut the power of this worktree's VM. `dev/vm on` starts its disk again, and the next `dev/vm` starts a new one |
| `dev/vm on` | Start that disk again and do not wait until it answers |
| `dev/vm port` | Print the port of SSH on this computer |
| `dev/vm state` | Print the folder that holds the files of this worktree's VM |
| `dev/vm down` | Stop the VMs of this worktree and of deleted worktrees, and delete their disks. `dev/vm down other` stops only the VM of the other version in `dev/compare` and `dev/eval` |
| `dev/vm edit` | Time one change to the guest tools in milliseconds |
| `dev/vm metric [N]` | Report the 95th percentile over N edits (default 20) |
| `dev/vm test [PART]` | Run all parts in fresh VMs or select one file from `dev/tests/` by basename without the extension |
| `dev/stick` | Build the image of the USB stick that installs agOS: `.agos/agos-stick.iso` |
| `dev/stick write DEVICE` | Erase a USB stick and write the image on it. Refuses any other disk |
| `dev/stick test [PART...]` | Install virtual machines from the image: `first`, `again`, `second`, `data`. Takes 30 minutes, so CI does not run it |
| `installer/remote USER@HOST` | Look at a machine that runs another Linux and print what an install of agOS would do. Changes nothing |
| `installer/remote USER@HOST --erase SERIAL` | [Install agOS over SSH](/agOS/start/install-over-ssh/) on that disk. Run it again to go on after a failure. `--config FOLDER` takes your own config |
| `installer/remote USER@HOST --start-agos` | When the installer has come back and agOS had worked: start that agOS again. `--erase SERIAL --discard-agos` installs again and loses what is new on its disk |
| `dev/vm test remote` | Do that to virtual machines with a stock Ubuntu. Takes some hours, so CI does not run it. `AGOS_PARTS="bios-install"` selects parts |
| `dev/compare` | Alternate edits against the baseline prepared with `dev/compare prepare REF`. With `PAIRS="5 10"`, a slower result needs a second one from new VMs |
| `dev/eval [G5 ...]` | Measure goals from `docs/goals/goals.json` in a new VM. Only the reference box counts |
| `dev/eval record` | Append the last results to `docs/goals/results.jsonl`. Only for a commit of `origin/main` |
| `dev/eval status` | Show where each goal stands. Succeeds only when one commit and one eval meet all targets and agOS has not changed since |
| `dev/eval compare G5 ...` | Measure `.agos/base` and this code in turns and fail when a metric is worse, also after new starts: by more than 10% in the middle of the turns, or by more than the noise of this computer (`eval/limits.blood`) over all samples. A smaller loss passes, and one over 10% is printed. `G5.ten` is one metric |
| `dev/eval table G5 ...` | Measure this agOS with the evals of `.agos/base` and with its own, for a change of the evals |
| `dev/eval hash [HEAD]` | Print the fingerprint of the evals and targets that a review passes |
| `dev/try --goal G5[.ten] [HOST]` | Keep the latest commit only if the named metric (or the first of the goal) is better, and `dev/eval compare` sees no metric get worse or miss a target that it met. The log is in `.agos/proof-COMMIT.log` |
| `dev/try [HOST]` | Test the latest commit and take it back unless it passes and improves speed |
| `dev/goals [M1]` | Compare specification marks with recorded test results. With a milestone, also list what is not built and which branch works on it |
| `dev/goals code` | Print the hash that ties a result to the code it tested |
| `dev/goldfish plan ID` | Start the plan for a criterion or a goal in `.agos/plan.md` |
| `dev/goldfish ask [worker]` | Check the plan, name the open pull requests that change the same files, and print the GOAT tasks of its reviewers. `WITHOUT=terra` or `WITHOUT=helium` replaces a model that has no quota left |
| `dev/goldfish same` | Fail when a file changed since `ask` |
| `dev/goldfish line BRANCH` | Read the text of a pull request, and fail when a branch builds a criterion or a goal, or changes a criterion, without a review. A branch cannot do both. A new ✅ counts as building, whatever the name of the branch. CI runs it |
| `dev/why [RUN]` | Print every failure of the last CI run of this branch |
| `dev/changed [REF]` | Print whether a change needs the system tests and the docs build |
| `dev/changed jobs CODE DOCS JOB=RESULT ...` | Fail when CI skipped a job that the change needs, or ran one that it does not. CI runs it |
| `dev/rules` | Check repository rules and look for private data. Set `BASE` to compare with another version than `origin/main` |
| `dev/merge` | Rebase the branch, wait for green CI and merge the pull request by squash. A `fix-eval/` branch also needs a comment from the skill `eval-review`, read before and after CI. Print the failures when CI is red |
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
| `agos apply [FOLDER]` | Evaluate and switch the local machine. Use `--base SYSTEM` before the folder to replace the base. Exit 3 means a package download failed or a home file blocked the switch. Check the reported path and try again |
| `agos undo` | Restore the previous system generation |
| `agos guard` | Show which change is on trial, and why the last one went back. `agos guard accept` ends the trial. `agos guard skip` lets the next change go on without one, when the login cannot be tested |
| `agos watchdog` | Say whether a hang of this machine would end by itself. `agos watchdog off` and `agos watchdog on` turn the watchdog off and on. After three starts in a row that end in their first 5 minutes without a clean stop, it turns itself off |
| `agos search WORD` | Search the local index by package or program name |
| `agos evaluate [FOLDER]` | Print fleet JSON from a config directory (default current directory) |
| `agos-home check SYSTEM` | Report blocked home paths before a switch. Exit code 3 means a local file or its permissions need attention. `agos-home link SYSTEM` restores links and merges JSON settings as `agent` at boot, on a switch and on undo |
| `agos-check` | Print each check with status, ID, name and time |
| `agos-check --all` | Also start a container and exercise memory exhaustion |
| `sudo agos-update` | Check the latest release and switch if eligible. After exit 3, the next run retries the same release |
| `agos box run [--device DEV] -- COMMAND` | Run in the worktree’s box, creating it if needed. Repeatable `--device` (`kvm`, `gpu`, `usbmux`, `adb`) opts into host device or phone socket passthrough |
| `agos box add NAME` | Install a package from the official NixOS cache in the box |
| `agos box shot [FILE]` | Write a PNG and print its path |
| `agos box open URL` | Open a page in the box’s Chromium profile (CDP listens on box loopback port 9222) |
| `agos box cdp [HOST_PORT]` | Forward the box’s Chromium CDP endpoint to `127.0.0.1` and print its JSON URLs |
| `agos box forward PORT [HOST_PORT]` | Forward a box TCP port to `127.0.0.1`. `--stay` runs in the foreground, `--stop` stops it, `--list` shows active forwards |
| `agos box windows` | List x, y, width, height and title for each window |
| `agos box move X Y` | Move the pointer without clicking |
| `agos box click X Y [BUTTON] [COUNT]` | Click once with the left button by default. Use `left 2` for a double click, or choose `middle` or `right` |
| `agos box drag X1 Y1 X2 Y2` | Drag between points with the left button held |
| `agos box scroll X Y [DIRECTION] [AMOUNT]` | Scroll up, down, left or right at a point. Defaults to three steps down |
| `agos box type TEXT` | Type into the focused window. A newline presses Return |
| `agos box key KEYS` | Send a chord such as `alt+Tab` or a sequence such as `"ctrl+a BackSpace"` |
| `agos box record start [TITLE]` | Record the next steps as single pictures. `record say TEXT` adds a step without the mouse, and `record stop [FILE.mp4]` makes the video and prints its path, seconds and size |
| `agos box look X Y WIDTH HEIGHT` | While recording, show this area of the screen near and with a frame |
| `agos box click ... --say TEXT` | Set the subtitle of this step in the video. All mouse and keyboard commands, `open` and `look` have it |
| `agos box watch [BOX]` | Watch and control the current box or one named by `agos box list` |
| `agos box mcp` | Serve box tools over MCP, including screenshots |
| `agos box list` | List boxes with the memory that each uses and may use |
| `agos box clean` | Remove unused boxes |
| `agos box rm` | Discard the selected box |

For [boxes](/agOS/guides/boxes/), `--name` accepts 1–20 ASCII letters, digits or hyphens. `--profile NAME` persists Chromium’s user data under `~/.local/share/agos-box-profiles/NAME` across box restarts (1–32 ASCII letters, digits, underscores or hyphens). `run --root` selects root inside the box. Files that it writes into the worktree belong to another user outside. Launch the CLI without sudo.
