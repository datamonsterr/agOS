"""Check or reconcile all links in one process, under a lock on the agent's home."""
import errno
import fcntl
import os
import pwd
import stat
import sys


if os.geteuid() == 0:
    os.execv(RUNUSER, ["runuser", "-u", "agent", "--", *sys.argv])
if pwd.getpwuid(os.geteuid()).pw_name != "agent":
    print("agos-home: run as agent", file=sys.stderr)
    sys.exit(2)
if len(sys.argv) != 3 or sys.argv[1] not in ("link", "check"):
    print("usage: agos-home check|link SYSTEM", file=sys.stderr)
    sys.exit(2)

directory = ".local/state/agos"
state = directory + "/home"
settings = directory + "/settings"
live = "/run/current-system/home/files/"
header = "# agos-home\n"
check = sys.argv[1] == "check"
pending = failed = False


def files(folder, prefix=""):
    with os.scandir(folder) as entries:
        for entry in entries:
            name = prefix + entry.name
            if entry.is_dir(follow_symlinks=False):
                yield from files(entry.path, name + "/")
            elif entry.is_file(follow_symlinks=False):
                yield name


def names():
    # Boot and an apply can race. Resolve /run/current-system only after taking the lock.
    os.chdir(sys.argv[2])
    if os.path.isfile("agos/home"):
        with open("agos/home", newline="") as f:
            return set(f.read().split("\n")) - {""}
    # A system made before Compose added the list still has the files.
    return set(files("home/files")) if os.path.isdir("home/files") else set()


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
    sys.exit((3 if check else 1) if wanted or os.path.isdir(merge_root) else 0)


def existing_parent(path):
    folder = "."
    for p in parents(path):
        if kind(p) != "folder":
            break
        folder = p
    return folder


def settle(paths):
    # Include removals from an interrupted attempt. A filesystem-wide sync waits for every agent.
    folders = {existing_parent(p.rstrip("/")) for p in paths}
    for folder in sorted(folders, key=len, reverse=True):
        fd = os.open(folder, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)


def discard_stages():
    # Only a finished list can have a name. A cut before the first rename leaves no state file.
    if kind(directory) == "folder":
        with os.scandir(directory) as entries:
            for e in entries:
                if e.name == f"home.new-{e.inode()}" and e.is_file(follow_symlinks=False):
                    with open(e.path, "rb") as f:
                        if f.readline() == header.encode():
                            os.unlink(e.path)


def save_list(path, text):
    os.makedirs(directory, exist_ok=True)
    # The kernel drops an unfinished write on close, even after a cut. linkat creates the
    # staging name exclusively and never follows an existing symlink at the destination.
    with open(os.open(directory, os.O_TMPFILE | os.O_WRONLY, 0o600), "w") as f:
        f.write(text)
        f.flush()
        fd = f.fileno()
        os.fsync(fd)
        name = f"home.new-{os.fstat(fd).st_ino}" if path == state else "settings.new"
        folder = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.link(f"/proc/self/fd/{fd}", name, dst_dir_fd=folder)
        finally:
            os.close(folder)
        try:
            os.replace(directory + "/" + name, path)
        except OSError:
            discard_stages()
            raise


def save(paths):
    save_list(state, header + "\n".join(sorted(paths)) + "\n")
    settle([state, *parents(state)] if not old else [state])


def gives_way(path):
    k = kind(path)
    if k == "folder":
        return path + "/" in old and all(gives_way(path + "/" + name) for name in os.listdir(path))
    # A cut between rename and unlink leaves a link we can finish removing.
    if k == "other" and os.path.islink(path):
        target = os.readlink(path)
        name = target.removeprefix(live)
        return target.startswith(live) and name in old and path == beside(name, old)
    return k is None or (k == "link" and path in old)


