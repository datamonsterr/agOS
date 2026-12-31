---
title: An agent’s machine
description: See how agent privileges, memory limits and worktree boxes interact.
kind: explanation
tags: [agents, t3os, memory, security, boxes]
sidebar: { order: 2 }
---

The agent account can become root without a prompt. Any key on the machine is within reach. Use a dedicated VM and give it only the credentials its work needs.

## Why three memory limits?

A limit on `user.slice` misses builds launched by the Nix daemon and containers in `machine.slice`. `nix/machine.nix` applies the configured percentage separately to both slices and `nix-daemon.service`. Each gets a 1G swap limit. These limits do not form one pooled budget.

## Why a box per worktree?

The agent stays outside the box so it can discard a broken desktop without losing its checkout. The box gets a screen, a read-only Nix store and a writable worktree. A user systemd unit owns the processes. A box separates experiments but cannot protect the host from an agent with sudo.

The [T3OS notes](https://github.com/datamonsterr/agOS/blob/main/.agents/skills/agent-machine/SKILL.md) record the failure cases behind these choices.
