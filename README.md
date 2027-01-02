# agOS

A Linux distribution for a fleet of computers on which coding agents work alone. You describe your
machines in [Blood](https://github.com/anomalyco/blood). An agent changes one in seconds, and it goes
back by itself when the change is bad.

> [!WARNING]
> An early experiment for my own machines. The installer erases a whole disk, and it was tested in
> virtual machines only. Agents get full control, so use a machine that has nothing else on it.

Version: 0.3.0 <!-- x-release-please-version -->

```text
Blood config ── check ──▶ your tools, services, files, ports ─┐
                                                              ├─▶ new system ─▶ live ─▶ undo
core/ (our fork of NixOS) + packages from nixpkgs ─▶ base ────┘
```

Tools, services, timers, files and open ports are live in seconds today. The rest of a config is still
part of the base. [SPEC.md](SPEC.md) says what works, and [the milestones](docs/milestones.md) what comes when.

## Try it

You need Linux with KVM and [Nix](https://nixos.org/download/). `nix develop` has every
other tool but `gh` and npm.

| Command | What it does |
|---|---|
| `dev/vm` | Starts a VM, or switches the running one to your code, and checks it |
| `dev/vm ssh` | Opens a shell in the VM |
| `dev/vm test` | Everything, in a new VM: also undo, a lockout and memory limits |
| `dev/check` | Every check that needs no VM |
| `dev/vm down` | Stops the VM |

No Nix here? `dev/remote HOST dev/vm` does the same on another computer that has Docker and KVM.

## Install it on a computer

`dev/stick` makes an image for a USB stick, and `dev/stick write DEVICE` writes it. Start a computer from
the stick and answer six short pages. After that, the same stick installs your next computers by itself.
[How to install](https://datamonsterr.github.io/agOS/start/install/).

`installer/remote USER@HOST` does it without a stick, on a computer that runs another Linux and answers SSH.
Its name, home folder and sign-ins stay. [How to install over SSH](https://datamonsterr.github.io/agOS/start/install-over-ssh/).

## Change a machine

1. Edit `config/machines.blood`.
2. Run `setup/generate.sh`. It lists every wrong setting. Step 3 finds an unknown package.
3. Run `dev/vm`.

On the machine itself, `agos apply FOLDER` makes the config in a folder live and checks it, and `agos undo`
goes back one step. A change of the tools takes 2 seconds and needs no Nix evaluation. `agos search WORD`
finds a package, also by the name of its program.

## Releases

Machines with `auto_update` look for a new release every 10 minutes. They keep it only if
`agos-check` passes, and go back if not. `sudo agos-update` does it now, and
`sudo systemctl stop agos-update.timer` stops it until the next restart.

[Documentation](https://datamonsterr.github.io/agOS/) · [Specification](SPEC.md) · [Changelog](CHANGELOG.md) · MIT license. `core/` comes from
[NixOS](https://github.com/NixOS/nixpkgs), also MIT.
