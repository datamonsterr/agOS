"""Take the folders and archives of this machine into the store as the caller, before sudo."""
import base64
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
sri_sha256 = re.compile(r"^sha256-[A-Za-z0-9+/]{43}=$")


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


def check(path, root, check_secrets=True, max_depth=256):
    stack = [(path, 0)]
    while stack:
        cur, depth = stack.pop()
        if depth > max_depth:
            raise ValueError(f"folder nesting exceeds {max_depth} levels at {cur}")
        if cur.is_symlink():
            link = os.readlink(cur)
            try:
                target = cur.resolve(strict=True)
            except OSError as e:
                raise ValueError(f"link at {cur} does not resolve inside the folder: {e}") from e
            # A link that leaves and re-enters by the old folder name breaks in the store.
            relative = Path(os.path.normpath(cur.relative_to(root).parent / link))
            if relative.is_absolute() or ".." in relative.parts or not target.is_relative_to(root) or target in cur.parents:
                raise ValueError(f"link at {cur} must stay inside the folder")
        elif cur.is_dir():
            for entry in cur.iterdir():
                stack.append((entry, depth + 1))
        elif not cur.is_file():
            raise ValueError(f"{cur} is not a plain file")
        elif check_secrets and cur.stat().st_size:
            with cur.open("rb") as f, mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ) as data:
                # Like Git, treat a NUL near the start as binary.
                if secret(data, binary=b"\0" in data[:8000]):
                    raise ValueError(f"remove the private key or token in {cur} before putting it in the public store")


def is_canonical_sri_sha256(sri):
    if not sri_sha256.match(sri):
        return False
    raw = base64.b64decode(sri[7:], validate=True)
    return len(raw) == 32 and "sha256-" + base64.b64encode(raw).decode("ascii") == sri


def store_path_for_hash(sri):
    return subprocess.check_output(
        ["nix-store", "--print-fixed-path", "--recursive", "sha256", sri, "archive"],
        text=True,
    ).strip()


def is_valid_store_path(path):
    return subprocess.run(
        ["nix-store", "--check-validity", path],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ).returncode == 0


def prefetch_archive(url, nix_env):
    proc = subprocess.run(
        ["nix-prefetch-url", "--unpack", "--name", "archive", "--print-path", url],
        env=nix_env,
        text=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if proc.returncode != 0:
        lines = [line.strip() for line in proc.stderr.splitlines() if line.strip()]
        detail = lines[-1] if lines else f"nix-prefetch-url exited with {proc.returncode}"
        raise RuntimeError(detail)
    out = [line.strip() for line in proc.stdout.splitlines() if line.strip()]
    if len(out) < 2:
        raise RuntimeError("nix-prefetch-url gave no store path")
    b32, store_path = out[0], out[-1]
    real_hash = subprocess.check_output(
        ["nix-hash", "--type", "sha256", "--to-sri", b32],
        text=True,
    ).strip()
    return real_hash, store_path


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

archive_map = {}
if archives and not fleet.get("problems"):
    errors = []
    fetched = {}
    nix_env = {
        **os.environ,
        "NIX_CONFIG": (
            "connect-timeout = 5\n"
            "stalled-download-timeout = 5\n"
            "download-attempts = 2\n"
            "fsync-store-paths = true"
        ),
    }
    for label, url, want_hash in archives:
        if (
            not url
            or not (url.startswith("http://") or url.startswith("https://"))
            or secret(os.fsencode(url))
            or secret(os.fsencode(want_hash))
        ):
            continue
        if is_canonical_sri_sha256(want_hash):
            if want_hash in archive_map:
                continue
            try:
                expected = store_path_for_hash(want_hash)
            except (OSError, subprocess.CalledProcessError):
                expected = ""
            if expected and is_valid_store_path(expected):
                try:
                    check(Path(expected), Path(expected), check_secrets=False)
                except (OSError, ValueError) as e:
                    errors.append(f"agos apply: {label}: {e}")
                    continue
                archive_map[want_hash] = expected
                continue
        if url in fetched:
            real_hash, store_path = fetched[url]
        else:
            try:
                real_hash, store_path = prefetch_archive(url, nix_env)
            except (OSError, RuntimeError, subprocess.CalledProcessError) as e:
                for err in errors:
                    print(err, file=sys.stderr)
                print(f"agos apply: could not download {label} ({url}): {e}", file=sys.stderr)
                sys.exit(3)
            fetched[url] = (real_hash, store_path)
        if real_hash != want_hash:
            errors.append(f'agos apply: archive "{label}" ({url}): wrong or empty hash; right hash is {real_hash}')
            continue
        try:
            check(Path(store_path), Path(store_path), check_secrets=False)
        except (OSError, ValueError) as e:
            errors.append(f"agos apply: {label}: {e}")
            continue
        archive_map[want_hash] = store_path
    if errors:
        for err in errors:
            print(err, file=sys.stderr)
        sys.exit(1)

print(json.dumps({"folders": folders, "archives": archive_map}))
