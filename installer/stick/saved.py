"""The configuration on the stick: what it installs without a question. Each file is written so that the
stick can be pulled out at any moment."""

import contextlib
import itertools
import json
import os
import re
import subprocess
import tempfile

NAME = re.compile(r"[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?")
KEY = re.compile(r"(ssh-[a-z0-9-]+|ecdsa-[a-z0-9-]+|sk-[a-z0-9@.-]+) AAAA[A-Za-z0-9+/]{40,}={0,3}( [^\x00-\x1f]*)?")
ZONE = re.compile(r"[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*")


class Bad(Exception):
    """What is wrong, in one line for the owner."""


def check_name(name):
    if not isinstance(name, str) or not NAME.fullmatch(name):
        raise Bad("a name has 1 to 63 of a-z, 0-9 and -, with no - at the start or end")
    if name == "vm":
        raise Bad('"vm" is the name of the test machine of agOS')
    return name


def check_key(key):
    fingerprint(key)
    return key.strip()


def fingerprint(key):
    """What a person compares. OpenSSH has the last word, because it also decides who gets in."""
    if not isinstance(key, str) or not KEY.fullmatch(key.strip()):
        raise Bad("this is not an SSH public key, such as the line in id_ed25519.pub")
    done = subprocess.run(["ssh-keygen", "-lf", "-"], input=key.strip() + "\n", capture_output=True, text=True)
    if done.returncode or " SHA256:" not in done.stdout:
        raise Bad("OpenSSH does not take this SSH key. Is it complete?")
    return done.stdout.split()[1]


def check(answers, known):
    """The answers of a file that a person can have written, with what may be missing. `known` has the IDs
    of the bundle."""
    if not isinstance(answers, dict):
        raise Bad("it is not a list of answers")
    if answers.get("version") != 1:
        raise Bad("its version is not 1")
    bundle = answers.get("bundle")
    if not isinstance(bundle, list) or not all(isinstance(b, str) for b in bundle):
        raise Bad("bundle is missing")
    unknown = [b for b in bundle if b not in known]
    if unknown:
        raise Bad(f"this stick does not know {unknown[0]!r} in bundle")
    keys = answers.get("ssh_keys", [])
    if not isinstance(keys, list):
        raise Bad("ssh_keys is not a list")
    keys = [check_key(k) for k in keys]
    if "ssh" in bundle and not keys:
        raise Bad("ssh is in bundle, and ssh_keys has no key")
    zone = answers.get("timezone", "UTC")
    if not isinstance(zone, str) or not ZONE.fullmatch(zone):
        raise Bad("timezone is not a name such as Europe/Berlin")
    return {
        "version": 1,
        "name": check_name(answers.get("name", "agos-1")),
        "timezone": zone,
        "ssh_keys": keys,
        "bundle": bundle,
        "auto_update": answers.get("auto_update", True) is not False,
        "erase_without_asking": answers.get("erase_without_asking") is True,
    }


def names_like(name):
    """agos-1, agos-2 and so on. Only upward: this stick may not know the machines before this one."""
    stem, last = re.fullmatch(r"(.*?)-?(\d{0,6})", name).groups()
    yield name
    for number in itertools.count(int(last or 0) + 1 if stem else 1):
        yield f"{stem[:55].rstrip('-') or 'agos'}-{number}"


def next_name(name, taken):
    """Never one that is taken."""
    return next(n for n in names_like(name) if n not in taken)


def read_json(folder, name):
    """Also finds a file whose last step was cut off, see write()."""
    problem = None
    for path in (f"{folder}/{name}", f"{folder}/{name}.new"):
        try:
            with open(path, encoding="utf-8-sig") as file:
                return json.load(file)
        except FileNotFoundError:
            continue
        except (OSError, ValueError):
            problem = problem or Bad("it is damaged or half written")
    if problem:
        raise problem
    return None


def read_machines(folder):
    """The machines that this stick has installed. When a part of the list is missing, a name could be given
    twice. So it is all of them, or an error."""
    found = read_json(folder, "machines.json")
    if found is None:
        return []
    machines = found.get("machines") if isinstance(found, dict) else None
    if not isinstance(machines, list) or not all(isinstance(m, dict) and isinstance(m.get("name"), str) for m in machines):
        raise Bad("it is damaged or half written")
    return machines


def keep_damaged(folder, name):
    """Under another name, because a person may still be able to read it."""
    stem, end = os.path.splitext(name)
    for path in (f"{folder}/{name}", f"{folder}/{name}.new"):
        if os.path.exists(path):
            free = next(f for n in itertools.count(1) if not os.path.exists(f := f"{folder}/{stem}.damaged-{n}{end}"))
            os.rename(path, free)
    sync_folder(folder)


def scrub(path):
    """What a file had stays on the stick until something else is at its place. The memory of a stick can
    still keep an old copy, so the page also says to revoke a key."""
    with contextlib.suppress(FileNotFoundError), open(path, "r+b") as file:
        file.write(b" " * os.path.getsize(path))
        file.flush()
        os.fsync(file.fileno())


