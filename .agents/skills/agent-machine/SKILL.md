---
name: agent-machine
description: Principles for a machine that coding agents work on, taken from T3OS. Use when you change defaults, limits, permissions, tools or services in agOS, or when agents fail because of the machine.
---

# A machine for agents

From [T3OS](https://github.com/pingdotgg/t3os) (MIT) and its `docs/why.md`, read at version 0.0.9.
Its lesson: when an agent fails, the machine is the cause more often than the model.

## Principles

1. **The machine is the sandbox.** The border is around the machine, not around each command. So
   it holds only the keys that its agents need.
2. **Never wait for a person.** No password for `sudo`, no sleep, a restart after a crash.
3. **A missing tool is a silent failure.** Agents skip the step or use a worse tool, and may not say so.
4. **One agent must not stop the others.** Limit memory for each group of programs, and give each
   agent a box with its own screen (S8).
5. **The same command works everywhere.** Same shell, same tools, also over plain SSH.
6. **Tell the agent about the machine** in a short file, only what it cannot find out itself.
7. **Measure before you optimize.** T3OS removed disk compression, because small writes took three
   times as long.

## Traps that T3OS found

| Trap | So |
|---|---|
| A broken hardware watchdog restarted a laptop forever | It is a setting for each machine: `watchdog_secs` |
| The power-saving default halved a benchmark | Use the `performance` governor |
| Agents fill a `/tmp` that is in memory | Keep `/tmp` on disk |
| Development servers run out of file watchers | `max_user_watches` is 524288 |
| `import` in a shell took a screenshot and froze the screen for days | Start shells without `DISPLAY` |
| Hard links fail between mounts, also between two mounts of one disk, so package managers copy | One folder for projects and caches, and one mount of it in a box |
| Without a viewer, Xvnc draws one picture a second, and apps look frozen | Keep a viewer connected that never asks for a picture |
| A container that a service starts ends when the service restarts | Give each box a systemd unit of its own |
| The renewed login of one machine ends the copies on the others | Copy only keys that never change by themselves (S7) |
| Memory limits on `user.slice` miss Nix builds and containers of root | Limit `nix-daemon.service` and `machine.slice` too |
| Agents wait for an answer, or a sandbox stops their `sudo` | Set their mode for the whole machine, not for each user |
| Bash skips `BASH_ENV` when its input is a socket | Do not rely on shell startup files. Set the system `PATH` |
| `nohup` servers stop too early or never | Use a systemd service |

## Where agOS differs

- Undo, services and cleanup are unsolved in T3OS. They are the reason for agOS: S3, S5 and S6 in `SPEC.md`.
- T3OS gives each agent a screen on the machine. agOS puts the screen in a box, so that installed apps go too.
- Versions of agents are fixed: Claude Code in `nix/downloads.json`, and the others with nixpkgs. A weekly pull
  request moves them and not an hourly update, so all machines stay the same.
- The home network is not trusted. Only listed ports are open.
