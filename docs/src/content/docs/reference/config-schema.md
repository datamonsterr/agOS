---
title: Machine schema
description: Find Blood machine fields, allowed values and validation limits.
kind: reference
tags: [blood, config, schema, services, validation]
sidebar: { order: 2 }
---

`schema/machine.blood` defines `Machine`. `schema/validate.blood` collects problems across the fleet before generation.

| Field | Accepted value or meaning |
| --- | --- |
| `name` | Unique, 1–63 lowercase ASCII letters, digits or hyphens. No leading or trailing hyphen |
| `role` | `.Agent` requires a key when SSH is on. `.Test` permits an empty list |
| `boot` | `.Bios { disk: "/dev/vda" }` in the VM, or `.Uefi` |
| `state_version` | NixOS release at first installation. Keep it fixed |
| `timezone` | A name from `/etc/zoneinfo`, such as `Asia/Ho_Chi_Minh`. Defaults to `UTC` |
| `ssh` | Open TCP port 22 for keys. Defaults to true. When off, no SSH server runs |
| `ssh_keys` | Public key strings. The shape check requires an `ssh-`, `ecdsa-` or `sk-` prefix, a space followed by `AAAA` and at least 80 bytes. See [remote builds](#remote-builds) for the one allowed command prefix |
| `open_ports` | TCP ports open to every network. Use `ssh` for port 22. See [Ports](#ports) |
| `packages` | Names from `agos search WORD` or full [Nix output paths](#nix-settings-and-caches) |
| `services` | List of `Service`, see below. Empty when left out |
| `files` | List of files in `/etc`, with optional `mode`, `owner` and `group`. Empty when left out |
| `watchdog_secs` | 0 disables the watchdog. Otherwise at least 10 |
| `auto_update` | Boolean controlling the update timer |
| `agent_memory_percent` | Integer from 10 through 95 inclusive |
| `home` | A `Home` from `schema/home.blood` with Git, SSH and coding agent defaults for the machine and files, settings, folders and shell preferences for `agent`. Defaults to `empty_home()` |
| `parts` | List of `Part` values from `schema/part.blood`. Defaults to `[]` |
| `swap` | List of `Swap` entries (`.File`, `.Disk`, `.Memory`) from `schema/mount.blood`. Each kind appears at most once. Defaults to `[]` |

## Parts

Use a `Part` to share a group of settings across machines. Its `packages`, `services`, `files` and `open_ports` follow the same rules as the machine's lists. It also has [`ports`](#ports), [`mounts`](#mounts-and-swap), [`certificates` and `hosts`](#certificates-host-names-and-fonts). Each defaults to `[]`.

```blood
namespace fleet

pub fn status_page(port: u64) -> Part {
    Part { packages: ["curl"], services: [web_page(port, "Ready")] }
}
```

Set `parts: [status_page(8080)]` on a machine. The machine's own settings come first, followed by the parts in order. Each package is kept once. Service names, file paths and port rules must be unique across all parts and the machine, including the files and ports of services. A conflict names both places, such as `machine` and `parts[0]`. Changes to parts go live with `agos apply`.

## Time zone and language

Set `timezone` on the machine to a name from `/etc/zoneinfo`, and set `LANG` or `LC_*` in `home.shell.env`. Both apply live without rebuilding the base.

```blood
// On the machine: timezone: "Europe/Berlin"
let h = empty_home()
h.shell.env = [EnvVar { name: "LANG", value: "vi_VN.UTF-8" }]
```

`timezone` defaults to `UTC`. Any other zone links `/etc/localtime` directly to `/etc/zoneinfo/ZONE`. Changing `timezone` updates `/etc/localtime` immediately, while running programs that cache the zone keep the old one until restarted. An explicit `TZ` variable overrides `/etc/localtime`.

The base includes `en_US.UTF-8`, `C`, `C.UTF-8` and `POSIX`. When `LANG`, `LC_ALL`, or a standard `LC_*` locale category names another locale, `agos apply` adds `glibcLocales` and sets `LOCALE_ARCHIVE` unless you set `LOCALE_ARCHIVE` yourself. A box receives only the variable; without the locale archive inside the box, programs fall back to `C`.

## Certificates, host names and fonts

A new box reads the machine's certificates, Chromium policies, host names, fonts, time zone and shell variables when it starts. The machine's files are read-only in the box. After `agos apply` or `agos undo`, running boxes keep their old settings.

Give `certificates` one public PEM `CERTIFICATE` block per string. Keep private keys out of the config. With `certificates: [company_pem]`, agOS adds the certificate to the system bundle and to the trusted authorities of Chromium, Chrome and the Chrome that Playwright downloads. It points `NODE_EXTRA_CA_CERTS`, `SSL_CERT_FILE` and `REQUESTS_CA_BUNDLE` at the bundle unless you set them in `home.shell.env`. Java and Firefox have their own trust stores. Playwright's `chrome-headless-shell` reads no policy. Use `channel: "chromium"` there, or `ignoreHTTPSErrors`.

Each `hosts` line adds an IPv4 or IPv6 address and one or more names to `/etc/hosts`. Leave `localhost`, the machine's name and other names of the base alone.

Add font packages like other packages. For a default family, use a file number from 50 to 52 and a font of the same kind. This part chooses Liberation Sans for sans-serif text.

```blood
Part {
    hosts: ["203.0.113.15 shop.test"]
    packages: ["liberation_ttf"]
    files: [File {
        path: "/etc/fonts/conf.d/50-agos-sans.conf"
        text: "<fontconfig><alias><family>sans-serif</family><prefer><family>Liberation Sans</family></prefer></alias></fontconfig>\n"
    }]
}
```

## Backups

Mount a separate disk at `/mnt/backups` and add this part for a daily encrypted copy.

```blood
parts: [backup("data", ["/var/lib/app"], "/mnt/backups")]
```

Give root a [service key](#service-keys) at `/run/agos/keys/backup-data` with one line, `RESTIC_PASSWORD=your password`. Everything after `=` is literal. Keep the password somewhere safe off the machine. Supply it again after boot.

For another machine, set `to` to `sftp:agent@backup.example:/backups`, set `host_key` to its verified `known_hosts` line and put the private SSH key in `/run/agos/keys/backup-data-ssh`. For `s3:`, add `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` lines to the password file. Tests check S3 only as generated text.

If machines share a new repository, let the first machine finish one copy before adding the others. If the first copy may exceed the 12-hour limit per run, use a separate repository so another job cannot remove the data already copied. If initial setup was interrupted, empty the repository folder only after confirming that it has never held a copy.

Use `at` for the schedule, `before` for a database dump and `on_fail` for a [failure hook](#failures-and-overrides). By default `keep` retains 7 daily, 5 weekly and 12 monthly copies for this host and backup name. To run now and restore one file into a new folder, use

```sh
sudo systemctl start backup-data.service
out=$(mktemp -d)
sudo /etc/backup/data restore latest --include /var/lib/app/notes.txt --target "$out"
```

Check the restored file count because restic can report success with zero files when the path is absent. The file is at `$out/var/lib/app/notes.txt`. For a shared repository or after an incomplete copy, run `sudo /etc/backup/data snapshots` and replace `latest` with the snapshot ID you want.

## Databases

Add `postgres_18(databases)` and `redis(name, port)` to `parts` (from `schema/ready.blood`). Both run as `agent` on `127.0.0.1` only, keep their firewall ports closed, and put `psql` and `redis-cli` on `PATH`.

```blood
parts: [postgres_18(["alpha", "my-app", "order"]), redis("cache", 6380)]
```

`postgres_18` runs one server on port `5432` (data in `/var/lib/postgres-18/data`, builtin `C.UTF-8` locale, socket in `/run/postgresql` mode `0700` owned by `agent`) and a `postgres-18-setup` unit that creates each missing user (`CREATEDB`) and database. Passwords live in `/var/lib/postgres-18/passwords/NAME` and connection URLs for application libraries in `/var/lib/postgres-18/urls/NAME` (mode `0600`, owned by `agent`). From the shell, connect over the Unix socket with no password (`psql -d alpha`, and `SET ROLE alpha` when creating tables for `alpha`). Names use 1–63 of `a-z`, `0-9`, `_` and `-`, cannot start with `-`, and exclude `postgres`, `template0`, `template1`, `agent`, `public`, `none` and `pg_*`. Adding a name runs only `postgres-18-setup` without restarting PostgreSQL; an empty list keeps the server running without creating new databases.

`redis(name, port)` runs an isolated `redis-NAME` service with `appendonly yes` (Redis's default `appendfsync everysec`, so up to a second of writes can be lost on a sudden kill unless a client uses `WAITAOF`) and `save ""` in `/var/lib/redis-NAME`, with a password file at `/var/lib/redis-NAME/password` and a connection URL for application libraries at `/var/lib/redis-NAME/url`. From the shell, pass the password via `REDISCLI_AUTH` (`REDISCLI_AUTH=$(cat /var/lib/redis-cache/password) redis-cli -h 127.0.0.1 -p 6380`) or stdin, never `-u` or `-a`. `port` defaults to `6379` and must be `1024`–`65535`; two services cannot share a single TCP port (firewall port ranges are not checked for overlap).

Data, passwords and URLs stay on disk after removing a database or running `agos undo`, and come back when the service returns. A PostgreSQL minor-version update restarts the server once and drops open connections, so clients must reconnect. Boxes have their own network namespace and do not see `/var/lib`, so they cannot reach host databases directly. To tune memory, run `ALTER SYSTEM SET shared_buffers` in PostgreSQL or `CONFIG SET maxmemory` in Redis (lost on restart). For MySQL, MongoDB or InfluxDB, see [Containers](#containers).

## Containers

Add `container(name, image, ports, folders, env, command, keys)` to `parts`. Only `name` and `image` are required. Include the registry in `NAME@sha256:…` or use the full ID of an image in `/var/lib/agos/containers`. With a tag alone, `agos apply` stops and suggests the current digest.

After installation, run `agos apply` to fetch the images. Each apply downloads missing images before the switch, even when the config is unchanged. `agos undo` uses the previous image offline.

Use `docker.io/library/mysql:8.4`, `docker.io/library/mongo:8` and `docker.io/library/influxdb:2` to get the digests, then pass the pinned images to `databases`. Create the host folders with write access for the user in each image. An undo keeps their data, including any database upgrades.

```blood
namespace fleet

pub fn databases(mysql: str, mongo: str, influx2: str) -> Vec<Part> {
    [
        container("mysql", mysql, [], ["/srv/mysql:/var/lib/mysql"],
            [EnvVar { name: "MYSQL_ROOT_PASSWORD_FILE", value: "/run/secrets/mysql-root" }],
            "", ["mysql-root"]),
        container("mongo", mongo, [], ["/srv/mongo:/data/db"], [], "mongod --bind_ip 127.0.0.1"),
        container("influx", influx2, [], ["/srv/influx:/var/lib/influxdb2", "/srv/influx-config:/etc/influxdb2"]),
    ]
}
```

Map each image `VOLUME` you want to keep in `folders`. An unmapped volume starts empty on each restart. Append `:ro` for a read-only mount.

The image reads [service keys](#service-keys) under `/run/secrets`. Keep secrets out of `env` and `command`. Quotes group command arguments. The host shell does no expansion.

Podman runs as root on the host network. The image can reach localhost. Two programs cannot share a fixed port. For a non-root program choose a port above 1023. The firewall blocks incoming traffic unless a [port rule](#ports) opens it.

If a database takes more than 10 seconds to start, apply with `ports` empty first, then open the port once the database is listening.

Use `sudo podman --root /var/lib/agos/containers ps` to see these services. `docker ps` shows the agent's containers.

Upgrades keep old images for undo. Once no saved generation needs an image, remove it with `sudo podman --root /var/lib/agos/containers rmi NAME@sha256:…`.

## Ports

Use `open_ports: [8090]` for TCP from everywhere. On a `Part` or `Service`, use `ports` for UDP, ranges or a source restriction. The same firewall rules apply to ports published by Podman. Use the port on the host. Closing it leaves existing connections open.

```blood
Part { ports: [
    Port { number: 8092, from: "192.0.2.2" },
    Port { number: 8093, from: "2001:db8:2::/64" },
    Port { number: 8094, from: "p1" },
    Port { number: 8105, to: 8107, udp: true },
] }
```

- `from` accepts an address, a network in CIDR notation or an incoming interface. Use an IP address for a host because agOS treats `example.com` as an interface name. An address or network opens only its IP family. An interface or an empty source covers both. For all TCP ports on one interface use `Port { number: 1, to: 65535, from: "tailscale0" }`. Add a second rule with `udp: true` for UDP. Check your [tailnet access rules](/agOS/guides/installed-machine/) too.
- Port numbers run from 1 to 65535. Both ends of a range count. Use `ssh` for TCP 22. A range may include 22, and UDP 22 is allowed.
- Rules add up. Ranges can overlap. A repeated port or range with the same protocol and source text is an error, even across `open_ports` and `ports`. Setting `to` equal to `number` gives a single port.

### Forward a port

Add these entries to `services` to forward TCP 8120 and UDP 8123. Replace the destination addresses with those of your container, VM or other machine. The destination sees the address of the forwarding machine.

```blood
Service {
    name: "fwd-addr", run: "",
    when: .OnConnect { to: "192.0.2.2:8097" },
    ports: [Port { number: 8120 }]
},
Service {
    name: "fwd-udp", packages: ["socat"],
    run: "exec socat -T 5 UDP4-LISTEN:8123,reuseaddr,fork UDP4:192.0.2.2:8099",
    ports: [Port { number: 8123, udp: true }]
}
```

The TCP forwarder accepts up to 256 simultaneous connections and can lose replies if a client closes its sending side before reading the response.
The UDP example keeps a separate source port for each client until that client has been idle for five seconds.

### Block access to a network

Set `more: "[Service]\nIPAddressDeny=192.0.2.0/24\n"` on a service to block that network. Use `IPAddressDeny=any` to block all IP traffic, including localhost. For a person with a fixed numeric user ID, apply the setting to their slice. This example affects the agent (UID 1000), including sessions already open.

```blood
Service { name: "user-1000.slice", run: "", more: "[Slice]\nIPAddressDeny=any\n" }
```

## Nix settings and caches

Add lines of `nix.conf` to a part. For example, limit local builds to two at once.

```blood
Part { nix: "max-jobs = 2\n" }
```

Use `extra-substituters` for the cache URL and `extra-trusted-public-keys` for its public key (`NAME:` followed by 44 base64 characters). Keep the base entries and use a distinct key name. Leave credentials out. Every cache except `https://cache.nixos.org/` requires a priority above 40, such as `?priority=50`, so Nix asks the official cache first. No other URL option is allowed. A trusted key can sign **any** path, including one the official cache serves.

Machine and service `packages` also accept a whole `/nix/store/HASH-NAME` output path. agOS downloads missing outputs and never builds a derivation from a path. A valid path already on the machine needs no signature.

`agos apply` checks the proposed settings before downloading, then writes `/etc/nix/agos.conf` and restarts the active daemon. Running builds continue. Use `agos undo` to restore the previous settings. You can change build capacity and platforms, caches, builders, time and connection limits, free space thresholds, `keep-outputs`, `keep-derivations` and `log-lines`. The checks catch mistakes. A config can still run code as root.

### arm64 and AppImages

Run arm64 Linux programs directly, in a container or in a box. Nix accepts `system = "aarch64-linux"` even when you set `extra-platforms`. Emulation covers only arm64.
Agent sessions and user services extract and run AppImages without FUSE. Run an AppImage that needs a desktop [in a box](/agOS/guides/boxes/#install-an-app).

### Remote builds

1. On the build machine, add the requesting machine's `/etc/ssh/ssh_host_ed25519_key.pub` to `ssh_keys`. Prefix the line with `restrict,command="/run/current-system/sw/bin/nix-daemon --stdio" ` including the space. Never authorize the bare key.
2. On the requesting machine, add one `build_on([Builder { host: "b1", host_key: key }])` to `parts`. Set `key` to the build machine's verified public host key line from that same path. Use a hostname or IPv4 address. The optional `jobs` defaults to 1. List all builders in that one call.

Share a builder only among machines that trust one another. The restricted login permits only Nix, but a trusted Nix user effectively has root access. Other users there can read build inputs, and your machine accepts the results without a signature.

## Home profiles

Share a profile by returning a `Home` from a function in `config/`. Set `home: my_home()` on each machine that shares the defaults. Use `home: box_home()` on the one that needs its own email address.

```blood
namespace fleet

pub fn my_home() -> Home {
    let h = empty_home()
    h.git.name = "Agent"
    h
}

pub fn box_home() -> Home {
    let h = my_home()
    h.git.email = "box@example.com"
    h
}
```

### Files

`home.files` takes `HomeFile { path, text, run }` entries. Set `run` to make a file executable. Everybody can read the store, so keep secrets out of the profile, including Git settings.

Give every file, settings file and folder its own path below the home folder. A path cannot contain empty, `.` or `..` parts or control characters. No entry can contain another. Leave `.gitconfig`, `.config/git/config`, `.local/state/agos/home`, `.local/state/agos/settings` and `.local/state/agos/steps` free for Git and agOS, including their parents and descendants. A nonempty `git.ignore` list also reserves `.config/git/ignore`.

Each `HomeFile` in the home of `agent` links to a read-only file. Its text changes with the system. If a program replaces the link with a file, the next `agos apply` refuses the whole change. [Move the file aside or change the profile](/agOS/guides/apply-and-undo/#check-and-switch) before trying again.

### Settings

Use `home.settings` to write a program's settings from a `std.json.Value`. The outer value must be an object. Each key can occur once per object.

```blood
namespace fleet

pub fn editor_home() -> Home {
    let h = empty_home()
    let font = std.json.object()
    font.push("family", .Str { value: "Monospace" })
    let preferences = std.json.object()
    preferences.push("theme", .Str { value: "dark" })
    preferences.push("font", std.json.ObjectBuilder.finish(move font))
    h.settings = [
        Settings {
            path: ".config/editor/preferences.json"
            format: .Json
            keep: true
            value: std.json.ObjectBuilder.finish(move preferences)
        },
    ]
    h
}
```

With `keep: false` the whole file is a read-only link. Choose a format the program reads.

| Format | What it writes |
| --- | --- |
| `.Json` | JSON with keys in the order given |
| `.Yaml` | The JSON form of YAML |
| `.Toml` | Values before nested tables in each table. Omit nulls |
| `.Ini` | One section per top-level key. Values inside a section are text, numbers or booleans |
| `.Lines { between: "=" }` | One `key=value` per line. A list repeats the key. Use `" "` for a space instead |

INI and lines need nonempty keys and single-line text without leading or trailing spaces. INI keys cannot contain `=` or `:` or start with `#`, `;` or `[`. A line key cannot contain the separator.

Use `keep: true` with `.Json` when the program writes the file too. Objects merge recursively. The example sets `theme` and `font.family` and leaves a program's `font.size` alone. Lists and other values are replaced in full. agOS can change spaces and line breaks even when the values are the same. It preserves file permissions and creates new files with mode `0600`. Leave `PATH.agos-new` free next to the file.

Use plain JSON. Comments and trailing commas are unsupported. On first use, an invalid or unwritable file, a personal link or a directory in the way stops the switch. If a file already in the profile breaks, agOS reports it and continues.

Close the program before applying changes. A save between agOS's last check and the file replacement can be lost. A program that saves an older copy afterward can overwrite the profile's keys. The next boot, switch or `agos apply` sets them again.

You can switch an agOS link to `keep: true` with a single `agos apply`. To go back to a link, first apply a profile without that path. Move any remaining personal files aside, then add the link and apply again.

Removing a key or undoing the change restores the previous value, or removes the key if it was absent. A value the program has since changed stays as it is. agOS saves the values it needs for undo in `~/.local/state/agos/settings` (mode `0600`). A release from before this feature leaves both the merged file and that list untouched on rollback. The next release that understands the list uses it to restore or reapply the keys.

If a file still triggers warnings after it leaves the profile, fix it and run `agos apply` to restore its old values. Deleting `~/.local/state/agos/settings` stops these retries and permanently discards the saved values for **all** merged files.

### Folders and binary files

In a profile, set `h.folders = [Folder { path: ".config/editor/themes/night", from: "themes/night" }]` to link `~/.config/editor/themes/night` to a snapshot of `themes/night` in the config folder. Declare one `Folder` per theme or skill so an agent can add another beside it.

`from` names a file or directory below the config folder. Spaces and accented letters are allowed. Relative links must resolve inside the copied directory. Bytes, executable bits and empty directories survive. Run `agos apply` after editing the source. Updates and undo can reuse a generation's snapshot even after the source disappears.

Everybody can read the snapshot in the store, so keep credentials out of it. agOS checks text for private key markers and tokens. A NUL byte in the first 8,000 bytes marks a file as binary. In binary files, agOS rejects a PEM private key header followed by two consecutive lines of at least 60 Base64 characters each. It skips the token check.

### Shell

Set `home: shell_home()` on the machine. Add `direnv` and `nix-direnv` to its `packages` for this example. Each list in `Shell` defaults to `[]`.

```blood
namespace fleet

pub fn shell_home() -> Home {
    let h = empty_home()
    h.shell = Shell {
        aliases: [Alias { name: "cdw", command: "cd \"$$WORK\"" }]
        commands: [Script { name: "work-root", text: "#!/bin/sh\necho \"$$WORK\"\n" }]
        start: [StartLines { shell: .Bash, text: "shopt -s histappend" }]
        env: [EnvVar { name: "WORK", value: "~/dev" }]
        path: ["~/bin"]
        projects: ["~/dev"]
    }
    h
}
```

Use `commands` for a function other programs can call. After apply or undo, even a running agent can find the scripts in `tools/bin`. Use `aliases` or `start` to change the interactive shell itself. Bash, Zsh and Fish read them before your startup files. agOS creates an empty `~/.bashrc` if missing so Claude Code can discover aliases. It leaves an existing file alone. Each start text must parse on its own. Add the matching package for `.Zsh` or `.Fish`.

Alias and command names use ASCII letters, digits, `_`, `.`, `+` and `-`. Never start with `.` or `-`. Command names `agos` and `agos-*` are reserved. Within each list, use each name once.

`env` sets literal values everywhere: login shells, SSH commands, `sudo` (kept from the caller), machine services, user services and new boxes. Everyone on the machine can read these values, so keep secrets out of `env`. Control characters other than tab and newline are refused. A leading `~/` becomes `/home/agent/`. For user services, personal `~/.config/environment.d/*.conf` files override `home.shell.env`, and a service's own `env` overrides both. Use letters, digits and underscores for names, starting with an ASCII letter or underscore. Leave `PATH`, `HOME`, `USER`, `LOGNAME`, `SHELL`, `BASH_ENV`, `ENV`, `IFS`, `LD_*`, `__*`, `AGOS_*`, `NIX_CONFIG`, `NIX_CONF_DIR`, `NIX_USER_CONF_FILES`, `XDG_RUNTIME_DIR`, `DBUS_SESSION_BUS_ADDRESS`, and systemd-owned service variables (`REMOTE_ADDR`, `LISTEN_PID`, `NOTIFY_SOCKET`, and similar names stripped by systemd) to the system. `path` prepends folders in order for shells, user services and boxes only (not `sudo` or machine services). Start each with `/` or `~/` and omit colons.

| After apply or undo | When variables and the search path change |
| --- | --- |
| Login or SSH command | Next session or command |
| `sudo` command | Inherits retained variables from the calling shell; start a new session to refresh them |
| Machine or user service | Next start. `agos apply` and `agos undo` restart nothing (including `user@1000.service`) and name running machine services that still hold old values. A service that overwrote its own environment, such as sshd, cannot be checked |
| Running shell, agent or box | Keeps its environment. Start a new session, agent or box to get the changes |

`projects` trusts every `.envrc` in the named folders and below. Choose folders whose code you trust. Start with `/` or `~/` and avoid `..`, the home folder and its parents. An empty list turns this off. Interactive shells load on entry and unload on exit. Elsewhere, review the file before running `direnv allow`. A project's `use flake` runs Nix through nix-direnv.

Bash commands, scripts and Claude Code's Bash tool load the project of their starting directory. To run a command after changing directories, use `cd ~/dev/project && bash -c 'make'`.

### User services and steps

This profile starts an SSH agent before anyone logs in. Its step saves the current Git email whenever the profile's Git settings change.

```blood
namespace fleet

pub fn session_home() -> Home {
    let h = empty_home()
    h.shell.env = [EnvVar { name: "SSH_AUTH_SOCK", value: "~/.local/state/agent.sock" }]
    h.services = [Service { name: "key-agent", run: "mkdir -p ~/.local/state; if test -S \"$$SSH_AUTH_SOCK\"; then rm -f \"$$SSH_AUTH_SOCK\"; fi; exec ssh-agent -D -a \"$$SSH_AUTH_SOCK\"" }]
    h.git.email = "agent@example.com"
    h.steps = [Step { name: "git-email", run: "git config user.email >~/.local/state/git-email", reads: [".gitconfig"] }]
    h
}
```

`home.services` uses [Service](#service). The program starts in the home folder with the session bus, shell variables and Podman socket. Use `systemctl --user stop key-agent` and `journalctl --user-unit key-agent`. The next apply starts a stopped service. Each call to the user manager has a ten-second limit. Changing its `env` restarts it. Changing `shell.env` affects only new processes. A unit or mask in `~/.config/systemd/user` wins. Move it aside to use the profile's unit.

Leave `user` at `.Agent`. Use a machine service for `files`, `keys`, `ports`, `open_ports` or ports below 1024. For a user socket, put `[Socket]\nListenStream=127.0.0.1:18080\n` in `more` with `.OnConnect {}`. A timer can add `[Timer]\nOnUnitActiveSec=5m\n` to run again five minutes after a start. The user manager has no network target. An `.Always` service retries after failure.

Give each service and each step a unique name of 1–26 lowercase ASCII letters, digits or hyphens. Avoid a leading or trailing hyphen and the prefix `agos-`. Both need a nonempty `run`.

`home.steps` runs in order at boot and after a change is kept or undone. Apply returns without waiting. A step runs when its command or a listed input differs from its last success. `reads` accepts profile paths and names from the machine's `packages`. `.gitconfig` includes folder identities. List `.config/git/ignore` separately.

**Make steps safe to repeat.** A power cut can interrupt recording success in `~/.local/state/agos/steps/NAME`. Each step has an hour. A failure leaves later steps free to run and retries after a minute, then more slowly up to an hour. Use `agos check` to see unfinished steps and their last lines.

### Git

`home.git` sets `name`, `email`, `signing` (`.Off`, `.Ssh { key }` or `.Gpg { key }`), `ignore` patterns and `lfs`. Signing needs a key path or ID. For LFS, add `git-lfs` to `packages`. Empty names and addresses are omitted.

`settings` is an ordered list of `GitSetting { key, value }` entries. Use `section.key` or `section.subsection.key` and start the final part with an ASCII letter. Git text cannot contain NUL. Keys and folder names cannot contain line breaks.

Settings follow the generated defaults, including when a key repeats. Matching `GitFolder { folder, name, email, signing, settings }` entries in `folders` come last, so they can override a general setting. `signing` defaults to `.Off` and supports `.Ssh { key }` or `.Gpg { key }` for per-folder commit signing. Use a literal path starting with `~/` or `/`. Git matches the location of the repository's `.git` directory. A linked worktree follows the main repository, even when the worktree is elsewhere.

Git reads the defaults through `/etc/gitconfig` for all users, including `sudo git`. Each user can still override them with `git config --global`. Only `agent` gets the home links, including the ignore file. An `agos box` has its own `/etc` and home folder, so it inherits neither the host's Git settings nor its links.

### SSH

Symlinking `~/.ssh/config` makes it read-only for the agent and risks OpenSSH `Bad owner or permissions` failures on non-root or writable targets. Use `home.ssh` (from `schema/ssh.blood`) instead of putting `.ssh` or `.ssh/config` in `home.files`, `home.settings`, or `home.folders`.

`Ssh { hosts, known_hosts }` writes `/run/current-system/home/ssh/config` and `/run/current-system/home/ssh/known_hosts` only when non-empty. `/etc/ssh/ssh_config` includes the config file and adds the `known_hosts` file to `GlobalKnownHostsFile`, so `agos apply` and `agos undo` switch them atomically. A user's own `~/.ssh/config` is still read first and overrides matching scalar settings (first-match-wins), while `IdentityFile` entries accumulate from both `~/.ssh/config` and the profile.

Each `SshHost { host, hostname, user, port, identity_file, identities_only, extra }` entry emits a `Host` block. `port: 0` omits `Port`; otherwise use `1` to `65535`. `extra` takes `SshOption { key, value }` pairs with ASCII alphanumeric OpenSSH keywords (excluding `Host`, `Match`, and `Include`). Values cannot contain control characters or secrets.

### Coding agents

`home.agents` shares instructions, skills, commands, subagents and MCP servers across Claude Code, Codex and OpenCode on the host. Boxes do not inherit this profile. Add the programs you use to `packages`. In this example, replace the test model `gpt-prof` with your model.

```blood
let h = empty_home()
h.agents.instructions = "Run the project tests before handing back a change."
h.agents.skills = [Skill { name: "review", from: "skills/review" }]
let codex = std.json.object()
codex.push("model", .Str { value: "gpt-prof" })
h.agents.codex = std.json.ObjectBuilder.finish(move codex)
```

Put `SKILL.md` and its files in `skills/review` under the config folder, or give the whole file as `text` instead of `from`. Its frontmatter must have `name: review` and a description. Use `Prompt { name, description, text }` for `commands` and `subagents`. Each prompt also takes `claude`, `codex` and `opencode` objects for options such as tools. When you invoke a Codex command with `$name`, `$ARGUMENTS` stays literal.

Use unique names of 1–64 lowercase ASCII letters, digits and internal hyphens. Skills and commands share names. Subagents and servers each have their own list. The server `box` belongs to agOS.

| Settings object | Where it applies |
| --- | --- |
| `claude` | Claude Code manages `permissions`, `hooks` and `env` system-wide. Other settings merge into `~/.claude/settings.json`. |
| `codex` | User and trusted project settings override `/etc/codex/config.toml`. Codex reads `~/.codex/AGENTS.md` alongside the shared instructions. A user's `developer_instructions` or a subagent's own instructions replace the shared ones. Use `codex_rules` for command rules. |
| `opencode` | Permissions add to the system policy. Use `shell` as the action for shell commands. Other settings merge into `~/.config/opencode/opencode.json`. A user's `~/.config/opencode/opencode.jsonc` overrides matching settings in that file. |

Projects can override merged defaults such as the model. The [settings](#settings) rules for edits and undo apply. Keep each merged file out of other home entries.

Each `Mcp { name, kind, keys }` in `mcp` takes `.Program { command, args }` or `.Url { url }`. A program also accepts plain variables in `env`. In Claude Code the tools are called `mcp__plugin_agos_SERVER__TOOL`.

With any profile MCP server, Claude Code replaces `CLAUDE_CODE_PLUGIN_DIRS`, so add your own plugins with `--plugin-dir`. In `args` and `env`, Claude Code expands `${HOME}`, OpenCode expands `{env:HOME}` and `{file:...}`, and Codex keeps the text literal.

For secrets use `Key { name: "Authorization", from: "MY_TOKEN", before: "Bearer " }`. The agent reads `MY_TOKEN` at startup. Use exactly `"Bearer "` for Authorization and no prefix for other HTTP headers. Program variables can have any prefix. Keep secrets out of the public config, including `shell.env`. `agos check` warns about variables missing from the agent's login shell. When keys change, run `opencode service stop` before starting OpenCode again. A reload keeps the old environment.

#### Plugins and archives

`Plugin { name, from, archive, agents }` installs a plugin from a folder under the config or from a public `Archive { url, hash }` (or `github("owner/repo", REV, HASH)` with a 40-hex commit SHA). `Folder` and `Skill` accept `archive` too; when set, `from` is a subfolder inside the archive.

```blood
let repo = github("owner/plug", "0123456789abcdef0123456789abcdef01234567", "sha256-47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU=")
h.agents.plugins = [Plugin { name: "demo", from: "plugins/demo", archive: .Some(repo), agents: [.Claude, .Codex, .OpenCode] }]
h.agents.skills = [Skill { name: "arch-skill", from: "skills/s", archive: .Some(repo) }]
```

Only public archives are supported: there are no keys for private repositories. `hash` is the Nix SRI hash (`sha256-...=`) of the unpacked files; an empty or wrong hash fails before any change and prints the right one. Once unpacked into the store, re-applying or undoing needs no network. Fresh installs do not fetch archives or bundle local plugins; add them with `agos apply` after installing.

**Hooks and MCP servers of a plugin run as `agent`.** On agOS, `agent` has passwordless `sudo` and is Nix-trusted, so pinning a plugin authorizes automatic code execution whenever a client starts, with access to inherited credentials; the hash identifies the files, not safety. Pass secrets to MCP servers through environment variables or headers rather than CLI arguments, which appear in process lists. Claude Code loads the plugin folder directly through `CLAUDE_CODE_PLUGIN_DIRS` (if it has a `.claude-plugin/plugin.json`, Claude Code uses the name from there rather than `Plugin.name`, and a managed plugin shadows a hand-installed plugin of the same name until removed). For Codex and OpenCode, agOS unpacks its skills, commands, subagents, MCP servers and (for Codex) supported `command` hooks, and prints what a program cannot load. Leave a program out of `agents` to avoid name conflicts; `agos` is reserved.

## Service

`schema/service.blood` defines it. Only `name` and `run` have no default.

| Field | Accepted value or meaning |
| --- | --- |
| `name` | Unique on the machine, 1–26 lowercase ASCII letters, digits or hyphens. A name from the base system is reserved for a drop-in |
| `run` | A shell command. It starts in `/var/lib/NAME`, a folder of its own that stays |
| `packages` | Programs for `run` and `on_fail`, in addition to the base system and profile commands. List any machine tools you need here too |
| `when` | `.Always` by default. Start at boot and again when the program ends |
| `user` | `.Agent` by default, `.Root`, `.Own` for a private user, or `.Named { name: "alice" }` for an existing account |
| `open_ports` | TCP ports open to every network |
| `ports` | [Port rules](#ports). For both lists, `agos-check` checks each single TCP or UDP listener for `.Always` and the socket unit for `.OnConnect`. Ranges need no listener |
| `listens` | Closed TCP ports (`1`–`65535`) used by this service. Checked by `agos-check` for `.Always`; no two services may claim the same TCP port across `listens`, `open_ports` and single TCP `ports` |
| `files` | Files in `/etc` for this service. Changing one restarts the service if it is running |
| `env` | A list of `EnvVar { name: "LANG", value: "C" }`. Each name occurs once. Values keep spaces, quotes, dollar signs and line breaks. Other control characters are refused |
| `keys` | Names of files under `/run/agos/keys`. The service waits until all are present |
| `on_fail` | A shell command with the service's user and environment. It reads up to the last 50 journal records of the failed run on standard input |
| `more` | Extra systemd settings with their section headings. They come last. `[Timer]`, `[Socket]` and `[Path]` go to their own units. `[Unit]` goes to the service |

Services share the memory limit `agent_memory_percent`. Anyone can read the unit files, so keep secrets out of these settings.

To run once at each boot, keep the service active after it exits. An unchanged `agos apply` leaves it alone.

```blood
Service {
    name: "once"
    run: "echo once >> times"
    more: "[Service]\nType=oneshot\nRemainAfterExit=yes\nRestart=no\n"
}
```

### Service keys

List only names in the config. As root, rename each finished file into `/run/agos/keys` (mode `0700`). Supply the files again after boot. Names can contain ASCII letters, digits, `_`, `.` and `-`, and cannot start with `.` or `-`. List each name once per service. In `more`, reserve `LoadCredential` and `LoadCredentialEncrypted` for other names. Keys cannot go on a base unit's drop-in.

The program and its `on_fail` hook read `$CREDENTIALS_DIRECTORY/NAME`. If a key is missing when the program fails, the hook skips that failure.

To set variables, use a file of `NAME=value` lines with `EnvironmentFile`. Omit `export` and use only ASCII letters, digits and `_` in names, with no leading digit, because systemd logs rejected assignments with their values.

This example compares a file called `token` (no final newline) with `TOKEN` from `client.env` without printing either value. Run it with `sudo systemctl start key-check`.

```blood
Service {
    name: "key-check"
    when: .OnDemand
    keys: ["token", "client.env"]
    more: "[Service]\nType=oneshot\nEnvironmentFile=/run/agos/keys/client.env\n"
    run: "printf %s \"$$TOKEN\" | cmp -s - \"$$CREDENTIALS_DIRECTORY/token\""
}
```

`agos check` names each missing key and service. When the last key arrives, an always-running service starts. A socket or path starts watching and a scheduled job waits for its next time. Replacing a file restarts running services that use it, even for the same value. This restart skips `on_fail`. Removing a file leaves services running until their next start. `agos undo` leaves key files alone.

### Other triggers

- `.At { calendar: "Mon 03:00" }` uses a [systemd time](https://www.freedesktop.org/software/systemd/man/latest/systemd.time.html). A missed time runs once after boot unless you set `[Timer]\nPersistent=false` in `more`.
- `.OnChange { path: "/run/agos-watch/flag" }` uses `PathChanged=` for a file or directory. Several quick changes can start a single run. If a switch changes both the watched file and the command, the old command can see the new file. Change the command first when order matters.
- `.OnConnect {}` gives the program the listening sockets from `open_ports`, `ports` or `[Socket]` in `more`. The port lists accept only single TCP ports here. If the program keeps exiting before it accepts a connection, systemd can hit the socket's trigger limit and stop listening until you run `sudo systemctl restart NAME.socket` or reboot. A socket file goes away when the socket stops. Set `to` to `HOST:PORT`, `[IPV6]:PORT` or an absolute socket path to put a proxy in front. With `run`, the proxy waits for the local backend to listen before forwarding the first connection. Set `run: ""` to forward to an existing listener.
- `.OnDemand` waits for a start request. Use `sudo systemctl start NAME.service`, a udev rule with `TAG+="systemd", ENV{SYSTEMD_WANTS}+="NAME.service"` or a D-Bus activation file with `SystemdService=NAME.service`.

### Failures and overrides

`on_fail` runs at most once an hour per service during a boot. It skips switches and undos. A program that exits with an error on a manual stop also counts as failed. A failed hook leaves the service alone. The hook has 30 seconds to finish.

To change a base service, use its name and `run: ""` with `env`, `files` or `more`. For example, set `more: "[Service]\nMemoryMax=536870912\n"` on `nix-daemon`. To limit a user's processes, use `user-1000.slice` and `[Slice]` with the user's numeric ID. Removing the drop-in restores the base settings.

If a running service fails to start with its new settings, `agos apply` rolls back. The base protects some services, including D-Bus and logind, from a restart during a switch. `agos apply` names any changes that take effect after the machine restarts.

`agos apply` checks changed units against the new system before the switch. In `more`, leave `User`, `Group`, `DynamicUser`, `Slice`, `ExecStart` and the trigger's target to agOS. Use only sections that have a unit, keep each setting on one line, and omit `RestartMode` when using `on_fail`. For `.Always`, if you set `RestartSec` above 60 seconds, raise `RestartMaxDelaySec` to at least that value too.

## Files and kernel settings

Use `File` in a machine, part or service. For example, this file belongs to the agent.

```blood
File { path: "/etc/agos-file-test/secret.conf", text: "top\n", mode: "0600", owner: "agent", group: "users" }
```

**Keep secrets out of the config.** Everyone can read the text in the Nix store, even with mode `0600`. By default `/etc` holds a link. A mode of three or four octal digits makes a copy. The owner and group default to `root` and must exist. Changing either without a mode selects `0644`.

You can replace a base file. To restart a base service when it changes, put the file in a `Service` with that name and `run: ""`. Otherwise the program sees the change when it next reads the file. System accounts, sudo, PAM, systemd units, SSH keys, agOS files and folders that are single links are reserved.

Add these helpers from `schema/file.blood` to `parts`. They apply now and at boot.

| Part | Effect |
| --- | --- |
| `sysctl("vm.swappiness", "13")` | Set one kernel key. Use `all` or `default` instead of a wildcard |
| `module("dummy", "numdummies=2")` | Load a kernel module with optional settings |
| `no_module("dummy")` | Block future loads. A block or new options for a loaded module take effect after a restart |
| `sys_value("/sys/block/vda/queue/read_ahead_kb", "256")` | Write a setting in `/sys`. For a device that appears later use a udev rule |
| `folder("/srv/agos-dir-keep", "agent", "0750")` | Create a folder. A fourth argument such as `"10d"` lets the cleanup timer delete old files |

Undo restores saved kernel values, overwriting later manual edits. Restoring `net.ipv4.ip_forward` can affect running containers. Removing a module from the config or undoing a change leaves the module loaded until a restart. Undo leaves folders and their contents in place.

Use `folder` for a new folder below a system folder or a home. It refuses the home itself and folders the base system manages. Under a home, the user owns any missing parent folders that agOS creates. Existing parents keep their permissions. A handwritten `tmpfiles.d` file can set a group and bypasses the age and path checks of `folder`. For example, `d /tmp 1777 root root 10d` keeps the usual permissions on `/tmp`.

`agos apply` also reads files in `modules-load.d`, `modprobe.d`, `sysctl.d`, `tmpfiles.d`, `udev/rules.d` and `dbus-1/system.d` under `/etc`. Use `.rules` for udev and `.conf` elsewhere. Packages can supply udev rules in `lib` or `etc` and D-Bus policies and services in `share/dbus-1`. A bad udev rule in a package gives a warning. A bad rule in your own `File` stops the switch. A rule change sends events to all devices. If no rule resets a device's rights, reconnect it or restart the machine.

Replacing `/etc/ssh/sshd_config` restarts SSH and keeps existing sessions. Listen on port 22 on all IPv4 and IPv6 addresses. Keep `UsePAM yes`, `AuthenticationMethods any`, public key login and `/etc/ssh/authorized_keys.d/%u`. Leave out `Include`, `Match`, forced commands, chroot directories and user or group allow or deny lists.

## Mounts and swap

Add `Mount` entries to `Part.mounts`, `raid(name, uuid)` to `parts`, and `Swap` entries to `Machine.swap` (`schema/mount.blood`). Both apply live without rebuilding the base.

```blood
parts: [
    raid("data", "12345678:90abcdef:12345678:90abcdef"),
    Part {
        packages: ["nfs-utils"]
        mounts: [
            Mount { to: "/srv/data", from: "UUID=1111-2222", kind: "ext4", options: "noatime" },
            Mount { to: "/srv/work", from: "/var/tmp/work" },
            Mount { to: "/srv/raid", from: "/dev/md/data", kind: "ext4" },
            Mount { to: "/srv/nfs", from: "192.0.2.2:/", kind: "nfs4", options: "soft,timeo=20,retrans=1" },
        ]
        services: [
            Service { name: "app", run: "exec sleep infinity", more: "[Unit]\nRequiresMountsFor=/srv/data\n" },
        ]
    },
]
swap: [.File { gb: 2 }, .Disk { from: "UUID=3333-4444", gb: 4 }, .Memory { gb: 1 }]
```

- `from` accepts a device path, `UUID=...`, `LABEL=...`, an image file (with a real `kind`, such as `"ext4"`), a folder path (with `kind: "auto"`, mounted with `bind`), or a network share. `UUID=` and `LABEL=` (and `/dev/disk/by-uuid/` or `/dev/disk/by-label/`) accept letters, digits and `._-+:@`, with no spaces or backslashes.
- System folders, `/home/agent`, paths under `/nix`, `/etc`, `/run`, `/proc`, `/sys`, `/dev`, `/boot` and `/usr`, duplicate targets, `x-systemd.*` options, and new targets that already contain files are refused. agOS never formats a disk. Keep network mounts outside `/var/lib`, for example at `/srv/docs`. Keep other mount targets, bind sources and images off network shares.
- Use a real folder without wildcards, backslashes or trailing spaces. No part of a bind source or target may be a symbolic link. At boot and on undo, agOS leaves local files visible. `agos check` names the folder.
- If another filesystem already uses the target, remove it yourself before applying. agOS checks the source again before stopping a mount and refuses stacked mounts.
- Every mount uses `nofail`, a 10-second mount timeout, and a 5-second device timeout. A missing disk, RAID array, or silent NFS server never blocks boot, SSH, `agos apply`, `agos undo`, or `agos check`. `agos check` lists inactive mounts without entering them.
- While a disk is missing, programs can write into the empty mount folder. Add `RequiresMountsFor=/srv/data` in `[Unit]` of `Service.more` for any service that must not run without its mount. Changing a mount restarts services that require it; removing or changing a busy mount names the holding processes and takes effect after a restart.
- `nfs` and `nfs4` mounts require `"nfs-utils"` in packages (`nfs` defaults to `vers=4` unless `vers=` or `nfsvers=` is set). `cifs` and `smb3` mounts require `"cifs-utils"`. CIFS shares are checked only at unit generation and symlink setup; CIFS was never mounted in a VM test.
- For SMB, set `options: "credentials=/run/agos/keys/office"`. Write `username=…` and `password=…` on separate lines in a root-owned file with mode `0600`. Keep the file outside the config and the Nix store, under `/run/agos/keys/`, `/root/` or `/var/lib/`. agOS refuses inline passwords.
- `raid(name, uuid)` adds `mdadm` without incremental udev auto-assembly. agOS verifies the array UUID before switching and before mounting at boot. A different array under the same name stays untouched. Removing the mount leaves the array assembled. Complete LVM volume groups activate automatically.
- `Machine.swap` accepts at most one `.File { gb }`, `.Disk { from, gb }` (by UUID or label), and `.Memory { gb }` (compressed zram). Swap raises `MemorySwapMax` on `user.slice`, `machine.slice`, `agos.slice`, `nix-daemon.service`, and new boxes to `1 GB` plus the sum of `gb`. Limits change immediately. Removing swap or resizing zram takes effect after a restart.
- agOS creates swap files only in the root-only folder `/var/lib/agos/swap`. Its filesystem must support extended attributes and have at least 25% free after allocation, including any old file still in use. At boot agOS removes only its own unused swap files. It refuses to replace an existing file.

## Validation boundary

A key can pass the shape check and still fail to authenticate. Package lookup happens during composition (S3.2). `nix/index.json` pins the revision, URL and hash of the index of packages available from the official cache. `compose/index.blood` looks up names and suggests up to three close matches when a name is unknown.

Run `setup/generate.sh` and check the resulting VM. Every new `Invalid` variant needs a test in `schema/validate_tests.blood`.
