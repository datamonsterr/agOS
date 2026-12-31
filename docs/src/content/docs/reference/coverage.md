---
title: Coverage of NixOS
description: Which NixOS and Home Manager modules an agent machine needs, and how much of that the Blood config can do.
kind: reference
tags: [blood, config, nixos, home, coverage]
sidebar: { order: 4 }
---

NixOS has 2,147 modules and Home Manager has 764 files with options. We want the part that helps an agent
work alone, and all of it in Blood. This page defines that part. `dev/coverage` checks it and says what
is missing.

**In the set** is what (1) NixOS or a home profile can do, and (2) at least one of these needs:

| | An agent alone on a machine must |
|---|---|
| A1 | do its work: build, test, run and look at a project, and the databases and services it needs |
| A2 | change the machine, and take the change back |
| A3 | go on without a person: start again, repair, clean up, say what happened |
| A4 | share the machine with other agents |
| A5 | find the same tools, settings and keys on every machine |
| A6 | reach the network, the other machines and the hardware of its project |

## Verdicts

Each upstream module has one line in [modules.tsv](https://github.com/datamonsterr/agOS/blob/main/docs/modules.tsv), and each home module one in
[home.tsv](https://github.com/datamonsterr/agOS/blob/main/docs/home.tsv): `module`, `homes`, `verdict`, `why`, with tabs between them.

**Homes** counts in how many of 1,241 public configurations somebody sets an option of the module. We
took only people who run coding agents from their configuration and made three or more commits by hand
in December 2026. It shows what these people need. A 0 proves nothing: the count reads text, and
misses options that a program puts together.

| Verdict | Means | Why |
|---|---|---|
| `yes` | An agent machine needs it, and it is in the set | The use cases below, such as `U2 U6`. It is covered when all of them are ✅ |
| `base` | Every machine has it, and nobody must choose | What breaks without it |
| `no` | No agent needs it | A reason from the next table, and the fact that proves it |
| `?` | Nobody looked yet | |

| No, because | |
|---|---|
| N1 | It is for a person at a screen: looks, sound, games, a desktop. A box has its own screen (S8) |
| N2 | It serves people and not a project: web apps, mail, chat, media. It can still run as a service (U2) or a container (U11) |
| N3 | It is for hardware that no agent machine has |
| N4 | SPEC.md decided against it. Name the line |
| N5 | It is old, internal, or the same as another module. Name that one |

"I do not know it" and "few people use it" are not reasons. When in doubt, it is `yes`.

A `yes` never brings a Nix module back: `core/` only shrinks (S2.5). It gets built in Blood.

## Use cases

✅ has a passing test that names its ID · ⬜ not built yet.

### System

| | Done when an agent can, in Blood only | Homes | |
|---|---|---|---|
| U1 | add and remove a program | 1,236 | ✅ |
| U2 | run a program as a service that starts again after a crash and at boot, with its own user, folder, limits and environment | 971 | ⬜ |
| U3 | run a program at a time of day or every few minutes, also when the machine was off at that time | 556 | ⬜ |
| U4 | put a file in `/etc` with an owner and rights | 795 | ⬜ |
| U5 | open a port to every network, or only to one interface or address | 670 | ⬜ |
| U6 | add a user or a group, and put a user in a group | 1,107 | ⬜ |
| U7 | change a kernel setting (sysctl) | 580 | ⬜ |
| U8 | load or block a kernel module, and set its options | 946 | ⬜ |
| U9 | set an environment variable for every program | 781 | ⬜ |
| U10 | have a folder made with an owner and rights, and old files in it deleted | 764 | ⬜ |
| U11 | run a container image as a service | 285 | ⬜ |

### Home

| | Done when a profile in Blood | Homes | |
|---|---|---|---|
| H1 | sets Git: name, address, signing, aliases, ignored files, any other key, and other values for one folder | 952 | ⬜ |
| H2 | puts any file in the home folder, never destroys one that it did not write, and goes back like the system | 1,099 | ⬜ |
| H3 | is shared by all machines, and one machine changes a part of it | 1,241 | ⬜ |
