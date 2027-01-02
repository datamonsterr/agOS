---
title: Repository layout
description: Locate configuration, generated files, system code and CI workflows.
kind: reference
tags: [repo, ci, rules, workflows]
sidebar: { order: 3 }
---

## Sources and outputs

| Path | Responsibility |
| --- | --- |
| `workspace.blood` | Blood toolchain and workspace members |
| `config/` | Fleet and agent tools. Today only the test VM |
| `schema/` | Machine fields, validation and tests. A new setting needs a check, a message and a test |
| `compose/` | Package lookup and system assembly in Blood |
| `eval/` | Measurements for the goals in `docs/goals/`, in Blood |
| `nix/index.json` | Revision, download URL and hash for the package index built by `setup/index.sh` |
| `nix/downloads.json`, `nix/maker-agents.json` | Programs that only their maker may give away (`claude-code`, `agy`, `github-copilot-cli`): URL and hash |
| `nix/release.pub` | The public key of the releases |
| `generated/fleet.json` | Output of `setup/generate.sh` |
| `core/` | Forked NixOS core, in the layout of nixpkgs. It only shrinks, as areas move to Blood |
| `nix/machine.nix` | Fleet fields to system settings |
| `nix/installed.nix` | What a machine from the installer has more than one of the fleet |
| `nix/installer-hardware.nix` | Drivers of the stick and of the machines that it installs |
| `nix/firmware.nix` | The firmware for the parts of a PC, for the same two |
| `nix/server.sh`, `nix/maker-agents.sh`, `nix/tailscale.sh` | Download, verify and run the servers and first-boot maker coding agents (`claude`, `agy`, `copilot`) |
| `installer/` | The list of tools to choose from, the config that it makes, and the installation on a disk |
| `nix/agos/` | Activation, checks, command dispatch and updates |
| `boxes/__main__.py` | Box command parsing and dispatch |
| `boxes/box.py` | Box lifetime, screenshots and viewer |
| `boxes/screen.py` | Mouse, keyboard, windows and Chromium |
| `boxes/mcp.py` | MCP server for box tools |
| `installer/bundle.json`, `installer/presets.json` | The software that the installer offers, and why, and its start options |
| `installer/config.py` | Answers of the installer to the Blood config of the new machine |
| `installer/stick/` | The USB stick: its system, the page, the disk rules and the saved answers. After a change, run `dev/stick test` |
| `dev/` | VM loop, comparisons, goals and rules. CI runs these scripts, so put checks here |
| `setup/` | Toolchain, upstream updates and repository setup |
| `docs/` | Starlight sources and search, `docs/milestones.md` and the targets in `docs/goals/` |
| `.agents/skills/` | What agents know: `egm` to plan and review, `autoresearch` and `eval-review` for the goals, `blood`, `nixos`, `agent-machine` |

## Workflows

Under `.github/workflows/`, `ci.yml` runs rules first and selects checks by changed paths. Documentation pages trigger the site build. Changes to `SPEC.md` also run system checks because criteria must agree with tests.

`docs.yml` publishes Pages from `docs/dist`. `release.yml` maintains the release pull request. After its merge, it builds and signs the base systems, and only then publishes the release. `update.yml` schedules dependency updates on Mondays. `nightly.yml` installs the newest release as a machine does. When one of these fails on `main`, `alarm.yml` opens an issue with the label `broken`, and closes it when the workflow passes again. See [updates](/agOS/guides/releases-and-updates/) for the machine side.
