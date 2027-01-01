---
title: Install over SSH
description: Replace the Linux on a machine with agOS, without a stick and with nobody there.
kind: tutorial
tags: [installer, ssh, disk, secrets]
sidebar: { order: 1 }
---

> [!WARNING]
> This erases the whole disk that holds the old Linux. Agents on agOS have full control of the machine.

One command looks at a machine that runs another Linux, shows a plan, and changes nothing. The same command with the serial number of the disk puts agOS there. The machine keeps its name, its SSH host key, its Tailscale sign-in, the home folder of its user, and GOAT with its threads.

## What the machine needs

- A 64-bit PC that was sold with 8 GB of memory or more. The installer runs in memory.
- A Linux that starts with GRUB, with its files on ext4 or XFS. LVM is fine, but `/boot` must be ext4 and outside it. Secure Boot and disk encryption must be off.
- A network cable and an address from DHCP.
- A user that logs in with an SSH key and has `sudo` without a password.
- About 6 GB of free space on `/`.

The plan checks all of this and names what is missing. It also refuses a disk with something that it cannot name, such as a partition without a file system that it knows, a second copy of the same file system, or a home folder that comes from another disk. Everything on the disk is copied to your computer first, so it needs the space.

## Look at the plan

From a checkout of agOS, on Linux with Nix:

```sh
installer/remote USER@HOST
```

It takes some seconds. The plan shows the disk that it would erase and what happens to each folder:

| In the plan | What happens |
| --- | --- |
| home folder, first | It travels in memory and is there at the first start: GOAT, SSH keys, settings, sign-ins of the coding tools |
| home folder, rest | It comes back into the home folder: your projects, and all that no rule names |
| home folder, made again | Caches and programs. It stays in the copy on your computer |
| outside the home folder | `/etc`, `/srv`, volumes of Docker and more. It stays in the copy on your computer |
| in no copy | Programs of the old Linux, images of containers and other downloads |
| LOST | What a container wrote outside of its volumes. The plan names each container, so save what you need first |
| Closed | Ports of Docker containers that were open to other machines. agOS keeps them closed until its config opens them, and the plan has the lines for it. It cannot list the ports of Podman, or of a container in the network of the machine, and says so |

No person picks files. The rules are in `installer/files.tsv`, each with its reason. A Git checkout and a file with the name `.env` are always in the copy, also inside a cache.

## Install

```sh
installer/remote USER@HOST --erase SERIAL
```

`SERIAL` is in the last line of the plan. The command then does all of this:

1. It sends the installer to the old Linux and downloads every program there. It also checks the config. The machine still does its work.
2. It starts the installer once, in memory, and copies the files of the disk to your computer. Both sides compare the checksums.
3. It erases the disk, installs agOS and puts the files back. From here on it needs no connection.
4. agOS starts and shows that it can be reached and that `agos-check` passes. Then it deletes the installer from its disk.

In a test on a virtual machine, the machine was away for 4 to 5 minutes, and the time that the copy of its files took. Before that, the downloads took 2 minutes. A slow line makes only the downloads and the copy longer.

The user is now `agent`: use `ssh agent@HOST`. The old home folder stays as a link, so old paths still work. [Use an installed machine](/agOS/guides/installed-machine/) says what comes next.

## Give it your own config

Without one, the machine gets the default programs, plus GOAT and Tailscale if it had them. To use your own, name the `config` folder of an agOS configuration with exactly one machine. `workspace.blood` and `schema` must be beside it:

```sh
installer/remote USER@HOST --config ~/agos/config --erase SERIAL
```

It refuses a config that would lock you out, such as one without your key. It also refuses one with `home.folders`: add those folders in agOS, with `agos apply`.

## When something fails

Run the same command again, at any time. It asks the machine how far it is, and goes on from there.

