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
archives = []
for machine in fleet["machines"]:
    if machine["name"] == sys.argv[2]:
        home = machine["home"]
        for f in home["folders"]:
            if f.get("archive"):
                archives.append((f["path"], f["archive"]["url"], f["archive"]["hash"]))
            else:
                names.add(f["from"])
        for s in home["agents"]["skills"]:
            if s.get("archive"):
                archives.append((s["name"], s["archive"]["url"], s["archive"]["hash"]))
            elif s["from"]:
                names.add(s["from"])
        for p in home["agents"].get("plugins", []):
            if p.get("archive"):
                archives.append((p["name"], p["archive"]["url"], p["archive"]["hash"]))
            elif p["from"]:
                names.add(p["from"])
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

known_folders = {}
try:
    with open("/run/current-system/agos/folders", encoding="utf-8") as f:
        known_folders = json.load(f)
except (OSError, ValueError):
    pass

# Also reuse store paths recorded in previous valid system links when offline.
hash_errors = []
fetched = {}
nix_env = {**os.environ, "NIX_CONFIG": "connect-timeout = 5\nstalled-download-timeout = 5\ndownload-attempts = 2"}
for label, url, want_hash in archives:
    if not url or not (url.startswith("http://") or url.startswith("https://")) or secret(os.fsencode(url)):
        continue
    if url in fetched:
        real_hash, store_path = fetched[url]
    else:
        cached = known_folders.get(url)
        if cached and subprocess.run(["nix-store", "--check-validity", cached],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0:
            raw_h = subprocess.check_output(["nix-store", "--query", "--hash", cached], text=True).strip()
            real_hash = raw_h if raw_h.startswith("sha256-") else subprocess.check_output(
                ["nix-hash", "--type", "sha256", "--to-sri", raw_h.split(":", 1)[-1]], text=True
            ).strip()
            store_path = cached
        else:
            try:
                out = subprocess.check_output(
                    ["nix-prefetch-url", "--unpack", "--print-path", url],
                    env=nix_env, text=True, stderr=subprocess.PIPE, timeout=25,
                ).splitlines()
                if len(out) < 2:
                    raise RuntimeError("nix-prefetch-url gave no store path")
                b32, store_path = out[0].strip(), out[-1].strip()
                real_hash = subprocess.check_output(
                    ["nix-hash", "--type", "sha256", "--to-sri", b32],
                    text=True,
                ).strip()
            except subprocess.TimeoutExpired:
                print(f"agos apply: timed out downloading {label} ({url})", file=sys.stderr)
                sys.exit(1)
            except (OSError, RuntimeError, subprocess.CalledProcessError) as e:
                print(f"agos apply: could not download {label} ({url}): {e}", file=sys.stderr)
                sys.exit(1)
            if os.path.isdir(store_path):
                try:
                    check(Path(store_path), Path(store_path))
                except (OSError, ValueError) as e:
                    print(f"agos apply: {label}: {e}", file=sys.stderr)
                    sys.exit(1)
        fetched[url] = (real_hash, store_path)
    if real_hash is not None and real_hash != want_hash:
        print(f'agos apply: archive "{label}" ({url}): wrong or empty hash; right hash is {real_hash}', file=sys.stderr)
        sys.exit(1)
    else:
        folders[url] = store_path

if hash_errors:
    for err in hash_errors:
        print(err, file=sys.stderr)
    sys.exit(1)
print(json.dumps(folders))
