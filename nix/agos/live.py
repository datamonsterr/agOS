"""Check changed files before activation, or apply them after /etc and the units are in place."""
import grp
import json
import os
from pathlib import Path
import pwd
import re
import shlex
import subprocess
import sys


mode, steps, target, *systems = sys.argv[1:]
new = Path(target)
old = list(dict.fromkeys(map(Path, systems)))
checking = mode == "check"
back = mode == "back"


def say(message):
    print(f"agos-files: {message}", file=sys.stderr)


def run(*args, files=()):
    result = subprocess.run(
        ["timeout", "--kill-after=1", os.environ["LIVE_SECONDS"], *args], stdin=subprocess.DEVNULL,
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
    log_levels = {"info", "verbose", "debug", "debug1", "debug2", "debug3"}
    if (not required <= keys
            or not any(key == "authorizedkeysfile"
                       and {"/etc/ssh/authorized_keys.d/%u", "/run/agos-guard/keys/%u"} <= set(values)
                       for key, *values in keys)
            or not any(key == "loglevel" and len(values) == 1 and values[0].lower() in log_levels
                       for key, *values in keys)
            or not any(key == "fingerprinthash" and [v.lower() for v in values] == ["sha256"]
                       for key, *values in keys)
            or any(key == "revokedkeys" and values != ["none"] for key, *values in keys)
            or any(key in ("allowusers", "denyusers", "allowgroups", "denygroups") for key, *_ in keys)):
        missing = ", ".join(" ".join(entry) for entry in sorted(required - keys))
        raise ValueError(f"{config}: keep port 22 and public key login with /etc/ssh/authorized_keys.d/%u, "
                         "/run/agos-guard/keys/%u, LogLevel INFO (or higher) and FingerprintHash sha256, "
                         "without RevokedKeys or allow or deny lists for users or groups" + (f". Required: {missing}" if missing else ""))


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


actions = {step.__name__: step for step in (etc, modules, sysctl, base_folders, tmpfiles, udev, dbus, sshd, env)}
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
sys.exit(int(failed))
