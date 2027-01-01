"""Which file goes where. The plan asks this on the running old Linux, and the installer on its frozen disk."""

import bisect
import collections
from fnmatch import fnmatchcase
import os
import stat
import struct

SIGNATURE = b"Signature: 8a477f597d28d172789f06886806bc55"
ACTIONS = ("first", "home", "again", "kept", "gone")
# Our own files, from an earlier try.
OURS = ("/.agos-remote", "/boot/agos-remote")


def parse(text):
    return [tuple(line.split("\t")) for line in text.splitlines() if line and not line.startswith("#")]


def is_cache(folder):
    """A link, a pipe or a file that only has the right name does not count."""
    path = os.path.join(folder, "CACHEDIR.TAG")
    try:
        if not stat.S_ISREG(os.lstat(path).st_mode):
            return False
        with open(path, "rb") as file:
            return file.read(len(SIGNATURE)) == SIGNATURE
    except FileNotFoundError:
        return False


def index_of(top):
    """The files that Git has in the checkout `top`, as sorted bytes. `top` is (root, path on the old Linux).
    ValueError when this is not sure: then all of it counts as work."""
    root, path = top
    folder = path + "/.git"
    if os.path.isfile(root + folder):
        with open(root + folder) as file:
            words = file.read().strip()
        if not words.startswith("gitdir: "):
            raise ValueError(folder)
        # A worktree. Git writes the path as the old Linux sees it.
        folder = os.path.normpath(os.path.join(path, words[8:]))
    if not os.path.isfile(root + folder + "/HEAD"):
        raise ValueError(folder)
    try:
        with open(root + folder + "/index", "rb") as file:
            data = file.read()
    except FileNotFoundError:
        return []
    kind, version, count = struct.unpack(">4sII", data[:12])
    if kind != b"DIRC" or version not in (2, 3, 4):
        raise ValueError(folder)
    names, name, at = [], b"", 12
    for _ in range(count):
        start = at
        mode, flags = struct.unpack(">I", data[at + 24:at + 28])[0], struct.unpack(">H", data[at + 60:at + 62])[0]
        # Another kind of hash, or a folder instead of its files: read as this, the modes are not modes.
        if mode not in (0o100644, 0o100755, 0o120000, 0o160000) or flags & 0x4000 and version == 2:
            raise ValueError(folder)
        at += 64 if flags & 0x4000 else 62
        if version == 4:
            byte = data[at]
            at += 1
            cut = byte & 127
            while byte & 128:
                byte = data[at]
                at += 1
                cut = ((cut + 1) << 7) | (byte & 127)
            name = name[:len(name) - cut]
        else:
            name = b""
        end = data.index(b"\0", at)
        name += data[at:end]
        at = end + 1 if version == 4 else start + (end - start) // 8 * 8 + 8
        names.append(name)
    # What comes after them. "link" says that another file has the rest.
    while at + 8 <= len(data) - 20:
        extension, size = struct.unpack(">4sI", data[at:at + 8])
        if extension == b"link":
            raise ValueError(folder)
        at += 8 + size
    if at != len(data) - 20:
        raise ValueError(folder)
    return sorted(names)


class Rules:
    def __init__(self, rules, home):
        """`home` is the old home folder, such as /home/user."""
        self.home = home
        self.exact, self.names, self.patterns = {}, {}, []
        for action, path, reason in rules:
            if path.startswith("**/"):
                self.names[path[3:]] = action
            elif "*" in path:
                self.patterns.append((f"{home}/{path}", action))
            else:
                self.exact[path if path.startswith("/") else f"{home}/{path}"] = action
        self.exact.setdefault(home, "home")

    def action(self, path, name, above, inside):
        """`above` is what happens to the folder. The names count only below the home folder."""
        found = self.exact.get(path)
        if found:
            return found
        for pattern, action in self.patterns:
            if path.count("/") == pattern.count("/") and fnmatchcase(path, pattern):
                return action
        return self.names.get(name, above) if inside and above in ("home", "first") else above


