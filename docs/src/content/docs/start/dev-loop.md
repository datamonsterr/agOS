---
title: Measure an edit
description: Measure a live edit and compare VM test results with milestone criteria.
kind: tutorial
tags: [vm, dev, ci, speed, worktrees]
sidebar: { order: 2 }
---

Run `dev/vm` from your worktree. The path determines the guest state directory and SSH port. Keep the same checkout for a warm switch.

## Time the switch

```sh
dev/vm edit
dev/vm metric
```

The first number is milliseconds for one edit. The second is the 95th percentile over 20 edits. A failed edit produces no metric. CI alternates base and candidate on one host to catch a 10% slowdown.

## Check the change

Run `dev/check` for static checks, then `dev/vm test` for a fresh VM per test part. Run `dev/goals M0` to compare results in `.agos/` with the first milestone. A newer file can invalidate an earlier run. S9.1 needs CI timing.

For a speed experiment, commit one isolated change on a clean branch before `dev/try HOST`. It takes back a losing commit. Check `.agos/tries.tsv` before the next attempt.