| When | What the machine does by itself |
| --- | --- |
| Before the disk is erased | A failure, or 150 seconds without your computer, brings the old Linux back. Its files are as they were |
| While it installs | It needs no connection. If the install fails, the installer stays and answers `ssh root@HOST` |
| A power cut or a hang while it installs | The installer is the first thing on the new disk. It starts from there and answers `ssh root@HOST` |
| Nobody can reach the new agOS | It restarts after 5 minutes. After two such starts the installer comes back and answers `ssh root@HOST` |
| You can reach agOS, but `agos-check` fails | It stays, and so does the installer on its disk. `agos-update`, `agos undo` and `agos apply --base` refuse to change its base until all is well. When all is well, run `sudo systemctl restart agos-confirm` on it |
| Then nobody can get in any more, for 5 minutes | It restarts, and after two starts that nobody can reach, the installer comes back. An open SSH login or one in the last 5 minutes stops this, and the internet can be away |

The machine keeps its SSH host key and its login in all of these. So an agent can log in, look for the cause, and go on: `/.agos-remote/log` in the installer says what has failed. Change the cause there, or change the config or `installer/` in your checkout, and run the same command again. After a failed install, it sends the config and the program of your computer again.

### agOS worked, and then the installer came back

This happens when nobody could reach agOS for two starts in a row, for example without a network, and before it had shown that all is well. Its disk can have work that is in no copy, so the command erases nothing. It names the folders with new files. Start that agOS again:

```sh
installer/remote USER@HOST --start-agos
```

Or lose what is new there, and install once more from the copy on your computer:

```sh
installer/remote USER@HOST --erase SERIAL --discard-agos
```

### What stays on the old Linux

If you do not want to go on after a failure, the old Linux still has the files of the installer. `sudo rm -r /.agos-remote /boot/agos-remote` deletes them. Its boot menu is as it was. Only when your computer was gone too, the menu can still have an entry of agOS. It never starts by itself, and `sudo rm /boot/grub/custom.cfg` deletes it.

### When a person must go to the machine

- After a power cut or a hang in the first moments of the erase, until the installer is on the new disk. This takes about a minute. Then it needs a stick.
- After a power cut in the second in which the new boot menu of a UEFI machine has no way back yet, and only when nobody can reach the new agOS either.
- While the network is away. The installer waits for it, and nobody can log in before.
- When a kernel stops so early that its watchdog does not run yet, or when the computer has no watchdog.
- When the new disk itself is broken.

## The copy on your computer

It is in `~/.local/state/agos/remote/HOST/`, and only you can read it. It has every sign-in of the old machine, so delete it when you miss nothing. `AGOS_REMOTE_STATE` names another folder. The command never deletes the files of an earlier machine there. The plan names those that it kept. If agOS has a file of its own at the same place, the new one stays, and `/var/lib/agos/not-put-back` on the machine has its name.

Your old `~/.bashrc` comes back too, also when your config has a [shell profile](/agOS/reference/config-schema/#shell). Bash reads the lines of the config first and your file after them, so your file wins where both set the same thing.

Without Nix here, build the installer on another computer with `nix build .#remote-system`. Copy its folder, and name it in `AGOS_REMOTE_SYSTEM`.

`dev/vm test remote` tries all of this on virtual machines with a stock Ubuntu. It takes too long for a pull request, so somebody runs it by hand.

## Why it works like this

- **It starts once from the old boot menu, in memory.** The old Linux stays the default until the disk is erased, so a restart is the way back.
- **It is the same for all machines, and rules choose the files.** t3os was put on a machine this way in December 2026. There, an image was made for the disk of each machine and tried in a VM, which took hours, and an agent chose what to restore.
- **All downloads and the check of the config come while the old Linux still works.** The installer checks them again in memory. A slow line does not make the machine be away for longer, and most failures need no restart.
- **One link decides between the way back and the erase.** Only one side can make it, so a machine that restarts by itself never has a disk that is half erased.
- **The files go to the computer that runs the command, and small ones stay in memory too.** A power cut after the erase loses nothing, and GOAT is back without a connection.
- **The installer is the first thing on the new disk, with its own boot loader.** agOS gets the boot loader when all of it is there. So a power cut or a hang in the middle brings back a machine that answers SSH.
- **An agOS that somebody has reached is never replaced by itself.** It can have work that is in no copy. Only two starts in a row that nobody could reach bring the installer back, and then it names what is new and asks.
