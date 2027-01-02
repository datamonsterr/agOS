"""Check changed files before activation, or apply them after /etc and the units are in place."""
import errno
import grp
import json
import os
from pathlib import Path
import pwd
import re
import shlex
import stat
import subprocess
import sys
import time


mode, steps, target, *systems = sys.argv[1:]
new = Path(target)
old = list(dict.fromkeys(map(Path, systems)))
checking = mode == "check"
back = mode == "back"


def say(message):
    print(f"agos-files: {message}", file=sys.stderr)


def run(*args, files=()):
    result = subprocess.run(
        ["timeout", "--kill-after=1", "10", *args], stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, errors="replace",
    )
    # Some checkers warn about a line and still report success.
    warnings = [line for line in result.stdout.splitlines()
                if " style: " not in line and any(str(path) in line for path in files)]
    if result.returncode or warnings:
        reason = result.stdout.strip() or f"exit {result.returncode}"
        raise ValueError(f"{args[0]}: {reason}")
    return result.stdout


def lines(path):
    try:
        return path.read_text().splitlines()
    except FileNotFoundError:
        return []


def etc():
    for entry in lines(new / "agos/etc"):
        if " -> " in entry or " " not in entry:
            continue
        path, _, owner, group, _ = entry.split()
        try:
            pwd.getpwnam(owner)
            grp.getgrnam(group)
        except KeyError as error:
            raise ValueError(f"/etc/{path}: {error}") from error


# Save the first value, even through a reboot or a cut halfway through restoring it.
before = Path("/var/lib/agos/before")
saved = {}
on_disk = {}


def save():
    if saved == on_disk:
        return
    before.parent.mkdir(mode=0o700, exist_ok=True)
    temp = before.with_suffix(".new")
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "w") as out:
        for key, value in saved.items():
            print(json.dumps([key, value]), file=out)
        out.flush()
        os.fsync(out.fileno())
    temp.replace(before)
    directory = os.open(before.parent, os.O_DIRECTORY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)
    on_disk.clear()
    on_disk.update(saved)


def save_additions():
    if saved.keys() - on_disk.keys():
        save()


def remember(path):
    if str(path) in saved:
        return
    if not path.stat().st_mode & 0o444:
        raise ValueError(f"{path}: cannot read the previous value")
    value = path.read_text().removesuffix("\n")
    if not checking:
        selected = re.search(r"\[([^\]]+)\]", value) if path.is_relative_to("/sys") else None
        saved[str(path)] = selected[1] if selected else value


def restore(prefix, wanted):
    for key in list(saved):
        if not key.startswith(prefix) or Path(key) in wanted:
            continue
        try:
            Path(key).write_text(saved[key] + "\n")
        except OSError as error:
            say(f"cannot restore {key}: {error}")
        del saved[key]


def records(files):
    for path in files:
        for line in path.read_text().splitlines():
            line = line.strip()
            if line and not line.startswith(("#", ";")):
                yield line


def module_name(name):
    if not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_-]*", name):
        raise ValueError(f"invalid kernel module name {name!r}")
    return name.replace("-", "_")


def requested(system):
    return {module_name(name) for name in records((system / "files/modules-load.d").glob("*.conf"))}


def settings(system):
    options = {}
    blocked = set()
    for line in records(sorted((system / "files/modprobe.d").glob("*.conf"))):
        kind, *words = line.split()
        if kind in ("options", "blacklist", "install") and not words:
            raise ValueError(f"{kind} needs a module name")
        if kind == "options":
            options.setdefault(module_name(words[0]), []).extend(words[1:])
        elif kind in ("blacklist", "install"):
            blocked.add(module_name(words[0]))
    return options, blocked


def loaded(name):
    return Path("/sys/module", name).is_dir()


def check_modules(load, options, blocked):
    early = set(lines(new / "agos/initrd-modules"))
    directory = new / "etc/modprobe.d"
    configs = list(directory.glob("*.conf"))
    if not load and not options and not blocked and (new / "files/modprobe.d").is_dir():
        # A raw file with only aliases or an unrecognized directive still needs a parser.
        run("modprobe", "-C", directory, "-c", files=configs)
    forbidden = set()
    for line in records(configs):
        words = line.split()
        if words[0] in ("blacklist", "install") and len(words) > 1:
            forbidden.add(words[1].replace("-", "_"))
    for name in load | options.keys() | blocked:
        if name in early and (name in options or name in blocked):
            raise ValueError(f"{name} loads in the initrd, too early to change it")
        if name in load and name in forbidden:
            raise ValueError(f"{name} is blocked in {directory}")
        directory_arg = "/dev/null" if name in blocked else directory
        plan = run("modprobe", "-C", directory_arg, "-n", "-v", name, files=configs)
        if any(line.startswith("install ") for line in plan.splitlines()):
            raise ValueError(f"{name} has an install command")
        if name in options:
            if run("modinfo", "-n", name).strip() == "(builtin)":
                raise ValueError(f"{name} is built in, too early for module options")
            params = {line.partition(":")[0] for line in run("modinfo", "-p", name).splitlines()}
            for item in options[name]:
                if item.partition("=")[0].replace("-", "_") not in params:
                    raise ValueError(f"{name}: unknown option {item}")


