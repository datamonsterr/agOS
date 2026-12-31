# agOS

A Linux distribution for a fleet of computers on which coding agents work alone. You describe your
machines in [Blood](https://github.com/anomalyco/blood). An agent changes one in seconds, and it goes
back by itself when the change is bad.

> [!WARNING]
> An early experiment for my own machines. Today it runs only in a virtual machine, and there is no
> installer. Agents get full control, so use a machine that has nothing else on it.

Version: 0.1.0 <!-- x-release-please-version -->

```text
Blood config ── check ──▶ your tools, services, home profile ─┐
                                                              ├─▶ new system ─▶ live ─▶ undo
core/ (our fork of NixOS) + packages from nixpkgs ─▶ base ────┘
```

The base and Blood are joined by Nix today. [SPEC.md](SPEC.md) says what works, what comes when, and why.

## Try it

You need Linux with KVM and [Nix](https://nixos.org/download/).

| Command | What it does |
|---|---|
| `dev/vm` | Starts a VM, or switches the running one to your code, and checks it |
| `dev/vm ssh` | Opens a shell in the VM |
| `dev/vm test` | Everything, in a new VM: also undo, a lockout and memory limits |
| `dev/check` | Every check that needs no VM |
| `dev/vm down` | Stops the VM |

No Nix here? `dev/remote HOST dev/vm` does the same on another computer that has Docker and KVM.

## Change a machine

1. Edit `config/machines.blood`.
2. Run `setup/generate.sh`. It lists everything that is wrong with the config.
3. Run `dev/vm`.

## Releases

Machines with `auto_update` look for a new release every 10 minutes. They keep it only if
`agos-check` passes, and go back if not. `sudo agos-update` does it now, and
`sudo systemctl stop agos-update.timer` stops it until the next restart.

[Specification](SPEC.md) · [Changelog](CHANGELOG.md) · MIT license. `core/` comes from
[NixOS](https://github.com/NixOS/nixpkgs), also MIT.
