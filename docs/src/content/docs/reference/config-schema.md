---
title: Machine schema
description: Find Blood machine fields, allowed values and validation limits.
kind: reference
tags: [blood, config, schema, services, validation]
sidebar: { order: 2 }
---

`schema/machine.blood` defines `Machine`. `schema/validate.blood` collects problems across the fleet before generation.

| Field | Accepted value or meaning |
| --- | --- |
| `name` | Unique, 1–63 lowercase ASCII letters, digits or hyphens. No leading or trailing hyphen |
| `role` | `.Agent` requires a key when SSH is on. `.Test` permits an empty list |
| `boot` | `.Bios { disk: "/dev/vda" }` in the VM, or `.Uefi` |
| `state_version` | NixOS release at first installation. Keep it fixed |
| `timezone` | A name from `/etc/zoneinfo`, such as `Asia/Ho_Chi_Minh`. Defaults to `UTC` |
| `ssh` | Open TCP port 22 for keys. Defaults to true. When off, the local SSH check still runs |
| `ssh_keys` | Public key strings. The shape check requires an `ssh-`, `ecdsa-` or `sk-` prefix, a space followed by `AAAA` and at least 80 bytes |
| `open_ports` | Unique integers 1–65535 except 22. Use `ssh` for port 22. Listed ports face every network |
| `packages` | Indexed package names from the first column of `agos search WORD` |
| `services` | List of `Service`, see below. Empty when left out |
| `files` | List of `File { path, text }` in `/etc`, see below. Empty when left out |
| `watchdog_secs` | 0 disables the watchdog. Otherwise at least 10 |
| `auto_update` | Boolean controlling the update timer |
| `agent_memory_percent` | Integer from 10 through 95 inclusive |

## Service

`schema/service.blood` defines it. Only `name` and `run` have no default.

| Field | Accepted value or meaning |
| --- | --- |
| `name` | Unique on the machine, 1–26 lowercase ASCII letters, digits or hyphens. Not the name of a service in the base system |
| `run` | A shell command. It starts in `/var/lib/NAME`, a folder of its own that stays |
| `packages` | Packages whose programs `run` uses. Programs of the base system are there too, the tools of the machine are not |
| `when` | `.Always`, the default: starts at boot, and again when it ends. `.At { calendar: "Mon 03:00" }`: starts at a [systemd time](https://www.freedesktop.org/software/systemd/man/latest/systemd.time.html), also later when the machine was off |
| `user` | `.Agent`, the default. `.Root`. `.Own`: a user that only this service has |
| `open_ports` | As for the machine. `agos-check` waits until something listens on them |
| `files` | Files in `/etc` for this service. A change in one of them starts it again |

All services together share the memory limit `agent_memory_percent`.

## File

`path` is below `/etc/`, and not a file of the base system. `text` is what is in it. Every user can read it, so it is no place for a secret.

## Validation boundary

A key can pass the shape check and still fail to authenticate. Package lookup happens during composition (S3.2). `nix/index.json` pins the revision, URL and hash of the index of packages available from the official cache. `compose/index.blood` looks up names and suggests up to three close matches when a name is unknown.

Run `setup/generate.sh` and check the resulting VM. Every new `Invalid` variant needs a test in `schema/validate_tests.blood`.
