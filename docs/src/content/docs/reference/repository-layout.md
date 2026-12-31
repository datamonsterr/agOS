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
| `config/` | Fleet and agent tools |
| `schema/` | Machine fields, validation and tests |
| `compose/` | Package lookup and system assembly in Blood |
| `nix/index.json` | Revision, download URL and hash for the package index built by `setup/index.sh` |
| `generated/fleet.json` | Output of `setup/generate.sh` |
| `core/` | Forked NixOS core |
| `nix/machine.nix` | Fleet fields to system settings |
| `nix/agos/` | Activation, checks, command dispatch and updates |
| `boxes/__main__.py` | Box command parsing and dispatch |
| `boxes/box.py` | Box lifetime, screenshots and viewer |
| `boxes/screen.py` | Mouse, keyboard, windows and Chromium |
| `boxes/mcp.py` | MCP server for box tools |
| `installer/bundle.json` | The software that the installer offers, and why |
| `installer/config.py` | Answers of the installer to the Blood config of the new machine |
| `installer/stick/` | The USB stick: its system, the page, the disk rules and the saved answers |
| `dev/` | VM loop, comparisons, goals and rules |
| `setup/` | Toolchain, upstream updates and repository setup |
| `docs/` | Starlight sources and search |

## Workflows

Under `.github/workflows/`, `ci.yml` runs rules first and selects checks by changed paths. Documentation pages trigger the site build. Changes to `SPEC.md` also run system checks because criteria must agree with tests.

`docs.yml` publishes Pages from `docs/dist`. `release.yml` maintains the release pull request. `update.yml` schedules dependency updates on Mondays. See [updates](/agOS/guides/releases-and-updates/) for the machine side.
