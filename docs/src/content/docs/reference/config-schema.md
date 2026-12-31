---
title: Machine schema
description: Find Blood machine fields, allowed values and validation limits.
kind: reference
tags: [blood, config, schema, validation]
sidebar: { order: 2 }
---

`config/schema.blood` defines `Machine`. `config/validate.blood` collects problems across the fleet before generation.

| Field | Accepted value or meaning |
| --- | --- |
| `name` | Unique, 1–63 lowercase ASCII letters, digits or hyphens. No leading or trailing hyphen |
| `role` | `.Agent` requires an SSH key. `.Test` permits an empty list |
| `boot` | `.Bios { disk: "/dev/vda" }` in the VM, or `.Uefi` |
| `state_version` | NixOS release at first installation. Keep it fixed |
| `ssh_keys` | Public key strings. The shape check requires an `ssh-`, `ecdsa-` or `sk-` prefix, a space followed by `AAAA` and at least 80 bytes |
| `open_ports` | Unique integers 1–65535 except 22. SSH is already open. Listed ports face every network |
| `packages` | nixpkgs attribute names. Dots select nested attributes |
| `watchdog_secs` | 0 disables the watchdog. Otherwise at least 10 |
| `auto_update` | Boolean controlling the update timer |
| `agent_memory_percent` | Integer from 10 through 95 inclusive |

## Validation boundary

A key can pass the shape check and still fail to authenticate. Package lookup happens during Nix evaluation. Run `setup/generate.sh` and check the resulting VM. Every new `Invalid` variant needs a test in `config/validate_tests.blood`.
