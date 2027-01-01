# Idle

**Must:** the system itself takes next to nothing, so that the memory and the processor belong to the agents.

**Measured:** in a new VM that passed `agos-check`, 30 s after the last job of systemd ended. The median of 5 or more starts.

- `memory`: total - free - buffers - cache - reclaimable slab + shared memory, from `/proc/meminfo`, in MiB.
- `cpu`: the time that tasks, also those of the kernel, and interrupts took over the next 120 s, as a part of the time of all processors.
  The scheduler counts it to the nanosecond in `/proc/schedstat`. Not the busy time of `/proc/stat`, because that counts whole ticks and a
  service that wakes up in step with them looks many times bigger: a load of 0.25% was 1.3% there, and 0.03% between two ticks.

## Why these targets

- `memory` 100 MiB: a Debian server needs about 100 MB and Ubuntu Server 150 to 200 MB, says
  [DreamHost](https://www.dreamhost.com/blog/debian-12-vs-debian-13-vps/), without a method. An exploratory run of agOS had 164 MiB.
- `cpu` 0.1%: we found no source, so it is our choice: less than half of the 0.22% in an exploratory run. On 4 threads it is 4 ms of work
  each second.

## Limits of this number

It is a VM without real hardware. A real machine needs more drivers and services.

## Ideas

- List the services by memory and by processor time first.
- Start `nix-daemon` and others only when somebody connects.
- Measure stock Debian and NixOS in the same VM, to replace the weak source above.

## Tried

Nothing yet.