rules_loaded = False


def reload_rules():
    global rules_loaded
    # Both kinds of rules are already in /etc. One reload sees them together.
    if not rules_loaded:
        run("udevadm", "control", "--reload")
        rules_loaded = True


def modules():
    load = requested(new)
    options, blocked = settings(new)
    if checking:
        check_modules(load, options, blocked)
        return
    changed = set()
    for system in old:
        opts, denied = settings(system)
        changed.update(requested(system) - load, denied ^ blocked)
        changed.update(name for name in opts.keys() | options.keys() if opts.get(name) != options.get(name))
    for name in sorted(changed):
        if loaded(name):
            say(f"{name} stays loaded until a restart")
    for name in sorted(load):
        if not loaded(name) and run("modinfo", "-n", name).strip() != "(builtin)":
            run("modprobe", name)
    reload_rules()


def sysctls(system):
    result = {}
    for line in records(sorted((system / "files/sysctl.d").glob("*.conf"))):
        key, _, value = line.partition("=")
        optional = key.startswith("-")
        key = key.removeprefix("-").strip()
        # sysctl.d uses the first separator to decide whether to swap dots and slashes.
        if "." in key.partition("/")[0]:
            key = key.translate(str.maketrans("./", "/."))
        result[Path("/proc/sys", key)] = (value.strip(), optional)
    return result


def sysctl():
    wanted = sysctls(new)
    previous = [sysctls(system) for system in old]
    changed = {key for entries in previous for key in wanted.keys() | entries.keys()
               if wanted.get(key) != entries.get(key)}
    for path in wanted:
        try:
            remember(path)
        except FileNotFoundError:
            if wanted[path][1] or (checking and any(requested(new) - requested(s) for s in old)):
                continue
            raise
    if checking:
        return
    save_additions()
    if changed:
        run(os.environ["SYSTEMD_SYSCTL"], "--strict",
            *(f"--prefix=/{key.relative_to('/proc/sys')}" for key in sorted(changed)))
    restore("/proc/sys/", wanted)


def tmpfile_entries(files):
    for file in files:
        for line in records([file]):
            words = shlex.split(line)
            if len(words) >= 2:  # systemd-tmpfiles reports incomplete lines
                yield file, words[0], Path(words[1])


def base_folders(entries=None):
    if entries is None:
        entries = tmpfile_entries((new / "files/tmpfiles.d").glob("00-agos-*.conf"))
    rules = (new / "base/etc/tmpfiles.d").glob("*.conf")
    base = {path for _, kind, path in tmpfile_entries(rules) if kind.startswith(("d", "D", "v", "q", "Q"))}
    for file, kind, path in entries:
        if kind.startswith("d") and file.name.startswith("00-agos-") and path in base:
            raise ValueError(f"{path} is made by the base system. Choose a folder below it")


def tmpfiles():
    files = sorted((new / "files/tmpfiles.d").glob("*.conf"))
    entries = list(tmpfile_entries(files))
    if checking:
        base_folders(entries)
    writes = set()
    directories = set()
    for _, kind, path in entries:
        if kind.startswith("d"):
            if path in directories:
                raise ValueError(f"{path}: duplicate directory in tmpfiles.d")
            directories.add(path)
            if path.exists() and not path.is_dir():
                raise ValueError(f"{path}: expected a directory")
        if kind.startswith("w") and path.is_relative_to("/sys"):
            remember(path)
            writes.add(path)
    if checking:
        if files:
            run("systemd-tmpfiles", "--dry-run", "--create", *files, files=files)
        return
    save_additions()
    if files:
        run("systemd-tmpfiles", "--create", *files, files=files)
    restore("/sys/", writes)


def rule_problems(file):
    # verify accepts both MODE="rw" and a program that udevd cannot execute.
    assignment = re.compile(r'(?:^|,)\s*(MODE|RUN(?:\{program\})?|IMPORT\{program\}|PROGRAM)\s*[+:!-]?={1,2}\s*"(.*?)"')
    for line in records([file]):
        for field, value in assignment.findall(line):
            if field == "MODE":
                if not re.fullmatch("[0-7]{3,4}", value):
                    yield f"invalid udev mode {value!r} in {file}"
                continue
            if not value.strip():
                continue
            program = value.split(maxsplit=1)[0]
            if program.startswith(("$", "%")):
                continue
            if program.startswith("/run/current-system/"):
                path = new / program.removeprefix("/run/current-system/")
            else:
                path = Path(os.environ["UDEV_LIB"], program)
            if not path.is_file() or not os.access(path, os.X_OK):
                yield f"udev cannot run {path}"


