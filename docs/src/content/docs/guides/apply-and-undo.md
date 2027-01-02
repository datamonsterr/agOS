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

Packages, [services](/agOS/guides/services/), files in `/etc`, open ports and [home profiles](/agOS/reference/config-schema/#home-profiles) can change on the current base. On an [installed machine](/agOS/guides/installed-machine/), the SSH keys and time zone can change too. For a change to memory limits or other base settings, follow the [VM tutorial](/agOS/start/first-machine/).

If a home file is in the way, apply lists the paths and leaves the running system alone. Move each file you want to keep to a safe place or remove its entry from the profile. Then run `agos apply config` again. Applying the live config also recreates missing links.

## Step back

If apply reported that the config was already live, skip undo. Otherwise, check that your switch is still the latest change before running `agos undo`. Each call steps back one system generation without rerunning the original checks. Use `agos-check` to inspect the result.

Undo restores the previous packages, services, files, ports and home profile. If a file blocks a link, undo leaves that file alone, reports the path and continues with the other links. Move the file aside and apply the config for the generation you want.

Undo leaves the source files alone. Remove your addition before applying the config again.

## When nobody can log in

After apply and undo, the change is on trial for five minutes. Every few seconds, the machine tests whether somebody can log in over SSH:

- It asks the other machines of the config to log in, when `agent` can log in between them in both directions.
- It logs in to itself, through each network card that is connected and its firewall rules. It needs its default route, and asks the router for an answer. Internet and tailnet do not count.
- A login from another machine shows that its key works, and that somebody could log in at that moment. It does not replace the tests.

If this fails for 30 seconds because of the machine, or for almost a minute because the network is silent, the machine returns to the last system that passed its trial. Going back brings the login back within 90 seconds, unless the switch back itself takes more than 20 seconds or a restart is needed: see below. It starts the services that ran before and restores the network. If it still refuses a login, it repairs the firewall and, if needed, restarts once. A switch that was cut off is finished or taken back in the same way.

**When you remove an SSH key and none of those that stay is proven by a login in the last 7 days, log in with one of them within 39 seconds after the change** (52 seconds from its start when the change takes more than 13 seconds; a second change during an ongoing key lockout keeps the earlier deadline and prints the time left). Apply names the keys before it switches. On a machine where an agent works alone and removes a key, prove a remaining key by logging in, through another machine of the config, or run `agos guard accept`.

The same login is necessary when another machine of the config loses its only key. Apply warns when you remove a key and other machines can log in here. After your login the change stays, and that machine cannot log in any more. Later changes that leave the keys alone do not ask again.

Run `agos guard` to see what is on trial and why a change went back. `agos guard accept` ends the trial. Use it after a change that closes SSH on one network card on purpose. If the last change was an update, that release is skipped. To try it again, run `sudo rm /var/lib/agos/failed-release`.

When the test itself does not work, apply changes nothing and says why. `agos guard skip` lets the next change go on without a trial.

What it cannot do for you:

- Each change starts the five minutes again. All changes since the last system that passed go back together, and `agos guard` names them.
- A change that breaks the access only after the five minutes is not undone.
- A router that is away for more than about 40 seconds during the trial undoes a good change. Apply it again. If it stays away for about six minutes, the machine also restarts once.
- A change to `ssh: false` is not undone because nobody can log in: that is what it asks for. Apply says so. Keep another way in to turn SSH on again, such as GOAT, or a screen and a keyboard.
- When nobody can log in before a change, that change has no trial, because it may be the repair. Apply says so. The machine cannot know that a private key is lost, so if you replace a lost key at the screen, log in with the new key within the time or run `agos guard accept`.
- After logging in with a new key, wait about 20 seconds before a restart (or run `agos guard accept`), so the guard can save the login on disk; otherwise the change goes back.
- A login with a key that stays counts for the whole trial, also for later changes in that trial.
- Restarting the machine yourself while nobody can log in starts the rollback clock again: going back then takes up to 90 seconds after that start.
- Undo also works when nobody can look after it, because the test does not work or the disk is full. It warns, and has no trial then.
- After an undo to a release without `agos guard`, nobody looks any more once the machine restarts. Undo says so.
- When a network card cannot be tested, a change that closes SSH only there stays. Apply names the card.
- The self-test connects from an address of the machine itself, so a firewall rule that matches only some source addresses is not seen: a change that blocks only your subnet stays, one that allows only your subnet goes back unless you run `agos guard accept` in time, and when such a rule is already in place, a change has no trial.
- After an install over SSH, nothing goes back until somebody has reached the machine. A change from before that moment is then tested less strictly: SSH must let the agent in through one of the network cards.
- 90 seconds is for going back. Two cases can take longer:
  - When going back and repairing does not help and a restart is needed: the restart starts after about 47 seconds normally, or up to 75 seconds when every step is slow (about 77 to 105 seconds in the model with a 30-second boot; about 6 minutes plus boot when only the network is silent). The start time of a real PC is not measured and adds to that.
  - When the switch back itself hangs or is slow, it is ended after 20 seconds and tried again with twice the time, until it works: up to 145 seconds with a second attempt, and more with a third.
- A home profile cannot bring `~/.ssh/authorized_keys`. SSH refuses a file that is a link into the Nix store. Put the keys into the config of the machine.
- Only addresses and routes that somebody set by hand are put back. DHCP is asked again.
- It repairs the `INPUT` chain only when SSH is still refused after going back, so rules of Docker or Tailscale are left alone when not needed; a rule that a program added itself can therefore stay, as after any undo, until a restart. Rules in nftables or other chains also go away only with a restart.
- Apply refuses a change when the disk has less than 16 MB left, because going back needs them.
