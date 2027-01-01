"""Run the steps of the last system that was kept, as agent."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


def steps():
    try:
        text = Path("/nix/var/nix/profiles/system/home/steps").read_text()
    except FileNotFoundError:
        return []
    return [line.split(" ", 2) for line in text.split("\n") if line]


def finished(mark, digest):
    if mark.is_symlink() or (mark.exists() and not mark.is_file()):
        raise OSError(f"move {mark} aside")
    try:
        last = mark.read_bytes()
    except FileNotFoundError:
        return False
    if not re.fullmatch(rb"[0-9a-z]{32}\n", last):
        raise OSError(f"move {mark} aside")
    return last == f"{digest}\n".encode()


def run(mark, digest, tag, command):
    mark.parent.mkdir(parents=True, exist_ok=True)
    # Reserve the space before running. Only a successful command replaces the last hash.
    with tempfile.NamedTemporaryFile(dir=mark.parent, delete=False) as pending:
        try:
            pending.write(f"{digest}\n".encode())
            pending.flush()
            os.fsync(pending.fileno())
            result = subprocess.run([
                "/run/current-system/sw/bin/systemd-cat", "-t", tag,
                "/run/current-system/sw/bin/timeout", "-k", "5", "3600",
                "/bin/sh", "-c", json.loads(command),
            ])
            if result.returncode:
                return False
            # A cut can lose the new marker, but must not leave it ahead of the step's output.
            os.sync()
            os.replace(pending.name, mark)
            return True
        finally:
            Path(pending.name).unlink(missing_ok=True)


def main(state, check):
    # A start while this oneshot is running is folded into the same job by systemd.
    while True:
        current = steps()
        failed = False
        for name, digest, command in current:
            mark = state / name
            tag = f"agos-step-{name}-{digest}"
            try:
                if finished(mark, digest):
                    continue
                if check:
                    print(f"Step {name} has not succeeded. Its last lines:", flush=True)
                    subprocess.run(["journalctl", "--user", "-q", "--no-pager", "-o", "cat", "-n", "10", "-t", tag], check=True)
                elif not run(mark, digest, tag, command):
                    failed = True
            except (OSError, subprocess.CalledProcessError) as error:
                print(f"Step {name}: {error}", file=sys.stderr)
                failed = True
            if not check and steps() != current:
                break
        else:
            if check or steps() == current:
                return failed and not check


if __name__ == "__main__":
    sys.exit(main(Path(sys.argv[1]), "--check" in sys.argv))
