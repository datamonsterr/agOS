---
title: Boot a VM
description: Boot agOS locally or over SSH, check the guest and shut it down.
kind: tutorial
tags: [vm, quickstart, nix, docker]
sidebar: { order: 1 }
---

> [!WARNING]
> Use a disposable Linux host with KVM and Nix. To put agOS on a real computer, [install it from a USB stick](/agOS/start/install/) or [over SSH](/agOS/start/install-over-ssh/). Agents have passwordless sudo, so keep personal files and credentials out.

## Boot and check

From the root of the checkout:

```sh
dev/vm
dev/vm ssh
```

The first command builds the system, starts the VM and checks it. In the guest, run `cat /etc/agos/version` and `agos-check`. Look for `FAIL` lines and their criterion IDs. Run `exit` to return to the host.

## Use another host

Without local KVM or Nix, choose a disposable Linux VM with Docker, nested KVM and SSH access. Replace `HOST` with its SSH name.

```sh
dev/remote HOST dev/vm
dev/remote HOST dev/vm ssh cat /etc/agos/version
dev/remote HOST dev/vm down
```

The remote container and downloads persist between runs.

## Finish

Keep the local guest up for the [edit loop](/agOS/start/dev-loop/). When finished, run `dev/vm down`. It deletes the guest disk. Save anything you need first.
