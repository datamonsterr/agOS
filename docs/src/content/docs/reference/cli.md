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
| `setup/blood.sh DIR` | Download and verify the pinned Linux x86-64 toolchain |
| `setup/generate.sh --check` | Compare generated JSON with the checked-in fleet |
| `dev/check config` | Run Blood checks and supporting tests |
| `dev/check nix` | Check the fork, package plan, workflows and machine evaluation |
| `dev/check docs` | Build docs with installed dependencies and check output |
| `dev/vm test PART` | Run one test file from `dev/tests/` by basename without the extension |
| `dev/goals tests M0` | List criteria missing a test in M0 |
| `dev/remote HOST dev/vm` | Run the VM loop on a disposable Docker and KVM host |

See the [machine schema](/agOS/reference/config-schema/) for fields checked during generation.

## On agOS

`agos` lists commands. `agos NAME` dispatches to `agos-NAME`.

| Command | Effect |
| --- | --- |
| `agos-check` | Print each check with status, ID, name and time |
| `agos-check --all` | Also start a container and exercise memory exhaustion |
| `sudo agos-update` | Check the latest release and switch if eligible |
| `agos box run -- COMMAND` | Run in the worktree’s box, creating it if needed |
| `agos box shot [FILE]` | Write a PNG and print its path |
| `agos box list` | List boxes |
| `agos box clean` | Remove unused boxes |
| `agos box rm` | Discard the selected box |

For [boxes](/agOS/guides/boxes/), `--name` accepts 1–20 ASCII letters, digits or hyphens. `run --root` selects root inside the box. Launch the CLI without sudo.
