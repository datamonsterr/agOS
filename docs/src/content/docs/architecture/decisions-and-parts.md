---
title: Decisions and parts
description: Why agOS is built this way, and which parts of other projects it takes, copies or refuses.
kind: explanation
tags: [architecture, decisions, parts, roadmap]
sidebar: { order: 3 }
---

The [specification](/agOS/project/specification/) says what agOS must do, and an ID such as S3.1 is a criterion there. This page has the choices that shape
the whole system. How each part works is in the code, its comments and its tests.

## Why a core of our own

Edit to live is the time from a saved edit to a running system that passed `agos-check`, 95 of 100 times, on the reference box:

| | NixOS | agOS, for a tool | Target, for all of S3.1 |
|---|---|---|---|
| **Edit to live** | 10.2 s, unchecked | 1.9 s | **2 s** |

Blood reads the config, takes the base system, and makes a new one with your tools, services and
settings. It writes no Nix code, so there is nothing
to evaluate. Packages are the same store paths as in NixOS, so new nixpkgs versions keep working.

## Why the installer works like this

- **The stick is the configuration.** Without that, another computer, a server or an account would have to exist first. The first install writes the answers on the stick, and you can edit them on any computer.
- **It never evaluates Nix.** The stick has a finished system, so an install needs a copy and one small config.
- **Its page is a web page in Chromium.** Chromium also draws without a graphics driver, and an agent can test the page.
- **The installer over SSH** has [its own reasons](/agOS/start/install-over-ssh/#why-it-works-like-this).

## Decisions

| Decision | Because |
|---|---|
| Fork the NixOS core, not the packages | The core decides the speed. 77,000 packages are already built in the official cache, and a changed one would compile on your machine |
| Build in two parts: a base from CI, and the machine's own part in Blood | Only this removes the Nix evaluation from the machine. The language alone does not: one change took 3.67 s to evaluate from Nix, and 3.64 s from JSON |
| Move from Nix to Blood step by step | The system boots and passes its tests after every step |
| Services in Blood only, no NixOS modules from outside | Every change stays live in seconds. The cost: we write the few lines for a service that nixpkgs has a module for, or run it as a container |
| CI builds a patched package or a new kernel once | No machine compiles |
| Goldfish read each plan, and the owner does not | A new agent sees what the author cannot, and is there at night. `dev/goldfish` |
| Agents merge when `ci` is green | A person who approves each change is the slowest part. Any change can be taken back |
| Two repositories | This public one has the system. A private one has your machines and encrypted keys, and names the agOS release that they run |
| Keep the Nix store and its daemon | They give undo, cleanup and signed downloads. They are not the slow part |
| systemd stays | Services, limits, queues and logs that agents already know |
| The files of a config are in the system that it made | An update applies them to the next base system, and an agent that repairs a machine reads what it should be |
| One base for UEFI and one for BIOS, without a name | The installer copies it, and the config adds the rest |
| A release has the firmware of a PC in its own file | 426 MB, and few releases change it |
| GOAT 2, T3 Code and Orca come from their makers | Their names and licenses belong to others |
| Each machine downloads Claude Code from its maker | Its license does not let us give it away. Nix on the machine takes only the file that CI has tested |
| Podman stays stock | We only need our own box. We fork it when we have a patch that it needs |
| Agents work on the machine, and only try things in a box | GOAT starts them there, in worktrees that must outlive a box |
| One box for each Git worktree | With one for a project, two agents move the same mouse and want the same port. With one for a command, the installed app is gone each time |
| A box shares the Nix store and the package caches, and nothing else but its worktree | So it needs no image and no download, and can always be thrown away |
| systemd runs a box, and not GOAT | It would end when GOAT restarts |
| Agents are root | Questions stop the work. The cost: an agent can read every key on its machine. So S7 protects keys from accidents, and not from an agent that wants them |
| A key goes through a pipe into one command, and the output of that command is filtered | So no log, session or setting of the box ever holds it |
| What an agent starts ends with it, except its box. What must go on is a service: `agos job run` (S5.3) | T3OS has no such rule, and there servers stop too early or never |
| When the start of a machine hangs, the kernel restarts it (S5.5) | The hardware watchdog works only when systemd runs. Not covered: a hang in the boot loader, which no change of a config writes |

## Parts

We looked at about 60 projects in December 2026. Before you add
something, look here. "Take" is used as it is. "Copy" is an idea or a few files, with their license.

| Part | | For | Why, and what to watch |
|---|---|---|---|
| [Podman](https://github.com/podman-container-tools/podman) with `--rootfs FOLDER:O` | Take | S8 | A box without an image. A failed start leaves a mount (its issue 30256) |
| [TigerVNC](https://github.com/TigerVNC/tigervnc) and openbox | Take | S8 | One program is the screen and its VNC server |
| [GOAT 2](https://github.com/goat-si/goat) | Take | S5.3 | MIT. The server from its release, pinned with its hash like Claude Code, in our own unit and without its own updater. When it stops, its agents stop too |
| [T3OS](https://github.com/pingdotgg/t3os) desktop tools | Copy | S8.2 | MIT. Mouse, keyboard and the MCP server, with the hard cases solved. Claude Code needs `claude mcp add` for each user: a server for the whole machine would turn off all others |
| [agent-box](https://github.com/0xferrous/agent-box) | Copy | S8.4 | The mounts that make Git and Nix work in a box |
| The list of desktop libraries in nixpkgs (`appimageTools`) | Take | S8.3 | What AppImages expect. Most of it comes with Chromium anyway |
| [Playwright](https://github.com/microsoft/playwright-cli) | Take | S8.2 | Page text costs fewer tokens than pictures. Only in a box, and turn Chromium's sandbox on: it is off there |
| [sops](https://github.com/getsops/sops), age, and `sops-install-secrets` of [sops-nix](https://github.com/Mic92/sops-nix) | Take | S7 | No server and no Nix evaluation. Keys stay out of the system, or undo would bring an old one back |
| [clan](https://clan.lol) vars | Copy | S7 | The config says how each key is made and when it ends |
| [Tailscale](https://tailscale.com) with tags | Take | S5.2, S10 | A second door when the SSH server is broken. A machine without a tag drops out after 180 days |
| [deploy-rs](https://github.com/serokell/deploy-rs) | Copy | S5.1 | Keep a system only after a login from outside. A systemd timer does it here |
| Boot counting of systemd-boot, one-time entries of GRUB | Take | S5.4 | Both are in our core. GRUB needs a small ext4 `/boot` |
| One file in a GitHub release as a Nix cache | Take | S2.4 | No server and no account. Without Claude Code in it |
| systemd slices with a queue (`ConcurrencySoftMax`) | Take | S6.1, S6.2 | Counts jobs and not memory. A job that starts another one and waits for it can hang |
| zswap instead of zram | Try | S6.5 | Moves the memory of waiting agents to the disk and counts it for the right one. First repeat S4.4 with it |
| [sccache](https://github.com/mozilla/sccache) | Take | S6.6 | Shares compiled Rust between worktrees. Only in client mode: its server compiles outside the memory limits |
| [pi-autoresearch](https://github.com/davebcn87/pi-autoresearch) | Copy | S1.6 | Checks before "keep", repeat when the gain is near the noise, a log that survives a revert |
| [Elephant-Goldfish Model](https://github.com/google/elephant-goldfish-model) | Copy | How we build | The reviewers and standards, unchanged, in the skill `egm`. Not its steps: they wait for a person at each stage |
| [zizmor](https://github.com/zizmorcore/zizmor) | Take | S9 | Finds unsafe workflows |
| T3OS workflows | Copy | S9 | A nightly install of the newest release, one issue for each thing that is broken, and a check for private data that prints only the place |

**Not used:** comin, colmena, home-manager and disko (they evaluate Nix on the machine or do more than
we need), secret servers (one more thing that must be up), distrobox and toolbx (they join the machine
instead of keeping it clean), microvm.nix (512 MB for each), earlyoom, systemd-oomd and other
schedulers (they end agents or ignore their shares), snapshots of the test VM (they break when the
store changes), CI caches (the official cache already has almost everything).

**Learned from:** [finix](https://github.com/finix-community/finix),
[not-os](https://github.com/cleverca22/not-os) and [NixNG](https://github.com/nix-community/NixNG)
(own cores on nixpkgs packages), [system-manager](https://github.com/numtide/system-manager)
(services without NixOS).