def verify_rules(files, packaged):
    if not files:
        return
    flags = ["--resolve-names=late"] if packaged else []
    problems = set()
    try:
        run("udevadm", "verify", "--no-style", "--no-summary", *flags, *files, files=files)
    except ValueError as error:
        problems.add(str(error))
    for file in files:
        try:
            problems.update(rule_problems(file))
        except (OSError, UnicodeError) as error:
            problems.add(f"{file}: {error}")
    if problems and not packaged:
        raise ValueError("\n".join(sorted(problems)))
    for problem in sorted(problems):
        say(problem)


def udev():
    if checking:
        verify_rules(sorted((new / "files/udev/rules.d").glob("*.rules")), False)
        verify_rules([new / "etc" / line.partition(" -> ")[0] for line in lines(new / "agos/etc")
                      if line.startswith("udev/rules.d/") and " -> " in line], True)
        return
    reload_rules()
    wait = [] if back else ["--settle"]
    run("udevadm", "trigger", *wait, "--action=add", "--subsystem-nomatch=block", "--subsystem-nomatch=net")
    run("udevadm", "trigger", *wait, "--action=change", "--subsystem-match=block", "--subsystem-match=net")
    say("devices without a matching rule can keep their rights until reconnected or restarted")


def dbus():
    if not checking:
        run("busctl", "call", "org.freedesktop.DBus", "/org/freedesktop/DBus",
            "org.freedesktop.DBus", "ReloadConfig")


def sshd():
    if not checking:
        # A recent start can block both this restart and the one on the way back.
        run("systemctl", "reset-failed", "sshd.service")
        run("systemctl", "restart", "sshd.service")
        return
    config = new / "etc/ssh/sshd_config"
    # A later edit to an included file or a different peer could change the answer.
    if any(line.replace('"', '').lstrip().lower().startswith(("include", "match")) for line in records([config])):
        raise ValueError(f"{config}: remove Include and Match")
    output = run(os.environ["SSHD"], "-T", "-f", config, "-C", "user=agent,host=localhost,addr=127.0.0.1",
                 files=[config])
    # OpenSSH versions print different capitalization for the keywords.
    keys = {(key.lower(), *values) for key, *values in map(str.split, output.splitlines())}
    required = {("port", "22"), ("listenaddress", "0.0.0.0:22"), ("listenaddress", "[::]:22"),
                ("pubkeyauthentication", "yes"), ("usepam", "yes"), ("authenticationmethods", "any"),
                ("forcecommand", "none"), ("chrootdirectory", "none")}
    if (not required <= keys
            or not any(key == "authorizedkeysfile" and "/etc/ssh/authorized_keys.d/%u" in values
                       for key, *values in keys)
            or any(key in ("allowusers", "denyusers", "allowgroups", "denygroups") for key, *_ in keys)):
        missing = ", ".join(" ".join(entry) for entry in sorted(required - keys))
        raise ValueError(f"{config}: keep port 22 and public key login with authorized_keys.d/%u, "
                         "without allow or deny lists for users or groups" + (f". Required: {missing}" if missing else ""))


def global_env(system):
    if not (system / "files/systemd/system.conf.d/50-agos-env.conf").exists():
        return {}
    path = system / "home/shell/box.json"
    if not path.exists():
        return {}
    return {k: v for k, v in json.loads(path.read_text()).items() if k != "PATH"}


def words(raw):
    try:
        return shlex.split(raw)
    except ValueError:
        return raw.split()


def proc_env(pid):
    try:
        raw = Path(f"/proc/{pid}/environ").read_bytes()
    except OSError:
        return None
    values = {}
    for item in raw.split(b"\0"):
        if b"=" in item:
            k, v = item.split(b"=", 1)
            values[k.decode("utf-8", "surrogateescape")] = v.decode("utf-8", "surrogateescape")
    # Daemons such as OpenSSH sshd call setproctitle() and zero the kernel environ buffer.
    return values or None


def run_advisory(*args):
    try:
        result = subprocess.run(
            ["timeout", "--kill-after=1", "10", *args], stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace",
        )
    except OSError:
        return None
    if result.returncode != 0:
        return None
    return result.stdout


def unescape_ansi_c(text):
    out = []
    i = 0
    escapes = {
        "a": "\a", "b": "\b", "e": "\x1b", "E": "\x1b", "f": "\f",
        "n": "\n", "r": "\r", "t": "\t", "v": "\v", "\\": "\\", "'": "'", '"': '"',
    }
    while i < len(text):
        ch = text[i]
        if ch == "\\" and i + 1 < len(text):
            nxt = text[i + 1]
            if nxt in escapes:
                out.append(escapes[nxt])
                i += 2
                continue
            if nxt == "x" and i + 3 < len(text):
                try:
                    out.append(chr(int(text[i + 2:i + 4], 16)))
                    i += 4
                    continue
                except ValueError:
                    pass
        out.append(ch)
        i += 1
    return "".join(out)


