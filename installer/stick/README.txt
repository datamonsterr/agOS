This stick installs agOS on computers with all default coding agents, GOAT 2,
MCP servers (Context7, agOS, agOS Box), agent CLI tools, and auto-updates enabled.
https://github.com/datamonsterr/agOS

Start a computer from it. Confirm the target disk and press Enter — no options
are needed. After the first install, the stick can install the same defaults on
additional computers automatically.

*.pub                Optional: copy your SSH public key (e.g. id_ed25519.pub)
                     here to enable SSH automatically. Without one, log in at
                     the local console or connect via Tailscale.
agos/answers.json    Saved defaults from the first install. Delete to reset.
agos/machines.json   The names that are in use (agos-1, agos-2, ...).
agos/secrets.json    Only if you chose to keep Wi-Fi / Tailscale secrets here.
agos/install.log     The log of an install that failed.
