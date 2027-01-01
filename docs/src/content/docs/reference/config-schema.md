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
| `ssh` | Open TCP port 22 for keys. Defaults to true. When off, no SSH server runs |
| `ssh_keys` | Public key strings. The shape check requires an `ssh-`, `ecdsa-` or `sk-` prefix, a space followed by `AAAA` and at least 80 bytes |
| `open_ports` | Unique integers 1–65535 except 22. Use `ssh` for port 22. Listed ports face every network |
| `packages` | Indexed package names from the first column of `agos search WORD` |
| `services` | List of `Service`, see below. Empty when left out |
| `files` | List of `File { path, text }` in `/etc`, see below. Empty when left out |
| `watchdog_secs` | 0 disables the watchdog. Otherwise at least 10 |
| `auto_update` | Boolean controlling the update timer |
| `agent_memory_percent` | Integer from 10 through 95 inclusive |
| `home` | A `Home` from `schema/home.blood` with Git defaults for the machine and files for `agent`. Defaults to `empty_home()` |
| `parts` | List of `Part` values from `schema/part.blood`. Defaults to `[]` |

## Parts

Use a `Part` to share a group of settings across machines. Its `packages`, `services`, `files` and `open_ports` follow the same rules as the machine's lists. Each defaults to `[]`.

```blood
namespace fleet

pub fn status_page(port: u64) -> Part {
    Part { packages: ["curl"], services: [web_page(port, "Ready")] }
}
```

Set `parts: [status_page(8080)]` on a machine. The machine's own settings come first, followed by the parts in order. Each package is kept once. Service names, file paths and ports must be unique across all parts and the machine, including the files and ports of services. A conflict names both places, such as `machine` and `parts[0]`. Changes to parts go live with `agos apply`.

## Home profiles

Share a profile by returning a `Home` from a function in `config/`. Set `home: my_home()` on each machine that shares the defaults. Use `home: box_home()` on the one that needs its own email address.

```blood
namespace fleet

pub fn my_home() -> Home {
    let h = empty_home()
    h.git.name = "Agent"
    h
}

pub fn box_home() -> Home {
    let h = my_home()
    h.git.email = "box@example.com"
    h
}
```

### Files

`home.files` takes `HomeFile { path, text, run }` entries. Set `run` to make a file executable. Everybody can read the store, so keep secrets out of the profile, including Git settings.

Give each file a distinct path below the home folder. A path cannot contain empty, `.` or `..` parts or control characters. Files cannot be parents of other files. Leave `.gitconfig`, `.config/git/config` and `.local/state/agos/home` free for Git and agOS, including their parents and descendants. A nonempty `git.ignore` list also reserves `.config/git/ignore`.

Each managed path in the home of `agent` links to a read-only file. Its text changes with the system. If a program replaces the link with a file, the next `agos apply` refuses the whole change. [Move the file aside or change the profile](/agOS/guides/apply-and-undo/#check-and-switch) before trying again.

### Git

`home.git` sets `name`, `email`, `signing` (`.Off`, `.Ssh { key }` or `.Gpg { key }`), `ignore` patterns and `lfs`. Signing needs a key path or ID. For LFS, add `git-lfs` to `packages`. Empty names and addresses are omitted.

`settings` is an ordered list of `GitSetting { key, value }` entries. Use `section.key` or `section.subsection.key` and start the final part with an ASCII letter. Git text cannot contain NUL. Keys and folder names cannot contain line breaks.

Settings follow the generated defaults, including when a key repeats. Matching `GitFolder { folder, name, email, settings }` entries in `folders` come last, so they can override a general setting. Use a literal path starting with `~/` or `/`. Git matches the location of the repository's `.git` directory. A linked worktree follows the main repository, even when the worktree is elsewhere.

Git reads the defaults through `/etc/gitconfig` for all users, including `sudo git`. Each user can still override them with `git config --global`. Only `agent` gets the home links, including the ignore file. An `agos box` has its own `/etc` and home folder, so it inherits neither the host's Git settings nor its links.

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