def beside(path, layout):
    tmp = path
    while True:
        tmp += ".agos-old"
        # A valid name can already use all 255 bytes of one component.
        if len(os.fsencode(os.path.basename(tmp))) > 255:
            from hashlib import sha256
            tmp = os.path.join(os.path.dirname(path), "agos-old-" + sha256(os.fsencode(tmp)).hexdigest())
        if tmp not in layout and tmp + "/" not in layout:
            return tmp


def take(path, tmp):
    # Stay on the same mount. Linux can refuse a collision even if it happened just now.
    import ctypes
    at_cwd, no_replace = -100, 1
    rename = ctypes.CDLL(None, use_errno=True).renameat2
    if rename(at_cwd, os.fsencode(path), at_cwd, os.fsencode(tmp), no_replace):
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), tmp)
    # An editor may have saved a file in place of the link since we looked.
    if kind(tmp, path) != "link":
        # A second save must survive as well.
        os.link(tmp, path, follow_symlinks=False)
    os.unlink(tmp)


def interrupted(path):
    if path.endswith("/") or obstruction(path):
        return
    tmp = beside(path, old)
    if kind(tmp, path) == "link":
        os.unlink(tmp)
    elif path in wanted and kind(path) is None and kind(tmp):
        warn(f"Check ~/{tmp} for a file saved during the removal of ~/{path}")


def writable(path):
    folder = existing_parent(path)
    if not os.access(folder, os.R_OK | os.W_OK | os.X_OK):
        warn(f"~/{folder} is not writable for agent. Correct its owner or mode and run agos apply again for ~/{path}")


def remove(item):
    path = item.rstrip("/")
    bad = obstruction(path)
    if bad:
        if not check and os.path.islink(bad) and kind(bad) != "link":
            warn(f"Move ~/{bad} aside and run agos apply again to remove ~/{path}")
    elif item.endswith("/"):
        if kind(path) == "folder":
            if check:
                return writable(path)
            try:
                os.rmdir(path)
            except OSError as e:
                if e.errno != errno.ENOTEMPTY:
                    raise
    else:
        tmp = beside(path, journal)
        if kind(tmp, path) in ("other", "folder"):
            raise FileExistsError(errno.EEXIST, "move this file aside", tmp)
        if kind(path) == "link":
            if check:
                return writable(path)
            take(path, tmp)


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
            if not check or not isinstance(e, (PermissionError, FileExistsError)):
                failed = True


def blocked_link(path, obstacle):
    if any(p == obstacle or p.startswith(obstacle + "/") for p in managed):
        warn(f"First apply the profile without ~/{obstacle} to restore your settings. "
             f"Move any remaining files aside before linking ~/{path}")
    else:
        warn(f"Move ~/{obstacle} aside or remove ~/{path} from the home profile, then run agos apply again")


def plan(path):
    # Trailing slashes mark only folders we create. Never take over an existing empty one.
    missing = False
    for folder in parents(path):
        k = None if missing else kind(folder)
        if k == "other" or (k == "link" and folder not in old):
            if check:
                blocked_link(path, folder)
            return
        missing = k != "folder"
        if missing or folder + "/" in old:
            desired.add(folder + "/")
    if check and (missing or kind(path) != "link"):
        if missing or gives_way(path):
            writable(path)
        else:
            blocked_link(path, path)


def plain(path):
    bad = obstruction(path)
    if bad:
        if check and bad in old and kind(bad) == "link":
            return None
        raise ValueError(f"~/{bad} is not a folder")
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        return None
    if not stat.S_ISREG(info.st_mode):
        if check and gives_way(path):
            return None
        raise ValueError(f"~/{path} is not a plain file")
    return info


def stamp(info):
    if info:
        return [info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns]


def can_write(path, tmp, interrupted=False):
    folder = existing_parent(path)
    if not os.access(folder, os.R_OK | os.W_OK | os.X_OK):
        raise PermissionError(errno.EACCES, "folder is not writable for agent", folder)
    if plain(path) and not os.access(path, os.W_OK):
        raise PermissionError(errno.EACCES, "file is not writable for agent", path)
    if plain(tmp) and not interrupted:
        raise FileExistsError(errno.EEXIST, "is in the way", tmp)


