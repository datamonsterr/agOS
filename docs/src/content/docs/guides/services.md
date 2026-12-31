---
title: Run a service
description: Add a service, a timer, a file in /etc or an open port, and share it as a Blood function.
kind: how-to
tags: [blood, services, timers, ports, config]
sidebar: { order: 2 }
---

Add the lists to a machine in `config/machines.blood`, then run `agos apply config`.

```text
services: [
    Service { name: "sync", run: "git -C ~/dev/app pull", when: .At { calendar: "*:0/15" } },
    Service {
        name: "docs"
        run: "python3 -m http.server 8080 --directory ~/dev/app/docs"
        packages: ["python3"]
        open_ports: [8080]
    },
]
files: [File { path: "/etc/app/app.conf", text: "level = info\n" }]
```

The new system stays only when each service runs: it listens on its ports, or it did not end for half a second. If not, the machine goes back and shows the last lines of the service. A service that ends later starts again by itself.

```sh
systemctl status docs
journalctl -u docs -f
```

## Share it as a function

A ready-made service is a function that returns a `Service`, or a list of them, with its packages, files and ports. `web_page` in `schema/ready.blood` is one:

```text
services: [web_page(80, "This is the build machine")]
```

On an [installed machine](/agOS/guides/installed-machine/), `tailscale()`, `goat2()`, `t3code()` and `orca()` start the services offered by the installer. Add `"tailscale"` to the machine’s `packages` as well to use its CLI. The other three install their programs in `~/.local/bin` and use the agent’s tools.

Put your own functions next to your machines, in `config/`. They have types, so a wrong value fails before anything changes. Test them in that folder with `blood test . --engine vm`, which needs no C compiler.
