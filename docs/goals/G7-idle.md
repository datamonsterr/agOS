# Idle

**Must:** the system itself takes next to nothing, so that the memory belongs to the agents.

**Measured:** after the start has settled: memory in use without file cache, and busy processor time.

## Why this target

- The first measurement was 164 MB and 0.22%.
- Debian 12 or 13 as a server needs about 100 MB and Ubuntu Server 150 to 200 MB, says
  [DreamHost](https://www.dreamhost.com/blog/debian-12-vs-debian-13-vps/). It names no method, so measure both here before
  you rely on it.

## Limits of this number

It is a VM without real hardware and without GOAT. A real machine needs a few more drivers and services.

## Ideas

- List the services by memory: journald, udevd, logind and oomd lead. The specification does not use systemd-oomd.
- Start `nix-daemon` and others only when somebody connects.