def stage(path, tmp, text, mode):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
        f.flush()
        os.fchmod(f.fileno(), mode)
        os.fsync(f.fileno())


def record(saved, writing):
    import json
    created = [p for p in parents(settings) if not kind(p)]
    if saved or writing:
        save_list(settings, json.dumps({"agos-settings": saved, "writing": writing}))
    else:
        os.unlink(settings)
    settle([settings, *created])


def remember(saved, path, entry):
    if entry is None:
        saved.pop(path, None)
    else:
        saved[path] = entry


def previous():
    import json
    saved, writing = {}, {}
    if plain(settings):
        with open(settings, encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict) or not all(isinstance(data.get(k), dict) for k in ("agos-settings", "writing")):
            raise ValueError("expected the agOS settings list")
        saved, writing = data["agos-settings"], data["writing"]
        for path in saved.keys() | writing.keys():
            if any(part in ("", ".", "..") for part in path.split("/")):
                raise ValueError("invalid path in settings list")
        # A program save after a cut looks just like our rename. Keep both sets of
        # keys, newest first, until we can restore the ones that are still ours.
        for path, entry in writing.items():
            if entry is not None:
                saved[path] = [*entry, *saved.get(path, [])[1:]]
        for entry in saved.values():
            created, *owned = entry
            if not isinstance(created, bool) or not owned or not all(isinstance(o, str) for o in owned):
                raise ValueError("invalid entry in settings list")
    if writing and not check:
        for path in writing:
            tmp = path + ".agos-new"
            if plain(tmp):
                os.unlink(tmp)
        settle(writing)
    tmp = settings + ".new"
    info = plain(tmp)
    if info:
        with open(tmp, "rb") as f:
            prefix = b'{"agos-settings":'
            if stat.S_IMODE(info.st_mode) != 0o600 or f.read(len(prefix)) != prefix:
                raise ValueError(f"~/{tmp} is in the way")
        if not check:
            os.unlink(tmp)
    return saved, writing


def combine(proc, current, ours, owned):
    import json
    request = dict(current=current, ours=ours, owned=owned)
    proc.stdin.write(json.dumps(request, ensure_ascii=False) + "\n")
    proc.stdin.flush()
    reply = proc.stdout.readline()
    if not reply:
        raise OSError("compose merge stopped")
    result = json.loads(reply)
    if result is None:
        raise ValueError("expected a JSON object with unique keys. JSON comments and trailing commas are not supported")
    return result


def merge(proc, path, active, saved):
    info = plain(path)
    if info:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, encoding="utf-8", newline="") as f:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                raise ValueError("expected a plain file")
            current = f.read()
    else:
        current = "{}"
    ours = "{}"
    if active:
        with open(merge_root + "/" + path, encoding="utf-8") as f:
            ours = f.read()
    created, *owned = saved.get(path, (False, ""))
    restored = current
    for newer in owned[:-1]:
        restored = combine(proc, restored, "{}", newer)["text"]
    result = combine(proc, restored, ours, owned[-1])
    entry = [created or not info, result["owned"]] if active else None
    text = result["text"]
    if not active and (not info or (created and text == "{}")):
        text = None
    if text == (current if info else None) and entry == saved.get(path):
        return None
    return info, text, entry


def publish(path, info, text):
    tmp = path + ".agos-new"
    if text is not None:
        stage(path, tmp, text, stat.S_IMODE(info.st_mode) if info else 0o600)
    # The program may have saved its own copy while compose was running.
    try:
        unchanged = stamp(plain(path)) == stamp(info)
    except ValueError:
        unchanged = False
    if not unchanged:
        if text is not None:
            os.unlink(tmp)
        return False
    if text is not None:
        os.replace(tmp, path)
    elif info:
        os.unlink(path)
    return True


