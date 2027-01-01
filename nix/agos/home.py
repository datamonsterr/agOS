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


def check_start():
    import json
    import subprocess
    with open("home/shell/start.json", "rb") as f:
        starts = f.read()
    current = "/run/current-system/home/shell/start.json"
    if os.path.isfile(current):
        with open(current, "rb") as f:
            if starts == f.read():
                return
    parsers = {
        "Bash": ["sw/bin/bash", "--norc", "-n"],
        "Zsh": ["tools/bin/zsh", "-fn"],
        "Fish": ["tools/bin/fish", "--no-config", "-n"],
    }
    bad = False
    for i, start in enumerate(json.loads(starts)):
        shell = start["shell"]
        result = subprocess.run(parsers[shell], input=start["text"].encode(), stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, env={"HOME": os.environ["HOME"], "PATH": "/run/current-system/sw/bin"})
        if result.returncode or result.stdout:
            print(f"agos-home: check shell.start[{i}] for {shell}. {result.stdout.decode(errors='replace').strip()}",
                  file=sys.stderr)
            bad = True
    if bad:
        sys.exit(1)


def warn(message):
    global pending
    pending = True
    print(f"agos-home: {message}", file=sys.stderr)


def kind(path, name=None):
    try:
        info = os.lstat(path)
    except (FileNotFoundError, NotADirectoryError):
        return None
    mode = info.st_mode
    if stat.S_ISDIR(mode):
        return "folder"
    if stat.S_ISLNK(mode) and os.readlink(path) == live + (name or path):
        return "link"
    # Only our untouched empty file can give way to home.files, even after a rename.
    if (name or path) == ".bashrc" and stat.S_ISREG(mode) and not info.st_size:
        if "user.agos-" + stage_id(info) in os.listxattr(path, follow_symlinks=False):
            return "empty"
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


def stage_id(info):
    # After a collision the next attempt can get the very same inode. A hard
    # link changes ctime, but leaves the size and the time of the write intact.
    return f"{info.st_ino}-{info.st_size}-{info.st_mtime_ns}"


def discard_stages():
    # Only a finished list can have a name. A cut before the first rename leaves no state file.
    if kind(directory) == "folder":
        with os.scandir(directory) as entries:
            for e in entries:
                if not e.name.startswith(("home.new-", "settings.new-")) or not e.is_file(follow_symlinks=False):
                    continue
                suffix = ".new-" + stage_id(e.stat(follow_symlinks=False))
                if e.name in ("home" + suffix, f"home.new-{e.inode()}"):
                    prefix = header.encode()
                elif e.name == "settings" + suffix:
                    prefix = b'{"agos-settings":'
                else:
                    continue
                with open(e.path, "rb") as f:
                    if f.read(len(prefix)) == prefix:
                        os.unlink(e.path)


def stage(folder, text, mode=0o600):
    # The kernel drops an unfinished write on close, even after a cut.
    os.makedirs(folder, exist_ok=True)
    f = open(os.open(folder, os.O_TMPFILE | os.O_WRONLY, 0o600), "w", encoding="utf-8")
    try:
        f.write(text)
        f.flush()
        os.fchmod(f.fileno(), mode)
        os.fsync(f.fileno())
        return f
    except OSError:
        f.close()
        raise


def save_list(path, text):
    with stage(directory, text) as f:
        fd = f.fileno()
        name = f"{os.path.basename(path)}.new-{stage_id(os.fstat(fd))}"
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
    return k in (None, "empty") or (k == "link" and path in old)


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
    if kind(tmp, path) not in ("link", "empty"):
        # A second save must survive as well.
        os.link(tmp, path, follow_symlinks=False)
    os.unlink(tmp)


def interrupted(path):
    if path.endswith("/") or obstruction(path):
        return
    tmp = beside(path, old)
    if kind(tmp, path) in ("link", "empty"):
        os.unlink(tmp)
    elif path in wanted and kind(path) is None and kind(tmp):
        warn(f"Check ~/{tmp} for a file saved during the removal of ~/{path}")


def writable(path, info=None):
    folder = existing_parent(path)
    if not os.access(folder, os.R_OK | os.W_OK | os.X_OK):
        raise PermissionError(errno.EACCES, "folder is not writable for agent", folder)
    if info and not os.access(path, os.W_OK):
        raise PermissionError(errno.EACCES, "file is not writable for agent", path)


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
    if k == "empty":
        take(path, beside(path, journal))
        k = kind(path)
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
    link = path in wanted
    missing = False
    for folder in parents(path):
        try:
            k = None if missing else kind(folder)
        except PermissionError:
            if link:
                raise
            # The merge reports inaccessible settings, including ones it will retry.
            return
        if k in ("other", "empty") or (k == "link" and folder not in old):
            if check and link:
                blocked_link(path, folder)
            return
        # Do not look through a link we are about to replace, even if its target has this subtree.
        missing = k != "folder"
        if missing or folder + "/" in old:
            desired.add(folder + "/")
    if check and link and (missing or kind(path) != "link"):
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


def record(saved, writing):
    import json
    # Staging a file under .local can already have made a parent of our first list.
    created = [] if kind(settings) else parents(settings)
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
        for entry in saved.values():
            created, *owned = entry
            if not isinstance(created, bool) or not owned or not all(isinstance(o, str) for o in owned):
                raise ValueError("invalid entry in settings list")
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


