---
title: Change the test machine
description: Test Blood validation and change the memory limit in the VM.
kind: tutorial
tags: [blood, config, machines]
sidebar: { order: 3 }
---

Start with `vm` in `config/machines.blood`. Leave its role, disk and state version alone. On Linux x86-64, install the pinned Blood toolchain into a new directory if needed:

```sh
tools=$(mktemp -d)
setup/blood.sh "$tools"
export PATH="$tools:$PATH"
```

## See validation refuse a change

Set `agent_memory_percent: 99` and run `setup/generate.sh`. The accepted range ends at 95. The script writes to a temporary file first, so a refusal leaves `generated/fleet.json` intact.

## Apply a valid limit

Set the value to `75`. From the repository root:

```sh
setup/generate.sh
git diff -- config/machines.blood generated/fleet.json
dev/vm
dev/vm ssh systemctl show user.slice -p MemoryMax
```

The guest reports a byte limit derived from its RAM. Restore the original percentage and repeat generation and switching to undo the exercise. See the [machine fields](/agOS/reference/config-schema/) before adding another entry.