def manager_environment():
    output = run_advisory("systemctl", "show-environment")
    if output is None:
        return None
    values = {}
    for line in output.splitlines():
        if "=" not in line:
            continue
        key, _, value = line.partition("=")
        if value.startswith("$'") and value.endswith("'"):
            value = unescape_ansi_c(value[2:-1])
        values[key] = value
    return values


def env():
    if checking:
        return
    try:
        wanted = global_env(new)
        previous = [global_env(system) for system in old]
    except (OSError, ValueError):
        say("could not read environment configuration for running service check")
        return
    removed = {k for p in previous for k in p} - wanted.keys()
    managed = wanted.keys() | removed
    if not managed:
        return
    expected = dict(wanted)
    if removed:
        defaults = manager_environment()
        if defaults is None:
            say("could not read manager environment to check running services")
            return
        for k in removed:
            if k in defaults:
                expected[k] = defaults[k]
    output = run_advisory("systemctl", "show", "--type=service", "--state=running",
                          "-p", "Id", "-p", "MainPID", "-p", "Environment", "-p", "UnsetEnvironment", "*.service")
    if output is None:
        say("could not check running services for old environment values")
        return
    stale = []
    unit, pid, own = "", 0, set()
    for line in [*output.splitlines(), ""]:
        if not line:
            if unit and pid > 0:
                keys = managed - own
                if keys:
                    current = proc_env(pid)
                    if current is not None and any(current.get(k) != expected.get(k) for k in keys):
                        stale.append(unit)
            unit, pid, own = "", 0, set()
            continue
        key, _, value = line.partition("=")
        if key == "Id":
            unit = value
        elif key == "MainPID":
            pid = int(value) if value.isdigit() else 0
        elif key == "Environment":
            own |= {tok.partition("=")[0] for tok in words(value) if "=" in tok}
        elif key == "UnsetEnvironment":
            # NAME removes the variable. NAME=value removes only that value.
            removals = [tok.partition("=") for tok in words(value)]
            own |= {k for k, equals, v in removals if not equals or expected.get(k) == v}
    if stale:
        say(f"running services still have old environment values (restart to update): {' '.join(sorted(stale))}")


def unescape_mountinfo(path):
    return re.sub(r"\\([0-7]{3})", lambda match: chr(int(match[1], 8)), path)


def mountinfo_targets():
    targets = {}
    for line in lines(Path("/proc/self/mountinfo")):
        before, after = line.split(" - ", 1)
        device, root, where = before.split()[2:5]
        kind, source = after.split()[:2]
        targets.setdefault(unescape_mountinfo(where), []).append(
            (device, unescape_mountinfo(root), kind, unescape_mountinfo(source)))
    if not targets:
        raise ValueError("cannot read the mounted filesystems")
    return targets


SYS_BLOCK = Path("/sys/block")


def raid_uuid(system, name):
    text = unit_text(system, f"raid-{name}.service")
    if not text:
        return None
    match = re.search(r"^X-Agos-Raid-UUID=(\S+)$", text, re.M)
    return match[1].lower() if match else ""


def device_matches_raid(system, device, expected):
    if not expected:
        return False
    try:
        detail = run(str(system / "tools/bin/mdadm"), "--detail", "--export", device)
    except (OSError, ValueError):
        return False
    return f"md_uuid={expected}" in detail.lower().splitlines()


def running_raid(system, name):
    device = f"/dev/md/{name}"
    mdadm = str(system / "tools/bin/mdadm")
    if os.path.exists(device):
        return device, run(mdadm, "--detail", "--export", device)
    low = name.lower()
    if SYS_BLOCK.is_dir():
        for entry in sorted(SYS_BLOCK.glob("md*")):
            dev = f"/dev/{entry.name}"
            if not os.path.exists(dev):
                continue
            try:
                detail = run(mdadm, "--detail", "--export", dev)
            except (OSError, ValueError):
                continue
            if any(line == f"md_devname={low}" or line == f"md_name={low}"
                   or (line.startswith("md_name=") and line.endswith(f":{low}"))
                   for line in detail.lower().splitlines()):
                return dev, detail
    return None, None


def block_matches(path, device):
    try:
        st = os.stat(path)
    except OSError:
        return False
    return stat.S_ISBLK(st.st_mode) and device == f"{os.major(st.st_rdev)}:{os.minor(st.st_rdev)}"


