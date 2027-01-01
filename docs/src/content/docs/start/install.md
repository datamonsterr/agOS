---
title: Install from a USB stick
description: Make the stick, answer its questions once, and let it install the next machines by itself.
kind: tutorial
tags: [installer, usb, disk, secrets]
sidebar: { order: 0 }
---

> [!WARNING]
> The installer erases a whole disk. Agents on agOS have full control of the machine, so use one that has nothing else on it.

You need a 64-bit PC with 4 GB of memory, an empty disk of 20 GB or more, and internet. The stick needs 4 GB. A network is always needed, by cable or Wi-Fi: the installer sets the clock from it, and looks for each download before it erases anything.

## Make the stick

There is no image to download yet. On Linux with Nix, build it and write it:

```sh
dev/stick
dev/stick write /dev/sdX
```

`lsblk` shows the name of your stick. The command shows what is on it and asks for the name again. It refuses every disk that is not on USB, and every disk that this computer uses. Without Nix here, `dev/remote HOST dev/stick` builds the image on another computer and brings it to `.agos/agos-stick.iso`.

On a Mac or Windows, write the image with a program such as balenaEtcher. It must write the image to the whole stick. A tool that starts image files from a stick, such as Ventoy, does not work.

The stick then has a small drive with the name AGOS-STICK, which every system can open. Copy the public half of your SSH key to it, for example `id_ed25519.pub`, and the installer offers it.

## Start from it

Turn Secure Boot off in the firmware settings. Then start the computer from the stick, with its boot menu key: often F12, F11, F9 or Esc. If the screen stays black, start again and choose **safe graphics**.

The installer first looks at the disks, and reads places on each one that looks empty. With a slow disk this takes a minute, and the page says so. A disk counts as empty when it has no partition, no file system, and nothing at its start, at its end and at 2,000 places between.

## Answer the questions

Use the arrow keys, Space and Enter, or a mouse. There are six pages.

1. **Is this computer ready?** It checks memory, network and clock. Without a cable, choose a Wi-Fi here.
2. **Machine.** Its name and the time zone.
3. **Disk.** Each internal disk, with what is on it. agOS uses the whole disk and cannot share it with another system. Only a single empty disk is chosen for you.
4. **Software.** Start with **Recommended**, **Minimal** or **GOAT**, add your languages, and change single parts in the list. Most of the default choice is on the stick. The page counts what the machine still downloads.
5. **Access.** Your SSH keys: from GitHub by user name, from the stick, or typed. A Tailscale key is optional. Compare the fingerprints with `ssh-keygen -lf KEY.pub`.
6. **Erase and install.** Nothing on a disk changes before you press this button.

![The page for the disk. The chosen one shows its partitions](../../../assets/install/disk.png)

![The page for the software, with the recommended choice](../../../assets/install/software.png)

![The last page before the install, with the disk that it erases](../../../assets/install/summary.png)

Nothing asks for a user, a password or partitions. The user is `agent`, and no password exists.

![The last page after the install, with the command to log in](../../../assets/install/done.png)

When it is ready, pull the stick out, and the machine restarts. A machine with UEFI also restarts by itself after 30 seconds. Then [use the machine](/agOS/guides/installed-machine/).

## Install the next machine

The stick keeps your answers. Start the next computer from it:

| The computer has | What happens |
| --- | --- |
| One empty disk | It installs after 10 seconds. Enter stops it |
| A disk with data, or several disks | It shows the disks. One key erases the chosen one and installs |
| agOS already | Nothing. It asks you to pull the stick out. **Install it again** erases it, after one more question |

When a disk changes, or another one appears, while the installer waits, it asks again. With two agOS sticks in one computer, it stops until you pull one out.

![The question before the installer erases a disk with data](../../../assets/install/ask.png)

Only one disk in a computer can have agOS, because the system finds its partitions by name. The installer refuses to use a second one, and says which disk to take out.

![The ten seconds before an install without a question](../../../assets/install/countdown.png)

The next machine gets the next free name: after `agos-1` comes `agos-2`. The stick remembers them in `machines.json`. When this file is damaged, it asks you for a name, and keeps the file as `machines.damaged-1.json`. Choose **Change the configuration** to see the questions again.

The last page has two choices, and both are off:

- **Keep the Wi-Fi password and the Tailscale key on the stick.** You see this only when you typed one of them. Who finds the stick can then read them. Without this, you type them on each machine. For more than one machine, make a reusable Tailscale key. If you change your mind, make a new Tailscale key: the memory of a stick can hold an old copy.
- **Erase the disk of other machines without asking.** A machine with one disk is then erased after 30 seconds, also when it has data. Use this only for a stick that stays with you.

## Files on the stick

| File | Holds |
| --- | --- |
| `agos/answers.json` | Your answers. Write it by hand to answer before the first install. `README.txt` has an example. Delete it to get the questions back |
| `agos/machines.json` | The names in use |
| `agos/secrets.json` | Only with the first choice above |
| `agos/install.log` | The log of an install that failed, without passwords and keys |
| `*.pub` | Public SSH keys to offer |

If a file is broken, the installer says why in one line and shows the questions.

## What it sends

The installer asks `cloudflare.com` for the country of your address, to suggest a time zone. It does not wait for the answer. It gets packages from `cache.nixos.org`, Claude Code from `downloads.claude.ai`, and keys from `github.com` if you type a user name there. At its first start, the machine gets GOAT 2, T3 Code and Orca from `github.com`.

## When it fails

The page shows the reason and the log. **Try again** starts over on the same disk. When the installer itself stops, the page says that too, and goes on by itself when it is back. Ctrl+Alt+F2 opens a shell for root, and Ctrl+Alt+F1 goes back.

`dev/stick test` installs three virtual machines from the real image, with UEFI and BIOS, and starts the first one from the stick again. It takes too long for a pull request, so somebody runs it by hand after a change of the installer. It has not been tried on a real computer yet, and not with Wi-Fi.
