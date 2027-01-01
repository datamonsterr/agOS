"""Take the folders of this machine into the store as the caller, before sudo."""
import json
import mmap
import os
from pathlib import Path
import re
import subprocess
import sys


# Match schema/settings.blood. Search large files for literal prefixes first.
token = re.compile(rb"[\w-]{20}")
access_key = re.compile(rb"[A-Z0-9]{16}")
pem = re.compile(rb"-----BEGIN [A-Z ]{0,20}PRIVATE KEY-----\r?\n(?:[A-Za-z0-9+/=]{60,}\r?\n){2}")


def secret(data, binary=False):
    if data.find(b"PRIVATE KEY-----") >= 0:
        # Programs that read keys can contain the marker alone.
        return not binary or pem.search(data) is not None
    if binary:
        return False
    for prefix in (b"sk-", b"ghp_", b"gho_", b"ghu_", b"ghs_", b"ghr_", b"github_pat_", b"xoxb-", b"xoxp-", b"AKIA"):
        suffix = access_key if prefix == b"AKIA" else token
        start = 0
        while (at := data.find(prefix, start)) >= 0:
            start = at + len(prefix)
            if suffix.match(data, start):
                # A UTF-8 letter can end in a byte that is not an ASCII letter.
                before = data[max(0, at - 4):at].decode("utf-8", "replace")
                if not before[-1:].isalnum():
                    return True
    return False


def check(path, root):
    if path.is_symlink():
        link = os.readlink(path)
        target = path.resolve(strict=True)
        # A link that leaves and re-enters by the old folder name breaks in the store.
        relative = Path(os.path.normpath(path.relative_to(root).parent / link))
        if relative.is_absolute() or ".." in relative.parts or not target.is_relative_to(root) or target in path.parents:
            raise ValueError(f"link at {path} must stay inside the folder")
    elif path.is_dir():
        for entry in path.iterdir():
            check(entry, root)
    elif not path.is_file():
        raise ValueError(f"{path} is not a plain file")
    elif path.stat().st_size:
        with path.open("rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as data:
            # Like Git, treat a NUL near the start as binary.
            if secret(data, binary=b"\0" in data[:8000]):
                raise ValueError(f"remove the private key or token in {path} before putting it in the public store")


config = Path(sys.argv[1]).resolve(strict=True)
fleet = json.load(sys.stdin, parse_int=str, parse_float=str)
names = set()
for machine in fleet["machines"]:
    if machine["name"] == sys.argv[2]:
        home = machine["home"]
        names.update(f["from"] for f in home["folders"])
        names.update(s["from"] for s in home["agents"]["skills"] if s["from"])
folders = {}
for name in sorted(names):
    try:
        if not name or os.path.isabs(name) or ".." in Path(name).parts or secret(os.fsencode(name)):
            continue
        path = (config / name).resolve(strict=True)
        if path == config or not path.is_relative_to(config):
            continue
        check(path, path)
        # A power cut must not leave an empty file behind a link from the new system.
        add = ["nix", "--extra-experimental-features", "nix-command", "--option", "fsync-store-paths", "true"]
        # Store names allow fewer characters than names in the config.
        add.extend(["store", "add", "--name", "folder", path])
        folders[name] = subprocess.check_output(add, text=True).strip()
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as e:
        # Compose reports each missing name together with other problems in the config.
        print(f"agos apply: {name}: {e}", file=sys.stderr)
print(json.dumps(folders))
