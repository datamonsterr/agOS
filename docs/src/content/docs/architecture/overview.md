---
title: From Blood to a live system
description: Trace a machine definition from Blood through Nix evaluation to activation and rollback.
kind: explanation
tags: [architecture, blood, nix, core, speed]
sidebar: { order: 1 }
---

A machine starts as a Blood value. `setup/generate.sh` runs the fleet program and writes `generated/fleet.json` only after it succeeds. `nix/machine.nix` maps each package name to a nixpkgs attribute and turns machine fields into NixOS settings.

## Where the time goes

The specification records a comparison of two evaluation paths. Nix took 3.67 s and JSON took 3.64 s. Changing the input format saved only 30 ms. Nix still had to evaluate the system.

The proposed split puts a shared base in CI and leaves machine-specific work to Blood. Today Nix still joins both parts. See the [specification](/agOS/project/specification/) for the remaining S3 work.

## The switch

`nix/agos/activate.sh` locks activation, remembers the live and default paths, then tests the candidate. Its check runs before the boot profile changes. A failed switch triggers rollback. A running kernel stays in place until restart.