def notice(message):
    # Apply already reported it in check. Output from link would mark the switch unfinished.
    if check or not os.environ.get("AGOS_REPAIR_HOME"):
        print(f"agos-home: {message}", file=sys.stderr)


def settings_changes(proc, todo, active, saved, writing):
    changes = {}

    def plan_setting(path):
        try:
            change = merge(proc, path, path in active, saved)
            if change:
                can_write(path, path + ".agos-new", path in writing)
                changes[path] = change
        except (ValueError, PermissionError, FileExistsError) as e:
            message = f"~/{path}: {e}. Fix the file and run agos apply again"
            if path not in active:
                message += f". Deleting ~/{settings} stops retries but discards the old values for all merged files"
            if path in saved:
                notice(message)
            else:
                warn(message)

    each(sorted(todo), plan_setting)
    return changes


def merge_settings(path):
    if not os.path.isdir(merge_root) and not kind(settings) and not kind(settings + ".new"):
        return
    import subprocess
    active = {os.path.relpath(os.path.join(folder, name), merge_root)
              for folder, _, names in os.walk(merge_root) for name in names}
    try:
        saved, writing = previous()
    except (ValueError, TypeError) as e:
        message = f"Check ~/{path} and run agos apply again. {e}"
        if active:
            warn(message)
        else:
            notice(message)
        return
    todo = active | saved.keys()
    if check:
        managed.update(saved)
    if todo or writing:
        can_write(path, path + ".new", True)
    if not todo:
        if writing and not check:
            record(saved, {})
        return
    # At check time the running release may not know the merge command yet.
    with subprocess.Popen([system + "/agos/compose", "merge"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True, encoding="utf-8") as proc:
        for _ in range(5):
            changes = settings_changes(proc, todo, active, saved, writing)
            if check:
                break
            if not changes:
                if writing:
                    record(saved, {})
                break
            # Save both lists before the first rename, shorten only after the last is durable.
            writing = {p: entry for p, (_, _, entry) in changes.items()}
            record(saved, writing)
            todo = set()
            touched = set()
            for path, (info, text, entry) in changes.items():
                if text is not None:
                    touched.update(p for p in parents(path) if not kind(p))
                if publish(path, info, text):
                    if info or text is not None:
                        touched.add(path)
                    remember(saved, path, entry)
                else:
                    todo.add(path)
            settle(touched)
            record(saved, {})
            writing = {}
            if not todo:
                break
        else:
            for path in todo:
                warn(f"~/{path} keeps changing. Close the program and run agos apply again")
    if proc.returncode:
        raise OSError("compose merge failed")


try:
    home = os.open(os.environ["HOME"], os.O_DIRECTORY)
    fcntl.flock(home, fcntl.LOCK_EX)
    wanted = names()
    system = os.getcwd()
    merge_root = os.path.join(system, "home/merge")
    os.fchdir(home)
    old = load()
    for name in wanted | {p.removesuffix("/") for p in old}:
        if "\0" in name or any(part in ("", ".", "..") for part in name.split("/")):
            sys.exit("agos-home: invalid path in the list of home links. Check the profile and ~/" + state)
    if not check:
        discard_stages()
        each(old, interrupted)
    desired = wanted.copy()
    if check:
        managed = set()
        each([settings], merge_settings)
    each(sorted(wanted), plan)
    journal = old | desired
    removed = sorted(old - desired, reverse=True)
    if check:
        each(removed, remove)
        if old != desired:
            writable(state)
        # Only a local obstruction is a reason for the updater to retry this release.
        sys.exit(1 if failed else 3 if pending else 0)
    # A restart must know both layouts before a link moves. Children go before their folders.
    if journal != old:
        save(journal)
    each(removed, remove)
    each([settings], merge_settings)
    each(sorted(wanted), add)
    if journal != desired and not pending:
        # The journal repairs missing additions at boot. Removals must reach disk before we forget them.
        settle(removed)
        save(desired)
    sys.exit(int(failed))
except OSError as e:
    sys.exit(f"agos-home: {e}. Correct the error and run agos apply again")
