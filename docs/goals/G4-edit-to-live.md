# Edit to live

**Must:** a changed config is checked and live in a second, so an agent changes the machine instead of working around it.

**Measured:** `dev/vm metric`: from the saved file until the new system passed `agos-check`, over 20 edits.

## Why this target

- It is the main number of the specification: S3.1 asks for 2 s. The first measurement was already 1.46 s, so this goal asks
  for half of the 2 s. The same step took 10.2 s with NixOS on the reference box, unchecked.
- A NixOS user [shows a log](https://discourse.nixos.org/t/nixos-rebuild-switch-takes-10-seconds/46462) in which `nixos-rebuild switch` takes 11.8 s.

## Limits of this number

It changes the list of tools. A service, a port and a container must reach the same time, once Blood makes them (S2.5).

## Ideas

- `agos-check` runs its tests at the same time already: find the slowest one.
- Do not restart what did not change.
