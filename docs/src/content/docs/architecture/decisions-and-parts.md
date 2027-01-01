---
title: Why fork the core?
description: Learn why agOS forks the NixOS core and keeps packages from nixpkgs.
kind: explanation
tags: [architecture, decisions, parts, roadmap]
sidebar: { order: 3 }
---

The core controls evaluation and activation. Keeping packages in nixpkgs preserves access to prebuilt downloads. `dev/check nix` compares the fork with upstream and asks an empty store which packages it would compile.

## Keep the fork small

`core/UPSTREAM` must match the nixpkgs revision in `flake.lock`. `dev/rules` counts module entries and refuses a higher `core/module-limit` than the base branch. Move machine policy into Blood as the fork shrinks.

## Read the parts table

The [parts table](/agOS/project/specification/#parts) records which tools to take and which ideas to copy. Check the linked criterion before relying on a feature. S8.1 covers starting a box. S8.7 separately tracks publishing a portable image. A working local screen says nothing about image availability.

## Why a change is live in 2 seconds

- **The tools of a config have a folder of their own, before the one of the base.** Adding them to the folder of the base copies its 2,500 links. That took 0.29 s, and this takes 0.04 s.
- **Services of a config are in a folder that systemd reads before its own**, `units` in the system. Adding them to the folder of the base copies its 440 links. The switch looks only at what we made, so NixOS's own, which takes 2 s, runs only for a new base.
- **Open ports have their own chain in the firewall.** One write changes all of them in 0.03 s. A reload of the firewall takes 0.7 s.
- **The boot menu names the default system, and not one version of it.** So a change or an undo writes one link and never the boot loader.

## Why the installer works like this

- **The stick is the configuration.** Without that, another computer, a server or an account would have to exist first. The first install writes the answers on the stick, and you can edit them on any computer.
- **It never evaluates Nix.** The stick has a finished system, so an install needs a copy and one small config.
- **Its page is a web page in Chromium.** Chromium also draws without a graphics driver, and an agent can test the page.

## Why the installer over SSH works like this

- **It starts once from the old boot menu, in memory.** The old Linux stays the default until the disk is erased, so a restart is the way back.
- **It is the same for all machines, and rules choose the files.** t3os was put on a machine this way in December 2026. There, an image was made for the disk of each machine and tried in a VM, which took hours, and an agent chose what to restore.
- **All downloads and the check of the config come while the old Linux still works.** The installer checks them again in memory. A slow line does not make the machine be away for longer, and most failures need no restart.
- **One link decides between the way back and the erase.** Only one side can make it, so a machine that restarts by itself never has a disk that is half erased.
- **The files go to the computer that runs the command, and small ones stay in memory too.** A power cut after the erase loses nothing, and GOAT is back without a connection.
- **The installer is the first thing on the new disk, with its own boot loader.** agOS gets the boot loader when all of it is there. So a power cut or a hang in the middle brings back a machine that answers SSH.
- **An agOS that somebody has reached is never replaced by itself.** It can have work that is in no copy. Only two starts in a row that nobody could reach bring the installer back, and then it names what is new and asks.