def write(folder, name, text, secret=False):
    """FAT has no safe way to replace a file. So the new one is complete on the disk before the old one goes,
    and read_json() takes the new one when the old one is gone."""
    with contextlib.suppress(OSError, ValueError), open(f"{folder}/{name}", encoding="utf-8") as file:
        if file.read() == text:
            return
    os.makedirs(folder, exist_ok=True)
    new = f"{folder}/{name}.new"
    with open(new, "w", encoding="utf-8") as file:
        file.write(text)
        file.flush()
        os.fsync(file.fileno())
    sync_folder(folder)
    if secret:
        scrub(f"{folder}/{name}")
    os.replace(new, f"{folder}/{name}")
    sync_folder(folder)


def sync_folder(folder):
    fd = os.open(folder, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def dump(value):
    return json.dumps(value, indent=2, ensure_ascii=False) + "\n"


class Stick:
    """The folder agos/ on the stick. `mount` gives the folder of the partition, read-only or not."""

    def __init__(self, mount):
        self.mount = mount

    def load(self, known):
        """The answers, the names in use, the secrets, the keys, and why the answers cannot be used."""
        result = {"answers": None, "machines": [], "secrets": {}, "keys": [], "problem": None, "writable": False, "damaged": False}
        try:
            with self.mount(False) as root:
                folder = f"{root}/agos"
                result["writable"] = True
                result["keys"] = pub_files(root) + pub_files(folder)
                try:
                    secrets = read_json(folder, "secrets.json")
                    result["secrets"] = secrets if isinstance(secrets, dict) else {}
                except Bad:
                    pass  # The page asks for what is missing.
                try:
                    answers = read_json(folder, "answers.json")
                    if answers is not None:
                        result["answers"] = check(answers, known)
                except Bad as error:
                    result["problem"] = f"answers.json on the stick: {error}"
                try:
                    result["machines"] = read_machines(folder)
                except Bad as error:
                    result["damaged"] = True
                    result["problem"] = f"machines.json on the stick: {error}, so give this machine a name that no other one has"
        except OSError as error:
            result["problem"] = f"The stick cannot keep a configuration: {error}"
        return result

    def installed(self, machine):
        """Remembers the name of a machine, so that no other one gets it."""
        with self.mount(True) as root:
            folder = f"{root}/agos"
            try:
                old = read_machines(folder)
            except Bad:
                keep_damaged(folder, "machines.json")
                old = []
            rest = [m for m in old if m["name"] != machine["name"]]
            write(folder, "machines.json", dump({"version": 1, "machines": [*rest, machine]}))

    def save(self, answers, secrets):
        """With secrets None, none stay on the stick."""
        with self.mount(True) as root:
            folder = f"{root}/agos"
            if secrets:
                write(folder, "secrets.json", dump(secrets), secret=True)
            else:
                for name in ("secrets.json", "secrets.json.new"):
                    scrub(f"{folder}/{name}")
                    with contextlib.suppress(FileNotFoundError):
                        os.unlink(f"{folder}/{name}")
            write(folder, "answers.json", dump(answers))

    def log(self, text):
        with self.mount(True) as root:
            write(f"{root}/agos", "install.log", text)


def pub_files(folder):
    """Public keys that the owner has put on the stick."""
    found = []
    for name in sorted(os.listdir(folder)) if os.path.isdir(folder) else []:
        # A Mac adds files that start with a dot.
        if name.endswith(".pub") and not name.startswith("."):
            with contextlib.suppress(OSError, UnicodeDecodeError), open(f"{folder}/{name}") as file:
                for line in file.read(65536).splitlines():
                    with contextlib.suppress(Bad):
                        found.append({"file": name, "key": check_key(line)})
    return found


def partition(label="AGOS-STICK"):
    """Its device on the stick that this machine started from, and not on another stick."""
    source = subprocess.run(["findmnt", "-no", "SOURCE", "/iso"], capture_output=True, text=True).stdout.strip()
    if not source:
        return None
    parent = subprocess.run(["lsblk", "-no", "PKNAME", source], capture_output=True, text=True).stdout.split()
    disk = f"/dev/{parent[0]}" if parent else source
    out = subprocess.run(["lsblk", "-nrpo", "NAME,LABEL", disk], capture_output=True, text=True).stdout
    return next((line.split()[0] for line in out.splitlines() if line.split()[1:] == [label]), None)


@contextlib.contextmanager
def mounted(writable):
    """Only for a moment, so that nothing is open when somebody pulls the stick out."""
    device = partition()
    if not device:
        raise OSError("it has no partition with the name AGOS-STICK")
    root = tempfile.mkdtemp(prefix="agos-stick-", dir="/run")
    options = "utf8,umask=0077," + ("rw" if writable else "ro")
    try:
        done = subprocess.run(["mount", "-t", "vfat", "-o", options, device, root], capture_output=True, text=True)
        if done.returncode:
            raise OSError(done.stderr.strip() or "it cannot be opened")
        try:
            yield root
        finally:
            subprocess.run(["umount", root], check=True)
    finally:
        os.rmdir(root)
