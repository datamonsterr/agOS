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

An **agent machine** is an x86-64 computer that you own, or a KVM guest, as in our tests. What counts is the
result for the agent and not the program: two modules that give the same result need one use case.

## Verdicts

Each upstream module has one line in [modules.tsv](https://github.com/datamonsterr/agOS/blob/main/docs/modules.tsv), and each home module one in
[home.tsv](https://github.com/datamonsterr/agOS/blob/main/docs/home.tsv): `module`, `homes`, `verdict`, `why`, with tabs between them.

**Homes** counts in how many of 1,275 public configurations somebody sets an option of the module. We
took only people who run coding agents from their configuration and made three or more commits by hand
in December 2026. It reads text and evaluates nothing, so it is a hint and not a proof.

| Verdict | Means | Why |
|---|---|---|
| `yes` | An agent machine needs it, and it is in the set | The use cases below, such as `U2 U6`. It is covered when all of them are ✅ |
| `base` | Every machine has it with the same settings. A module with a setting that agents need to change is `yes` | What breaks without it |
| `no` | No agent needs it | A reason from the next table, and the fact that proves it |
| `?` | Nobody looked yet | |

| No, because | |
|---|---|
| N1 | It is for a person at a screen: looks, sound, games, a desktop. A box has its own screen (S8) |
| N2 | It serves people and not a project: web apps, mail, chat, media. It can still run as a service (U2) or a container (U11) |
| N3 | It only works on a machine that is not an agent machine: another processor or hypervisor, or a cloud and its agents. Drivers for parts that such a computer can have are not N3 |
| N4 | SPEC.md or [Decisions and parts](/agOS/architecture/decisions-and-parts/) decided against the result, or gives it in another way. Name the criterion or decision |
| N5 | It is old or internal, a part that another module turns on, or another program for a result that a use case already gives. Name the module or the use case |

"I do not know it" and "few people use it" are not reasons. When an agent could need a result that no use
case gives, it is `yes` with a new use case.

A `yes` never brings a Nix module back: `core/` only shrinks (S2.5). It gets built in Blood.

## Use cases

✅ has a passing test that names its ID · ⬜ not built yet. **Homes** is the same count as above. A verdict
can also name a criterion of [SPEC.md](https://github.com/datamonsterr/agOS/blob/main/SPEC.md), such as `S7.1`
for keys, `S6.1` for shares of the machine or `S10.4` for the GPU. They are not repeated here.

### System

| | Done when an agent can, in Blood only | Homes | |
|---|---|---|---|
| U1 | add and remove a program | 1,273 | ✅ |
| U2 | run a program as a service: again after a crash and at boot, or when something connects to it, calls it over D-Bus or changes a file. With its own user, folder, limits, environment and rights, a step before the first start, and only the files and devices that it names | 1,027 | ⬜ |
| U3 | run a program at a time of day or every few minutes, also when the machine was off at that time | 596 | ✅ |
| U4 | put a file in `/etc` with an owner and rights | 888 | ✅ |
| U5 | open a port to every network, or only to one interface or address, forward one to a container, VM or other machine, and stop one user or service from reaching a network | 891 | ⬜ |
| U6 | add a user or a group, put a user in a group, and give it the ID ranges that containers without root need | 1,205 | ⬜ |
| U7 | change a kernel setting (sysctl), or a value in `/sys` also when its device appears later | 664 | ⬜ |
| U8 | load or block a kernel module, set its options, and add one that CI built, or firmware | 1,051 | ⬜ |
| U9 | set an environment variable for every program, also for services and commands over SSH | 891 | ⬜ |
| U10 | have a folder made with an owner and rights, and old files in it deleted | 812 | ✅ |
| U11 | run a container image as a service | 317 | ⬜ |
| U12 | start a virtual machine with KVM, UEFI and a network, and throw it away or have it back after a restart | 477 | ⬜ |
| U13 | run and build programs for another processor, such as arm64, and start a file of another format, such as an AppImage | 401 | ⬜ |
| U14 | add a package cache with its key, and set the limits of the Nix daemon | 1,176 | ⬜ |
| U15 | build on another machine | 212 | ⬜ |
| U16 | trust the certificate of a company or a test server, in every program | 191 | ⬜ |
| U17 | give a name an address, choose the DNS servers, and add another source of names, such as mDNS | 889 | ⬜ |
| U18 | use a device without root, or start a service when it appears: a phone, a USB or serial port, a camera | 793 | ✅ |
| U19 | choose the kernel and its start parameters, from those that CI built | 906 | ⬜ |
| U20 | mount a disk, a folder, a network share or several disks as one (RAID, LVM), and start without it when it is missing | 1,022 | ⬜ |
| U21 | set the time zone and the language | 1,061 | ⬜ |
| U22 | have a database for a project, ready with a user and a password file | 330 | ⬜ |
| U23 | set a fixed address or a wireless network, without losing the machine when it is wrong | 1,062 | ⬜ |
| U24 | join a private network without a person, such as Tailscale or WireGuard | 836 | ⬜ |
| U25 | start the containers of a project with Docker commands, Compose files and the Docker socket, without root | 885 | ⬜ |
| U26 | give one program more rights than its user has (setuid or a capability), and not the whole command | 146 | ⬜ |
| U27 | add the driver libraries for graphics, video and computing on a GPU or NPU, for programs and containers | 895 | ⬜ |
| U28 | choose where the memory goes when it is full: a swap file, a swap disk or compressed memory | 947 | ⬜ |
| U29 | have an encrypted disk on a machine that still starts again without a person, and reach it over the network when that fails | 390 | ⬜ |
| U30 | give a service a key by its name, as a file or a variable, and the new value after a change | 700 | ⬜ |
| U31 | keep copies of a folder or a database on another machine, and bring one file back | 361 | ⬜ |
| U32 | run a program when a service fails, with its last log lines | 223 | ✅ |
| U33 | say what must work after each change, so that a change that breaks it is taken back | 37 | ⬜ |
| U34 | choose the fonts that a browser, a PDF and a picture of a page use | 1,047 | ⬜ |
| U35 | give a project a name with a certificate that renews itself, in front of its port | 522 | ⬜ |
| U36 | share a folder with other machines | 240 | ⬜ |
| U37 | use a program that keeps its login in the Secret Service, without a password | 460 | ⬜ |
| U38 | add a program that the official cache may not give away, such as CUDA, VS Code or Chrome, from its maker and at a fixed version | 879 | ⬜ |
| U39 | find the package that has a missing command, library or header | 349 | ⬜ |

### Home

| | Done when a profile in Blood | Homes | |
|---|---|---|---|
| H1 | sets Git: name, address, signing, aliases, ignored files, any other key, and other values for one folder | 1,096 | ✅ |
| H2 | puts any text file in the home folder, never destroys one that it did not write, and goes back like the system | 1,159 | ✅ |
| H3 | is shared by all machines, and one machine changes a part of it | 1,048 | ✅ |
| H4 | sets the shell: aliases, functions and start lines, the same in Bash, Zsh and Fish | 1,210 | ✅ |
| H5 | sets environment variables and the search path, also for the user's services and commands over SSH | 1,020 | ✅ |
| H6 | writes the settings of any tool as JSON, TOML, YAML, INI or lines of key and value from Blood values, and starts it in each shell | 1,081 | ✅ |
| H7 | sets keys in a file that a program also changes itself: ours win, and the others stay | 461 | ✅ |
| H8 | sets the SSH client: hosts, order, keys, and known hosts | 852 | ⬜ |
| H9 | loads the environment of a project when a shell enters its folder, without a question | 957 | ✅ |
| H10 | runs services, sockets and timers of the user, and starts them again when their settings change | 960 | ⬜ |
| H11 | gives Claude Code, Codex and OpenCode the same instructions, skills, commands and subagents from one source, next to those that an agent adds | 625 | ⬜ |
| H12 | gives each of them the same MCP servers in its own format, with keys by name and never as text | 407 | ⬜ |
| H13 | sets the model, permissions, hooks and status line of each agent, and keeps what the agent changes | 502 | ⬜ |
| H14 | runs a program once after a change of the profile, and says so when it fails | 906 | ⬜ |
| H15 | puts a large file, a binary file or a whole folder next to the config into the home folder | 501 | ✅ |
| H16 | gives an agent a plugin or a folder of skills from a repository, at a fixed version | 480 | ⬜ |
| H17 | chooses which program opens a web address, a file type or the address scheme of an app, on the machine and in a box | 507 | ⬜ |
