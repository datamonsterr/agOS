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
