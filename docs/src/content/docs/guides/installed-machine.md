---
title: Use an installed machine
description: Find a new machine, sign in to its services and change its tools.
kind: how-to
tags: [installer, ssh, services, blood]
sidebar: { order: 5 }
---

The local consoles log in as `agent` on boot, and again after `exit`. Anyone with the keyboard can become root. Use this on a machine you control physically. There is no password. Run `agos hello` to see the addresses and the sign-ins to check.

## Connect

With SSH selected, use `ssh agent@ADDRESS` with the private half of a key you listed. Without SSH, no SSH server runs.

If there is no address, connect Ethernet or use `iwctl` to join Wi-Fi. With Tailscale selected, the machine deletes the installer key after sign-in or an explicit rejection. If it cannot reach Tailscale, it keeps the key and retries. With a rejected or missing key, open the link on the console. To request a new one, run `tailscale up --operator=agent`.

## Know who can reach it

From your own network and the internet, the firewall lets in TCP 22 with SSH selected and the ports in your config. Use [`ports` or `open_ports`](/agOS/reference/config-schema/#ports) for host services and published container ports.

**Inside your tailnet, this firewall does not count.** Tailscale puts its own rule before it, which lets in all that comes from the tailnet. Two things protect the machine there:

- The [access rules of your tailnet](https://tailscale.com/kb/1018/acls). The default lets each of your devices reach every port of the others. Limit them if other people or devices share your tailnet.
- What the programs listen on. A program that you or an agent starts on `0.0.0.0` is open to all of the tailnet. Run `ss -ltn` to see every address.

| Service | Listens on |
| --- | --- |
| T3 Code | `127.0.0.1:3773` only |
| Orca | `127.0.0.1:6768` only |
| GOAT 2 | `127.0.0.1`. Also port 47021 of the Tailscale address when its setting `directMode` is `tailnet` or `lan` |

A new GOAT 2 of this version has `directMode` off. Changing it in GOAT opens the port on the Tailscale address. Then every device that your tailnet rules let in reaches that port. `goat2 settings set directMode off` closes it, and GOAT uses its relays.

## Start work

The machine downloads the selected servers from their publishers on first start, 440 MB for all three. It starts only the files that this version of agOS was tested with. `agos hello` and `agos-check` show how each one is. The console shows it once, when it logs in, so run `agos hello` again to see how they are now:

| State | Meaning |
| --- | --- |
| `waiting for the network` | Normal in the first seconds. After two minutes it becomes `failed` |
| `downloading, 43 of 198 MB` | A download goes on where it stopped, also after a restart |
| `failed: REASON` | It tries again after 20 seconds. `agos-check` fails until it works |
| `starting` | The program runs and does not answer yet |
| `running` | It answers |

For more, run `systemctl status goat2 t3code orca`.

| Service | What to use |
| --- | --- |
| GOAT 2 | `goat2-host status` on the machine. Add the machine over SSH in GOAT |
| T3 Code | Forward port 3773 with `ssh -L 3773:127.0.0.1:3773 agent@ADDRESS`, then open `http://127.0.0.1:3773`. It asks for a one-time code: run `t3 pair` on the machine. The code works for 5 minutes |
| Orca | Forward port 6768 the same way. Use `orca-ide pair` on the machine to pair a client |

The servers run as `agent` and use that user's credentials. Sign in to the coding tools on this machine. Pairing links are private.

## Change the machine

Edit `~/agos/config/machines.blood`. Run `agos apply ~/agos/config`. The first run with no edits should say that the config is live already. See the [machine fields](/agOS/reference/config-schema/) and [how to undo a change](/agOS/guides/apply-and-undo/).

Add a new public key and test another login before taking out an old key. If you turn `ssh` off, use the console to turn it back on. Keep the machine name, boot method and state version from the installation.

`agos-update` installs the [newest release](/agOS/guides/releases-and-updates/) and keeps the config that is live. New machines have `auto_update: true` enabled by default; set `auto_update: false` in `~/agos/config/machines.blood` and run `agos apply` if you want to update manually.