def same_mount(system, what, entry, mounted):
    device, root, kind, source = entry
    if kind in ("nfs", "nfs4", "cifs", "smb3"):
        return source == what
    if what.startswith("//"):
        return False
    if not what.startswith("/"):
        return root == "/" and source == what
    if what.startswith("/dev/"):
        if root != "/":
            return False
        if what.startswith("/dev/md/"):
            expected = raid_uuid(system, what[8:])
            if expected is not None:
                if not expected:
                    return False
                dev = what if block_matches(what, device) else (
                    source if source.startswith("/dev/") and block_matches(source, device) else None
                )
                return bool(dev) and device_matches_raid(system, dev, expected)
        return block_matches(what, device)
    # A bind has the device and root of its source. No need to enter either folder.
    path = Path(what)
    for parent in (path, *path.parents):
        sources = mounted.get(str(parent))
        if not sources:
            continue
        if len(sources) == 1:
            dev, base, _, _ = sources[0]
            if dev == device and Path(base) / path.relative_to(parent) == Path(root):
                return True
        break
    # A filesystem image mounted by mount(8) gets a dynamically allocated loop device.
    return root == "/" and lines(Path(f"/sys/dev/block/{device}/loop/backing_file")) == [what]


def check_owner(where, sources, mounted):
    entries = mounted.get(where)
    if entries and (len(entries) != 1 or not any(same_mount(system, what, entries[0], mounted) for system, what in sources)):
        raise ValueError(f"mount target {where} is in use by another filesystem")


def mount_units(system):
    result = {}
    units_dir = system / "units"
    if not units_dir.is_dir():
        return result
    for path in sorted(units_dir.glob("*.mount")):
        where, what = "", ""
        for line in lines(path):
            if line.startswith("Where="):
                where = line[6:].replace("%%", "%")
            elif line.startswith("What="):
                what = line[5:].replace("%%", "%")
        if where:
            result[path.name] = (where, what)
    return result


def unit_text(system, unit):
    try:
        return (system / "units" / unit).read_text()
    except OSError:
        return None


def is_network_fs(kind):
    return (kind in ("nfs", "nfs4", "cifs", "smb3", "9p", "ceph", "glusterfs", "ncpfs", "afs", "lustre")
            or kind.startswith(("nfs", "cifs", "smb", "fuse.sshfs")))


def below_network_mount(where, mounted):
    net = {target for target, entries in mounted.items()
           if any(is_network_fs(kind) for _, _, kind, _ in entries)}
    if not net:
        return None
    for parent in Path(where).parents:
        if str(parent) in net:
            return str(parent)
    parts = [p for p in where.split("/") if p]
    cur = "/"
    hops = 0
    while parts:
        if cur in net:
            return cur
        part = parts.pop(0)
        if part == ".":
            continue
        if part == "..":
            cur = os.path.dirname(cur)
            continue
        nxt = "/" + part if cur == "/" else f"{cur}/{part}"
        if nxt in net:
            return nxt if parts else None
        try:
            st = os.lstat(nxt)
        except OSError:
            return None
        if stat.S_ISLNK(st.st_mode):
            hops += 1
            if hops > 40:
                return None
            try:
                target = os.readlink(nxt)
            except OSError:
                return None
            resolved = target if target.startswith("/") else f"{cur}/{target}"
            parts = [p for p in resolved.split("/") if p] + parts
            cur = "/"
            continue
        cur = nxt
    return None


def occupied(where):
    target = Path(where)
    if not os.path.lexists(where):
        return False
    if target.is_symlink() or not target.is_dir():
        return True
    with os.scandir(where) as entries:
        return any(entries)


def mounts():
    for unit in lines(new / "agos/mounts"):
        if not unit.startswith("raid-") or not unit.endswith(".service"):
            continue
        name = unit[5:-8]
        device = f"/dev/md/{name}"
        dev, detail = running_raid(new, name)
        if dev:
            expected = raid_uuid(new, name)
            if not expected:
                raise ValueError(f"cannot verify the UUID of {device} with this system")
            if f"md_uuid={expected}" not in detail.lower().splitlines():
                raise ValueError(f"{device} is already in use by an array with a different UUID")
    new_mounts = mount_units(new)
    previous = {}
    for system in old:
        for where, what in mount_units(system).values():
            previous.setdefault(where, []).append((system, what))
    if not new_mounts and not previous:
        return
    mounted = mountinfo_targets()
    for where in previous.keys() | {target for target, _ in new_mounts.values()}:
        check_owner(where, previous.get(where, ()), mounted)
    for where, _ in new_mounts.values():
        if where in mounted:
            continue
        parent = below_network_mount(where, mounted)
        if parent:
            if not back and where not in previous:
                raise ValueError(f"mount target {where} is below network mount {parent}")
            say(f"{where} is below network mount {parent}")
            continue
        if occupied(where):
            if not back and where not in previous:
                raise ValueError(f"mount target {where} is not empty or is not a directory")
            say(f"{where} is not mounted and has files in it")


