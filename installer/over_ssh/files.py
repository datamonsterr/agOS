"""Which file goes where. The plan asks this on the running old Linux, and the installer on its frozen disk."""

import collections
from fnmatch import fnmatchcase
import os
import stat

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


class Rules:
    def __init__(self, rules, home):
        """`home` is the old home folder, such as /home/dat."""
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
        # What is in a folder that travels in memory stays together: GOAT and its worktrees, for example.
        return self.names.get(name, above) if inside and above == "home" else above


def walk(root, rules, devices=None, skip=OURS):
    """Gives (action, path, lstat) for everything below `root`, by its path on the old Linux. It stays on
    the file systems in `devices`. A folder comes before what is in it."""
    if devices is None:
        devices = {os.lstat(root or "/").st_dev}

    def rescued(path):
        """Work is never lost because of the folder that it is in."""
        return "home" if path.startswith(rules.home + "/") else "kept"

    def visit(folder, action, inside, checkout):
        try:
            entries = sorted(os.scandir(root + folder or "/"), key=lambda e: e.name)
        except (FileNotFoundError, NotADirectoryError):
            return  # It went away, on a running system.
        names = {e.name for e in entries}
        if ".git" in names or {"HEAD", "objects", "refs"} <= names:
            checkout = True
        if checkout and action in ("again", "gone"):
            action = rescued(folder + "/")
        if inside and action == "home" and not checkout and "CACHEDIR.TAG" in names and is_cache(root + folder):
            action = rules.names.get("CACHEDIR.TAG", action)
        for entry in entries:
            path = f"{folder}/{entry.name}"
            if path in skip:
                continue
            try:
                info = entry.stat(follow_symlinks=False)
            except FileNotFoundError:
                continue
            here = rules.action(path, entry.name, action, inside)
            if here in ("again", "gone") and (checkout or entry.name == ".env" or entry.name.startswith(".env.")):
                here = rescued(path)
            if stat.S_ISDIR(info.st_mode):
                if info.st_dev not in devices:
                    continue
                yield here, path, info
                yield from visit(path, here, inside or path == rules.home, checkout)
            elif not stat.S_ISSOCK(info.st_mode):
                yield here, path, info

    yield from visit("", "kept", False, False)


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
