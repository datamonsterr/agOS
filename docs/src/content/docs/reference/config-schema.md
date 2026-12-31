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
| `role` | `.Agent` requires an SSH key. `.Test` permits an empty list |
| `boot` | `.Bios { disk: "/dev/vda" }` in the VM, or `.Uefi` |
| `state_version` | NixOS release at first installation. Keep it fixed |
| `ssh_keys` | Public key strings. The shape check requires an `ssh-`, `ecdsa-` or `sk-` prefix, a space followed by `AAAA` and at least 80 bytes |
| `open_ports` | Unique integers 1–65535 except 22. SSH is already open. Listed ports face every network |
| `packages` | Indexed package names from the first column of `agos search WORD` |
| `services` | List of `Service`, see below. Empty when left out |
| `files` | List of `File { path, text }` in `/etc`, see below. Empty when left out |
| `watchdog_secs` | 0 disables the watchdog. Otherwise at least 10 |
| `auto_update` | Boolean controlling the update timer |
| `agent_memory_percent` | Integer from 10 through 95 inclusive |
| `home` | A `Home` from `schema/home.blood` for the user `agent`. Use `empty_home()` for no settings or call a shared profile function and change individual fields |

## Home profiles

`home.files` takes `HomeFile { path, text, run }` entries. Give each file a distinct path below the home folder. Set `run` to make it executable. A path cannot contain empty, `.` or `..` parts or control characters. Files cannot be parents of other files. Everybody can read the store, so keep secrets out of the profile.

`home.git` sets `name`, `email`, `signing` (`.Off`, `.Ssh { key }` or `.Gpg { key }`), `ignore` patterns and `lfs`. Signing needs a key path or ID. For LFS, add `git-lfs` to `packages`. A nonempty ignore list owns `.config/git/ignore`.

Give `settings` a list of `GitSetting { key, value }` entries. Repeated keys keep their order and settings come last. Use `folders` for `GitFolder { folder, name, email, settings }` entries below `~/` or `/`. Empty names and addresses are omitted. An agent can override profile defaults with `git config --global`.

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