def mount_holders(target):
    prefix = target.rstrip("/") + "/"
    own = os.getpid()
    found = []
    for entry in os.listdir("/proc"):
        if not entry.isdigit():
            continue
        pid = int(entry)
        if pid == own:
            continue
        busy = False
        for link in (f"/proc/{entry}/cwd", f"/proc/{entry}/root"):
            try:
                dest = os.readlink(link)
            except OSError:
                continue
            if dest == target or dest.startswith(prefix):
                busy = True
                break
        if not busy:
            try:
                fds = os.listdir(f"/proc/{entry}/fd")
            except OSError:
                fds = ()
            for fd in fds:
                try:
                    dest = os.readlink(f"/proc/{entry}/fd/{fd}")
                except OSError:
                    continue
                if dest == target or dest.startswith(prefix):
                    busy = True
                    break
        if busy:
            try:
                comm = Path(f"/proc/{entry}/comm").read_text().strip()
            except OSError:
                comm = "?"
            found.append(f"{comm} (PID {pid})")
    return found


mounts_busy = False
MOUNT_STOP_BUDGET = 2.0


def bounded_ctl(deadline, *args):
    left = deadline - time.monotonic()
    if left <= 0:
        return None
    return subprocess.run(
        ["timeout", "--kill-after=1", f"{left:.2f}", "systemctl", *args],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        text=True, errors="replace",
    )


def unit_states(deadline, units):
    res = bounded_ctl(deadline, "show", "-p", "Id", "-p", "ActiveState", *units)
    if res is None or res.returncode:
        return None
    states = {}
    cur_id = ""
    for line in [*(res.stdout or "").splitlines(), ""]:
        if not line:
            cur_id = ""
        elif line.startswith("Id="):
            cur_id = line[3:]
        elif line.startswith("ActiveState=") and cur_id:
            states[cur_id] = line[12:]
    return states


def mounts_switch():
    global mounts_busy
    if checking:
        return
    deadline = time.monotonic() + MOUNT_STOP_BUDGET
    new_mounts = mount_units(new)
    histories = [mount_units(system) for system in old]
    old_mounts = {unit: mount for history in histories for unit, mount in history.items()}
    new_tracked = set(lines(new / "agos/mounts"))
    old_tracked = {unit for system in old for unit in lines(system / "agos/mounts")}

    stop_mounts = []
    for unit in sorted(old_mounts):
        if unit not in new_mounts:
            stop_mounts.append(unit)
        else:
            new_text = unit_text(new, unit)
            if any((system / "units" / unit).exists() and unit_text(system, unit) != new_text for system in old):
                stop_mounts.append(unit)

    start_mounts = []
    for unit in sorted(new_mounts):
        new_text = unit_text(new, unit)
        if any(unit_text(system, unit) != new_text for system in old):
            start_mounts.append(unit)

    old_raid = {u for u in old_tracked if u.endswith(".service")}
    new_raid = {u for u in new_tracked if u.endswith(".service")}
    stop_raid = []
    for unit in sorted(old_raid):
        if unit not in new_raid:
            stop_raid.append(unit)
        else:
            new_text = unit_text(new, unit)
            if any((system / "units" / unit).exists() and unit_text(system, unit) != new_text for system in old):
                stop_raid.append(unit)
    start_raid = []
    for unit in sorted(new_raid):
        new_text = unit_text(new, unit)
        if any(unit_text(system, unit) != new_text for system in old):
            start_raid.append(unit)

    changed_mounts = [unit for unit in stop_mounts if unit in new_mounts]
    restart_deps = []
    if changed_mounts:
        res = bounded_ctl(deadline, "show", "-P", "RequiredBy", "-P", "BoundBy", "-P", "ConsistsOf", *changed_mounts)
        deps = []
        if res is not None and not res.returncode and res.stdout:
            for line in res.stdout.splitlines():
                for dep in line.split():
                    if dep.endswith(".service") and dep not in deps and dep not in new_tracked:
                        if (new / "units" / dep).exists() or (new / "etc/systemd/system" / dep).exists():
                            deps.append(dep)
        if deps:
            states = unit_states(deadline, deps)
            if states:
                restart_deps = [dep for dep in deps if states.get(dep) == "active"]

    to_reset = []
    if stop_mounts:
        mounted = mountinfo_targets()
        active_stop = []
        unmounted_stop = []
        for unit in stop_mounts:
            where = old_mounts[unit][0]
            if where in mounted:
                sources = [(system, m[unit][1]) for system, m in zip(old, histories)
                           if unit in m and m[unit][0] == where]
                check_owner(where, sources, mounted)
                active_stop.append(unit)
            else:
                unmounted_stop.append(unit)
        if unmounted_stop:
            states = unit_states(deadline, unmounted_stop)
            if states is None:
                mounts_busy = True
            else:
                for unit in unmounted_stop:
                    if states.get(unit) in ("active", "activating", "reloading", "deactivating"):
                        active_stop.append(unit)
        if active_stop:
            res = bounded_ctl(deadline, "stop", *active_stop)
            if res is None or res.returncode == 124:
                mounts_busy = True
        after_mounted = mountinfo_targets()
        for unit in stop_mounts:
            where = old_mounts[unit][0]
            if where in after_mounted:
                mounts_busy = True
                holders = mount_holders(where)
                who = f" (used by {', '.join(holders[:8])})" if holders else ""
                say(f"mount {where} is busy{who}; change takes effect after a restart")
                if unit in start_mounts:
                    start_mounts.remove(unit)
            elif unit not in new_mounts:
                to_reset.append(unit)

    if stop_raid:
        res = bounded_ctl(deadline, "stop", *stop_raid)
        if res is None:
            mounts_busy = True
            say(f"timed out stopping {' '.join(stop_raid)}")
        elif res.returncode not in (0, 5):
            mounts_busy = True
            reason = (res.stdout or "").strip() or f"exit {res.returncode}"
            say(f"could not stop {' '.join(stop_raid)}: {reason}")
        to_reset.extend(unit for unit in stop_raid if unit not in new_raid)

    to_reset.extend(u for u in old_tracked if u.endswith(".swap") and u not in new_tracked)
    if to_reset:
        if bounded_ctl(deadline, "reset-failed", *dict.fromkeys(to_reset)) is None:
            mounts_busy = True

    # A stop may expose local data, including when going back to a unit without guards.
    if start_mounts:
        mounted = mountinfo_targets()
        for unit in start_mounts.copy():
            where, what = new_mounts[unit]
            check_owner(where, [(new, what)], mounted)
            if where not in mounted:
                parent = below_network_mount(where, mounted)
                if parent:
                    say(f"not mounting {where} below network mount {parent}")
                    start_mounts.remove(unit)
                    mounts_busy = True
                    continue
                if occupied(where):
                    say(f"leaving local files visible at {where}")
                    start_mounts.remove(unit)
                    mounts_busy = True
    to_start = list(dict.fromkeys([*start_raid, *start_mounts, *restart_deps]))
    if to_start:
        res = subprocess.run(
            ["timeout", "--kill-after=1", "5", "systemctl", "start", "--no-block", *to_start],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            text=True, errors="replace",
        )
        if res.returncode:
            mounts_busy = True
            reason = (res.stdout or "").strip() or f"exit {res.returncode}"
            say(f"could not start {' '.join(to_start)}: {reason}")


