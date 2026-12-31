"""Reconcile all links in one process. The caller holds a lock on the home folder."""
import errno
import os
import stat
import sys


directory = ".local/state/agos"
state = directory + "/home"
live = "/run/current-system/home/files/"
header = "# agos-home\n"
check = sys.argv[1] == "check"
wanted = set(sys.stdin.read().split("\n")) - {""}
pending = failed = False


def warn(message):
    global pending
    pending = True
    print(f"agos-home: {message}", file=sys.stderr)


def kind(path, name=None):
    try:
        mode = os.lstat(path).st_mode
    except (FileNotFoundError, NotADirectoryError):
        return None
    if stat.S_ISDIR(mode):
        return "folder"
    if stat.S_ISLNK(mode) and os.readlink(path) == live + (name or path):
        return "link"
    return "other"


def parents(path):
    return [path[:i] for i, c in enumerate(path) if c == "/"]


def obstruction(path):
    return next((p for p in parents(path) if kind(p) not in (None, "folder")), None)


def load():
    bad = state
    try:
        bad = obstruction(state)
        if not bad and stat.S_ISREG(os.lstat(state).st_mode):
            with open(state, newline="") as f:
                if f.readline() == header:
                    return set(f.read().split("\n")) - {""}
    except FileNotFoundError:
        return set()
    except (PermissionError, UnicodeError):
        pass
    warn(f"Move ~/{bad or state} aside so agOS can keep its list of home links, then run agos apply again")
    sys.exit((3 if check else 1) if wanted else 0)


def save(paths):
    os.makedirs(directory, exist_ok=True)
    tmp = state + "." + os.urandom(8).hex()
    with open(tmp, "x") as f:
        f.write(header + "\n".join(sorted(paths)) + "\n")
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, state)
    sync()


def sync():
    import subprocess
    if subprocess.call(["sync", "-f", "."]):
        sys.exit("agos-home: could not save the home changes to disk. Check the disk and run agos apply again")


def gives_way(path):
    k = kind(path)
    if k == "folder":
        return path + "/" in old and all(gives_way(path + "/" + name) for name in os.listdir(path))
    return k is None or (k == "link" and path in old)


def take(path):
    # An editor can replace the link after we looked. Inspect what we actually took away.
    tmp = f"{state}.take-{os.lstat(path).st_ino}." + os.urandom(8).hex()
    with open(tmp, "x"):
        os.replace(path, tmp)
    if kind(tmp, path) != "link":
        # A second save must survive as well.
        os.link(tmp, path, follow_symlinks=False)
    os.unlink(tmp)


def interrupted():
    # A cut after the rename can leave the link here. A saved file has another inode.
    targets = {live + name for name in old}
    with os.scandir(directory) as entries:
        for e in entries:
            if e.path.startswith(f"{state}.take-{e.inode()}.") and e.is_symlink() and os.readlink(e.path) in targets:
                os.unlink(e.path)


def remove(item):
    path = item.rstrip("/")
    bad = obstruction(path)
    if bad:
        if kind(bad) != "link":
            warn(f"Move ~/{bad} aside and run agos apply again to remove ~/{path}")
    elif item.endswith("/"):
        if kind(path) == "folder":
            try:
                os.rmdir(path)
            except OSError as e:
                if e.errno != errno.ENOTEMPTY:
                    raise
    elif kind(path) == "link":
        take(path)


def add(path):
    bad = obstruction(path)
    k = None if bad else kind(path)
    if bad or k in ("other", "folder"):
        warn(f"Move ~/{bad or path} aside and run agos apply again to link ~/{path}")
    elif k is None:
        os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
        os.symlink(live + path, path)


def each(paths, action):
    global failed
    for path in paths:
        try:
            action(path)
        except OSError as e:
            warn(f"~/{path}: {e}. Correct the error and run agos apply again")
            failed = True


def plan(path):
    # Trailing slashes mark only folders we create. Never take over an existing empty one.
    missing = False
    for folder in parents(path):
        k = None if missing else kind(folder)
        if k == "other" or (k == "link" and folder not in old):
            warn(f"Move ~/{folder} aside and run agos apply again to link ~/{path}")
            return
        missing = k != "folder"
        if missing or folder + "/" in old:
            desired.add(folder + "/")
    if check and not missing and kind(path) != "link" and not gives_way(path):
        warn(f"Move ~/{path} aside or remove it from the home profile, then run agos apply again")


try:
    old = load()
    desired = wanted.copy()
    each(sorted(wanted), plan)
    if check:
        # Only a local obstruction is a reason for the updater to retry this release.
        sys.exit(1 if failed else 3 if pending else 0)
    if old:
        interrupted()
    # A restart must know both layouts before a link moves. Children go before their folders.
    journal = old | desired
    if journal != old:
        save(journal)
    each(sorted(old - desired, reverse=True), remove)
    each(sorted(wanted), add)
    if journal != desired and not pending:
        sync()
        save(desired)
    sys.exit(int(failed))
except OSError as e:
    sys.exit(f"agos-home: {e}. Correct the error and run agos apply again")
