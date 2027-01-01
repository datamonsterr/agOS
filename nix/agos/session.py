"""Update the user manager's environment, as agent."""

import json
import os
from pathlib import Path
import subprocess
import sys


def variables(system):
    path = system / "home/shell/box.json"
    return json.loads(path.read_text()) if path.exists() else {}


def main(reload, new, old):
    ctl = ["systemctl", "--user"]
    current = variables(new)
    previous = [variables(system) for system in old]
    # The manager keeps imported variables separate from its generators. Only
    # rereading those generators removes a name or rebuilds the search path.
    if (not reload and (new / "home/units").exists() and current
            and not any(Path.home().glob(".config/environment.d/*.conf"))
            and not any((s / "home/shell/direnv").exists() for s in [new, *old])
            and all(v.keys() <= current.keys() and v.get("PATH") == current.get("PATH") for v in previous)
            and all(v.isprintable() for v in current.values())):
        changed = [f"{k}={v}" for k, v in current.items() if k != "PATH" and any(p.get(k) != v for p in previous)]
        if changed:
            os.execvp("systemctl", [*ctl, "set-environment", *changed])
    imported = {f"{k}={v}" for p in previous for k, v in p.items() if k != "PATH" and v.isprintable()}
    if imported:
        subprocess.run([*ctl, "unset-environment", *imported], check=True)
    os.execvp("systemctl", [*ctl, "daemon-reload"])


if __name__ == "__main__":
    main(sys.argv[1], Path(sys.argv[2]), [Path(arg) for arg in sys.argv[3:]])