def parse_swap(system):
    file_entry, disk_entry, mem_gb = None, None, None
    for line in lines(system / "agos/swap"):
        parts = line.split()
        if not parts:
            continue
        if parts[0] == "file" and len(parts) == 4:
            file_entry = (parts[1], int(parts[2]), parts[3])
        elif parts[0] == "disk" and len(parts) == 3:
            disk_entry = (parts[1], parts[2])
        elif parts[0] == "memory" and len(parts) == 2:
            mem_gb = int(parts[1])
        else:
            raise ValueError(f"invalid swap entry: {line}")
    return file_entry, disk_entry, mem_gb


SWAP_DIR = Path("/var/lib/agos/swap")
SWAP_TAG = "user.agos.swap"


def active_swaps():
    return {line.split()[0] for line in Path("/proc/swaps").read_text().splitlines()[1:]}


def sync_directory(directory):
    fd = os.open(directory, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def swap_directory(create):
    for folder in (SWAP_DIR.parent, SWAP_DIR):
        try:
            st = folder.lstat()
        except FileNotFoundError:
            if not create:
                return folder.parent
            folder.mkdir(mode=0o700)
            sync_directory(folder.parent)
            st = folder.lstat()
        forbidden = 0o077 if folder == SWAP_DIR else 0o022
        if not stat.S_ISDIR(st.st_mode) or st.st_uid != os.geteuid() or st.st_mode & forbidden:
            raise ValueError(f"unsafe swap directory {folder}, expected a private directory owned by root")
    return SWAP_DIR


# The tag follows our inode across publication. A replacement at the same name never inherits it.
def swap_tag(name, st):
    return f"{name}:{st.st_ino}".encode()


def owned_swap(path, name, pending=False):
    st = path.lstat()
    if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or stat.S_IMODE(st.st_mode) != 0o600:
        return False
    try:
        if os.getxattr(path, SWAP_TAG, follow_symlinks=False) != swap_tag(name, st):
            return False
    except OSError as error:
        if error.errno == errno.ENODATA:
            return False
        raise
    if pending:
        return True
    if st.st_nlink != 1 or st.st_size != int(name[5:-1]) * 2**30:
        return False
    with path.open("rb") as f:
        f.seek(os.sysconf("SC_PAGE_SIZE") - 10)
        return f.read(10) == b"SWAPSPACE2"


def prepare_swap(path, gb, check=False):
    target = SWAP_DIR / f"swap-{gb}g"
    if path != str(target) or gb < 1:
        raise ValueError(f"swap file {path} is outside the managed names in {SWAP_DIR}")
    directory = swap_directory(not check)
    if os.path.lexists(target):
        if not owned_swap(target, target.name):
            raise ValueError(f"swap file {target} already exists and is not a valid agOS swap file")
        return
    need = gb * 2**30
    st = os.statvfs(directory)
    if (st.f_bavail * st.f_frsize - need) * 4 < st.f_blocks * st.f_frsize:
        raise ValueError(f"swap file {path} ({gb} GB) would leave less than 25% free space on {directory}")
    if check:
        return

    tmp = SWAP_DIR / f".{target.name}.{os.urandom(8).hex()}.tmp"
    fd = os.open(tmp, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    try:
        os.setxattr(fd, SWAP_TAG, swap_tag(target.name, os.fstat(fd)))
        os.fsync(fd)
        run("fallocate", "-l", str(need), str(tmp))
        run("mkswap", "-q", str(tmp))
        os.fsync(fd)
        os.link(tmp, target)
    finally:
        os.close(fd)
        tmp.unlink()
        sync_directory(SWAP_DIR)


def swap_boot():
    new_file, _, _ = parse_swap(new)
    if swap_directory(False) == SWAP_DIR:
        active = active_swaps()
        keep = new_file[0] if new_file else None
        removed = False
        # A cut after link() can leave both names. Drop the temporary one first.
        for path in sorted(SWAP_DIR.iterdir()):
            if str(path) == keep or str(path) in active:
                continue
            pending = re.fullmatch(r"\.(swap-[1-9][0-9]*g)\.[0-9a-f]{16}\.tmp", path.name)
            if pending or re.fullmatch(r"swap-[1-9][0-9]*g", path.name):
                if owned_swap(path, pending[1] if pending else path.name, bool(pending)):
                    path.unlink()
                    removed = True
        if removed:
            sync_directory(SWAP_DIR)
    if new_file:
        prepare_swap(*new_file[:2])


def swap():
    new_file, new_disk, new_mem = parse_swap(new)
    if new_file:
        prepare_swap(*new_file[:2], check=checking)
    if checking:
        return
    active = active_swaps()

    old_files, old_disks, old_mems = set(), set(), set()
    for system in old:
        of, od, om = parse_swap(system)
        if of:
            old_files.add(of[0])
        if od:
            old_disks.add(od[0])
        old_mems.add(om)

    if new_file:
        path, gb, unit = new_file
        if path not in active:
            run("systemctl", "start", unit)

    if new_disk:
        dev, unit = new_disk
        resolved = os.path.realpath(dev) if os.path.exists(dev) else dev
        if dev not in active and resolved not in active:
            if os.path.exists(dev):
                subprocess.run(
                    ["timeout", "--kill-after=1", "5", "systemctl", "start", unit],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
            else:
                subprocess.run(
                    ["timeout", "--kill-after=1", "5", "systemctl", "start", "--no-block", unit],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )

    keep_file = new_file[0] if new_file else None
    for old_path in sorted(old_files):
        if old_path != keep_file and (old_path in active or os.path.exists(old_path)):
            say(f"swap {old_path} leaves after a restart")

    keep_disk = new_disk[0] if new_disk else None
    for old_dev in sorted(old_disks):
        old_res = os.path.realpath(old_dev) if os.path.exists(old_dev) else old_dev
        if old_dev != keep_disk and (old_dev in active or old_res in active):
            say(f"swap {old_dev} leaves after a restart")

    if any(om != new_mem for om in old_mems):
        say("zram swap change takes effect after a restart")


actions = {step.__name__: step for step in (etc, modules, sysctl, base_folders, tmpfiles, udev, dbus, sshd, env, mounts, mounts_switch, swap, swap_boot)}
failed = False
if not checking and set(steps.split()).intersection(("sysctl", "tmpfiles")):
    on_disk.update(json.loads(line) for line in lines(before))
    saved.update(on_disk)
for name in steps.split():
    try:
        actions[name]()
    except (OSError, ValueError) as error:
        say(f"{name}: {error}")
        failed = True
        if not back:
            break
# Removing saved values is idempotent. A cut before this sync just repeats the restores.
try:
    save()
except OSError as error:
    say(f"cannot save {before}: {error}")
    failed = True
sys.exit(1 if failed else (2 if mounts_busy else 0))
