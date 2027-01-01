---
title: Apply a tool change and undo it
description: Find a cached package, check the fleet and switch tools on a running agOS machine.
kind: how-to
tags: [blood, compose, apply, undo, search, cli]
sidebar: { order: 1 }
---

Work in an agOS checkout on the guest. Keep `schema/` beside `config/`. The fleet needs an entry whose name matches the guest hostname.

## Find the package

Run `agos search hello`. Search works offline and matches package or program names without regard to case. Use the package name in the first column. The second column gives the main program when known.

Add `"hello"` to the list returned by `agent_tools()` in `config/machines.blood` if it is absent. This changes the package list of every machine that uses the function. Applying it here switches only this guest.

## Check and switch

From the checkout root, run each command after the previous one succeeds.

```sh
agos evaluate config
agos apply config
hello
```

Evaluation prints fleet JSON or reports errors without changing the system. Apply checks the selected machine against the base, suggests close matches for unknown packages and fetches missing store paths. It switches to the composed system and runs its checks. From inside the config directory both commands accept an omitted folder.

Packages, [services](/agOS/guides/services/), files in `/etc`, open ports and [home profiles](/agOS/reference/config-schema/#home-profiles) can change on the current base. For a change to memory limits or other base settings, follow the [VM tutorial](/agOS/start/first-machine/).

If a home file is in the way, apply lists the paths and leaves the running system alone. Move each file you want to keep to a safe place or remove its entry from the profile. Then run `agos apply config` again. Applying the live config also recreates missing links.

## Step back

If apply reported that the config was already live, skip undo. Otherwise, check that your switch is still the latest change before running `agos undo`. Each call steps back one system generation without rerunning the original checks. Use `agos-check` to inspect the result.

Undo restores the previous packages, services, files, ports and home profile. If a file blocks a link, undo leaves that file alone, reports the path and continues with the other links. Move the file aside and apply the config for the generation you want.

Undo leaves the source files alone. Remove your addition before applying the config again.

## When nobody can log in

After apply and undo, the change is on trial for five minutes. The machine looks every ten seconds whether somebody can log in over SSH. It asks the other machines of the config when `agent` can log in between them in both directions. Otherwise it tests itself with a login through its own firewall, its network card and its router. Internet and tailnet do not count.

If a login fails for 30 seconds because of the machine, or for 65 seconds because the network is silent, the machine returns to the last system that passed its trial. It starts the services that ran before and restores the network. If the machine still refuses a login, it restarts.

**When you replace the only SSH key, log in with the new one within 45 seconds.** Otherwise the machine cannot know that somebody has it, and undoes the change.

Two things that it cannot do for you:

- A change that breaks the access only after the five minutes is not undone.
- A router that is away for more than about 45 seconds during the trial undoes a good change. Apply it again.

Run `agos guard` to see what is on trial and why a change went back, and `agos guard accept` to end the trial. If the last change was an update, that release is skipped. To try it again, run `sudo rm /var/lib/agos/failed-release`.

The machine undoes its own changes to the network and to the `INPUT` chain. Rules in nftables or other chains only go away with a restart.