def publish(path, info, fd):
    tmp = path + ".agos-new"
    if fd is not None:
        os.link(f"/proc/self/fd/{fd}", tmp, dst_dir_fd=home)
    # The program may have saved its own copy while compose was running.
    try:
        unchanged = stamp(plain(path)) == stamp(info)
    except ValueError:
        unchanged = False
    if not unchanged:
        if fd is not None:
            os.unlink(tmp)
        return False
    if fd is not None:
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
            tmp = path + ".agos-new"
            # A program can win the race to the temporary name, or edit it
            # after a cut. Only remove the file we actually staged.
            if path in writing and not check:
                info = plain(tmp)
                if info and stage_id(info) == writing[path]:
                    os.unlink(tmp)
                settle([path])
                del writing[path]
            change = merge(proc, path, path in active, saved)
            if change:
                writable(path, change[0])
                info = plain(tmp)
                if info and stage_id(info) != writing.get(path):
                    raise FileExistsError(errno.EEXIST, "is in the way", tmp)
                changes[path] = change
        except (ValueError, PermissionError, FileExistsError) as e:
            message = f"~/{path}: {e}. Fix the file and run agos apply again"
            if path not in active:
                message += f". Deleting ~/{settings} stops retries but discards the old values for all merged files"
            if path in saved:
                # Keep the folders until we can restore this setting, even if it left the profile.
                desired.update(p + "/" for p in parents(path) if p + "/" in old)
                notice(message)
            else:
                warn(message)

    each(sorted(todo), plan_setting)
    return changes


def publish_settings(changes, saved, writing):
    from contextlib import ExitStack
    # A program save after a cut looks just like our rename. Record both sets
    # of keys, newest first. The temporary file's ID is only for cleanup.
    journal, staged = saved.copy(), writing.copy()
    files, touched, retry = {}, set(), set()
    with ExitStack() as stack:
        for path, (info, text, entry) in changes:
            if entry is not None:
                journal[path] = [*entry, *saved.get(path, [])[1:]]
            staged[path] = None
            if text is not None:
                touched.update(p for p in parents(path) if not kind(p))
                mode = stat.S_IMODE(info.st_mode) if info else 0o600
                f = stack.enter_context(stage(os.path.dirname(path) or ".", text, mode))
                files[path] = f.fileno()
                staged[path] = stage_id(os.fstat(f.fileno()))
        record(journal, staged)
        for path, (info, text, entry) in changes:
            if publish(path, info, files.get(path)):
                if info or text is not None:
                    touched.add(path)
                remember(saved, path, entry)
            else:
                retry.add(path)
    settle(touched)
    record(saved, writing)
    return retry


def merge_settings(path):
    if not active and not kind(settings):
        return
    import subprocess
    from itertools import batched
    try:
        saved, writing = previous()
    except (ValueError, TypeError) as e:
        message = f"Check ~/{path} and run agos apply again. {e}"
        if active:
            warn(message)
        else:
            notice(message)
        return
    todo = active | saved.keys() | writing.keys()
    if check:
        managed.update(saved)
    if not todo:
        return
    writable(path, plain(path))
    # At check time the running release may not know the merge command yet.
    with subprocess.Popen([system + "/agos/compose", "merge"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, text=True, encoding="utf-8") as proc:
        for _ in range(5):
            interrupted = bool(writing)
            changes = settings_changes(proc, todo, active, saved, writing)
            if check:
                break
            if not changes:
                if interrupted:
                    record(saved, writing)
                break
            # Keep one compose process but bound the number of open temporary files.
            todo = set()
            for batch in batched(changes.items(), 64):
                todo.update(publish_settings(batch, saved, writing))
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
    if check and os.path.isfile("home/shell/start.json"):
        check_start()
    merge_root = os.path.join(system, "home/merge")
    active = set(files(merge_root)) if os.path.isdir(merge_root) else set()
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
    each(sorted(wanted | active), plan)
    journal = old | desired
    removed = sorted(old - desired, reverse=True)
    if check:
        each(removed, remove)
        if old != desired:
            each([state], writable)
        # Only a local obstruction is a reason for the updater to retry this release.
        sys.exit(1 if failed else 3 if pending else 0)
    # A restart must know both layouts before a link moves. Children go before their folders.
    if journal != old:
        save(journal)
    # Only folders in the way of a new setting must go before the merge.
    # Leave the rest until the last setting inside them has been restored.
    later = {p for p in removed if p.endswith("/") and active.isdisjoint(parents(p))}
    each((p for p in removed if p not in later), remove)
    each([settings], merge_settings)
    each(sorted(later - desired, reverse=True), remove)
    each(sorted(wanted), add)
    # Claude Code takes a Bash snapshot only when this file exists. Never replace a user's file or link.
    if os.path.isdir(os.path.join(system, "home/shell/rc")):
        try:
            with open(".bashrc", "x") as rc:
                os.setxattr(rc.fileno(), "user.agos-" + stage_id(os.fstat(rc.fileno())), b"")
        except FileExistsError:
            pass
    if journal != desired and not pending:
        # The journal repairs missing additions at boot. Removals must reach disk before we forget them.
        settle(old - desired)
        save(desired)
    sys.exit(int(failed))
except OSError as e:
    sys.exit(f"agos-home: {e}. Correct the error and run agos apply again")
