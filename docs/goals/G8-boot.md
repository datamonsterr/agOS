# Boot to work

**Must:** after an update or a power cut, agents go on within seconds.

**Measured:** `ready`: from the start of the kernel until a login over SSH from outside has run a command in a usable box (the one of
[Box ready](/agOS/goals/g5-box-ready/)). The worst of 5 or more starts. The time of the firmware is not in it.

## Why this target

- 6 s is a sum. An exploratory run had 9.7 s until all services were up, and did not include the login or the box:

  | Part | Then | Budget |
  |---|---|---|
  | Kernel | 0.6 s | 0.6 s |
  | Initrd | 3.9 s | 1.0 s |
  | Services, until SSH answers | 5.2 s for all services | 2.8 s |
  | Login | not measured | 0.2 s |
  | First box | 1.4 s | 1.4 s |

- The budget is a plan and not a proof. The initrd does no work for agents, so it is the first to shrink.
- We found no fair comparison between distributions.

## Limits of this number

A VM finds its disk faster than a real computer. S5.4 (a safe start) and S10.2 (the first start of a new machine) are separate criteria of the specification.

## Ideas

- `systemd-analyze critical-chain`, for the initrd first.
- Agents need SSH, the user session and Podman. All else can start later.
- Stock NixOS in the same VM, as a comparison.

## Tried

Nothing yet.
