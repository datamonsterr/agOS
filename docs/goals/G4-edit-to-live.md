# Edit to live

**Must:** a changed config is checked and live in a second, so an agent changes the machine instead of working around it.

**Measured:** `edit`: p95 from the saved file until the new system passed `agos-check`, over 20 edits.
Each edit writes the list of tools in a new order with `hello` in it, and `hello` must run afterwards.

## Why this target

- S3.1 asks for 2 s. An exploratory run already had 1.46 s, so this goal goes further.
- 1 s is about the limit at which a person's flow of thought is not interrupted
  ([Nielsen Norman Group](https://www.nngroup.com/articles/website-response-times/)).
- For scale: NixOS needed 10.2 s for the same edit on the reference computer, without the check. A NixOS user
  [shows a log](https://discourse.nixos.org/t/nixos-rebuild-switch-takes-10-seconds/46462) in which `nixos-rebuild switch` takes 11.8 s.

## Limits of this number

It covers only the list of tools. S3.1 also names services, containers, ports and settings, and a `fix-eval/` pull
request should add them here, starting with those that a config can have already.

## Ideas

- `agos-check` runs its tests at the same time already: find the slowest one.
- Do not restart what did not change.

## Tried

Nothing yet.
