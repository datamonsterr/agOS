---
title: From Blood to a live system
description: Trace a machine definition from Blood through Nix evaluation to activation and rollback.
kind: explanation
tags: [architecture, blood, nix, core, speed]
sidebar: { order: 1 }
---

A machine starts as a Blood value. `agos evaluate config` runs the fleet in Blood’s test VM without a C compiler. `setup/generate.sh` uses the same evaluator and writes `generated/fleet.json` only on success.

## What belongs to the base

`flake.nix` clears the packages, services, files and open ports of the fleet before Nix builds the base. The base still contains the machine’s boot settings, SSH keys, memory limits and the tools needed to apply changes. Changing these settings requires a new base.

## Why a tool change is faster

The [decisions](/agOS/architecture/decisions-and-parts/#decisions) record 3.67 s for Nix input and 3.64 s for JSON. Both paths still evaluated the system. For a tool change, the Blood program in `compose/` now combines the base with indexed packages without evaluating Nix on the machine.

`agos apply` uses the Nix store to fetch missing paths and import the result. A missing package can still cost a download. See [Apply and undo](/agOS/guides/apply-and-undo/) for the sequence.

## The switch

`nix/agos/activate.sh` locks activation, remembers the live and default paths, then tests the candidate. Its check runs before the boot profile changes. A failed switch triggers rollback. A running kernel stays in place until restart.
