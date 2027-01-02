"""Compare two outputs of nix config show --json before using a cache or switching."""
import json
from pathlib import Path
import sys


# Nix resolves old names. A new option stays with the base until we add it here.
allowed = {
    "max-jobs", "cores", "system-features", "extra-platforms", "builders", "builders-use-substitutes",
    "substituters", "trusted-public-keys", "max-substitution-jobs", "http-connections", "connect-timeout",
    "stalled-download-timeout", "filetransfer-retry-attempts", "timeout", "max-silent-time",
    "min-free", "max-free", "keep-outputs", "keep-derivations", "log-lines",
}


def settings(path):
    return {key: item["value"] for key, item in json.loads(Path(path).read_bytes()).items()}


base, proposed = map(settings, sys.argv[1:])
for name in sorted(base.keys() | proposed.keys()):
    if name not in proposed or name not in base or (name not in allowed and proposed[name] != base[name]):
        sys.exit(f'agos apply: leave the Nix setting "{name}" to the base')
for name in ["substituters", "trusted-public-keys"]:
    if not set(base[name]).issubset(proposed[name]):
        sys.exit(f'agos apply: "{name}" must keep every entry of the base. Use extra-{name} to add one')
keys = set()
for key in proposed["trusted-public-keys"]:
    name = key.split(":", 1)[0]
    if name in keys:
        sys.exit(f'agos apply: the public key name "{name}" occurs twice')
    keys.add(name)

# Exact values, so a key of the system we are leaving cannot authorize this download.
print(" ".join(proposed["substituters"]))
print(" ".join(proposed["trusted-public-keys"]))