def walk(root, rules, devices=None, skip=OURS):
    """Gives (action, path, lstat) for everything below `root`, by its path on the old Linux. It stays on
    the file systems in `devices`. A folder comes before what is in it."""
    if devices is None:
        devices = {os.lstat(root or "/").st_dev}

    indexes = {}

    def made_again(path, checkout):
        """Whether Git has nothing in this folder, so that only a program has made it."""
        if not checkout:
            return True
        if checkout not in indexes:
            try:
                indexes[checkout] = index_of((root, checkout))
            except (OSError, ValueError, IndexError, struct.error):
                indexes[checkout] = None
        names = indexes[checkout]
        if names is None:
            return False
        start = os.fsencode(path[len(checkout) + 1:]) + b"/"
        at = bisect.bisect_left(names, start)
        return at == len(names) or not names[at].startswith(start)

    def visit(folder, action, inside, checkout, work):
        """`checkout` is the Git checkout that this is in. `work` is what happens to work in here: it is never
        lost because of the folder that it is in."""
        try:
            entries = sorted(os.scandir(root + folder or "/"), key=lambda e: e.name)
        except (FileNotFoundError, NotADirectoryError):
            return  # It went away, on a running system.
        names = {e.name for e in entries}
        if ".git" in names or {"HEAD", "objects", "refs"} <= names:
            checkout = folder
        if action in ("first", "home", "kept"):
            work = action
        elif checkout:
            action = work
        if inside and action in ("first", "home") and checkout != folder and "CACHEDIR.TAG" in names and is_cache(root + folder) and made_again(folder, checkout):
            action, checkout = rules.names.get("CACHEDIR.TAG", action), None
        for entry in entries:
            path = f"{folder}/{entry.name}"
            if path in skip:
                continue
            try:
                info = entry.stat(follow_symlinks=False)
            except FileNotFoundError:
                continue
            here, below = rules.action(path, entry.name, action, inside), checkout
            if here in ("again", "gone"):
                if entry.name == ".env" or entry.name.startswith(".env."):
                    here = work
                elif checkout:
                    # Only a name such as node_modules is a sign of a program here.
                    if here == "again" and action != "again" and entry.name in rules.names and stat.S_ISDIR(info.st_mode) and made_again(path, checkout):
                        below = None
                    else:
                        here = work
                elif action == "first":
                    # Not a build: somebody has installed a provider or a plugin with it, and nothing does it again.
                    here = work if entry.name in rules.names else here
            if stat.S_ISDIR(info.st_mode):
                if info.st_dev not in devices:
                    continue
                home = path == rules.home
                yield here, path, info
                yield from visit(path, here, inside or home, below, "home" if home else work)
            elif not stat.S_ISSOCK(info.st_mode):
                yield here, path, info

    yield from visit("", "kept", False, None, "kept")


def group(action, path, rules):
    """The folder that stands for this file in the plan."""
    if path.startswith(rules.home + "/"):
        parts = path[len(rules.home) + 1:].split("/")
        return "~/" + "/".join(parts[:1])
    parts = path.split("/")
    known = [p for p, a in rules.exact.items() if a == action and p != rules.home and (path + "/").startswith(p + "/")]
    return max(known, key=len) if known else "/".join(parts[:3] if parts[1] in ("home", "var", "srv", "opt") else parts[:2])


def summarize(root, rules, devices=None):
    """{action: {folder: [bytes, files]}}. A file with two names counts once, and one with holes by its blocks."""
    found = {action: collections.defaultdict(lambda: [0, 0]) for action in ACTIONS}
    seen = set()
    for action, path, info in walk(root, rules, devices):
        if stat.S_ISDIR(info.st_mode):
            continue
        size = min(info.st_size, info.st_blocks * 512) if stat.S_ISREG(info.st_mode) else 0
        if info.st_nlink > 1:
            if (info.st_dev, info.st_ino) in seen:
                size = 0
            seen.add((info.st_dev, info.st_ino))
        total = found[action][group(action, path, rules)]
        total[0] += size
        total[1] += 1
    return found


def checkouts(root, devices):
    """Git checkouts below `root`, for file systems that are only in memory."""
    for folder, names, _ in os.walk(root):
        if ".git" in names or ".git" in _:
            yield folder
        names[:] = [n for n in names if os.lstat(os.path.join(folder, n)).st_dev in devices]
