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

Machines installed from a stick have `auto_update: false`. Set it to `true` and run `agos apply` to start the timer. `agos-update` takes `base-bios` or `base-uefi` from the same signed file, and applies the config that is live. An edit in `~/agos/config` that you did not apply yet stays there and changes nothing.

## Follow a failed switch

Inspect `journalctl -u agos-update.service` and `/run/agos-activate.log`. Activation tests the candidate and runs its own `agos-check` before setting the boot profile. On failure it attempts to restore the previous system. Check `readlink -f /run/current-system` and run `agos-check` again.

Each release has one file with the finished base system of each machine in `config/`, and the two for machines from the installer. `agos-update` downloads it, and Nix installs only what has the signature of agOS or of the official cache. The firmware of installed machines is in a second file. The updater downloads it only when the machine does not have that firmware yet. The machine builds nothing and evaluates no Nix. Then it applies its own config again, which is in `/run/current-system/agos/config`. A new release can refuse an old setting: the log names it, and the machine stays on its release until you change the config.

The updater records an activation failure in `/var/lib/agos/failed-release` and waits for a different tag. A successful kernel update still needs a restart.
