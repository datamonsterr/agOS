# Boot to work

**Must:** after an update or a power cut, agents go on within seconds.

**Measured:** from the start of the kernel until `agos box run -- true` has worked. The time of the firmware is not in it.

## Why this target

- The first measurement was 9.7 s until all services were up: 0.6 s kernel, **3.9 s initrd** and 5.2 s services. The first box
  comes on top.
- A Debian 13 desktop of the owner needs 24.9 s (3.0 s kernel and 21.8 s services). It has other hardware, so it only shows the scale.
- We found no fair comparison between distributions, so run stock NixOS in the same VM.

## Ideas

- `systemd-analyze critical-chain` for the initrd first: it is the largest part that does no work for agents.
- Agents need SSH, the user session and Podman. All else can start later.
