---
title: Inspect an update and rollback
description: Check the update timer, apply a release and diagnose a failed switch.
kind: how-to
tags: [releases, updates, rollback, ci, nix]
sidebar: { order: 3 }
---

Release Please maintains a release pull request on main. Merging that request publishes the release. Compare the [changelog](/agOS/project/changelog/) with `cat /etc/agos/version` on the machine.

## Check the timer

Run `systemctl status agos-update.timer`. With `auto_update` enabled, the timer first fires after two minutes and repeats ten minutes after activation, with up to one minute of jitter. The test machine disables it.

To pause until restart, run `sudo systemctl stop agos-update.timer`. To request the latest release now on a configured machine, use `sudo agos-update`. This can change the live system.

Machines installed from a stick have automatic updates off. A manual update builds `base-bios` or `base-uefi` from the tag, then applies `/home/agent/agos/config` to it. The machine keeps your local edits. Installation uses a finished base, but this update still evaluates Nix on the machine and needs a release that includes these outputs. A signed base download is a separate goal (S2.4).

## Follow a failed switch

Inspect `journalctl -u agos-update.service` and `/run/agos-activate.log`. Activation tests the candidate and runs its own `agos-check` before setting the boot profile. On failure it attempts to restore the previous system. Check `readlink -f /run/current-system` and run `agos-check` again.

The updater records an activation failure in `/var/lib/agos/failed-release` and waits for a different tag. A successful kernel update still needs a restart.
