"""Takes a change back when nobody can log in any more.
  agos-guard                  what is on trial, and why the last change went back
  agos-guard accept           ends the trial: the system that runs is the new way back
  agos-guard skip             the next change may go on without a trial, when nobody can test the login here
  agos-guard look             finds out who can log in now. "agos apply" runs it while it reads the config
  agos-guard begin SYSTEM BY  before a switch to SYSTEM, by "apply" or "undo". Fails when nothing would look after it
  agos-guard restore          after a change that failed: starts what ran before, and puts the network back
  agos-guard watch            the service that looks. It goes on without the one who made the change

The trial is one file, and each write replaces all of it. It says what somebody wants, and never what was done:
  good, before, ways   the way back, what ran there, and the logins that worked there. They never change
  want, by, since      the system that must be live, who wants it (apply, undo, guard), and since when
  changes              every system since "good", because they all go back together
  attempts             how often we went to "want". Each time may take twice as long
  keyed                when the keys of now came, if an earlier change brought them. Who came since then has one of them
  holder               who had the lock of the switch then. Only that one works on what we may take back
  waits                an install over SSH is not confirmed yet, so nobody may log in to test, and nobody goes back
  boot, restarted      the start of the machine that "since" belongs to, and the one that we ended with a restart
Whether "want" is live and the default is looked up each time. Who writes the trial has the lock of the switch."""
import base64
import contextlib
import ctypes
import datetime
import fcntl
import fnmatch
import grp
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import pwd
import re
import secrets
import select
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

# Seconds from the last moment that somebody could log in, until the machine must be on its way back. OURS: it refuses by
# itself, and a restart must fit into the 90 s of S5.1 too. NETWORK: only the network is silent, maybe a router starts
# again. KEY: somebody needs time to log in with a new key. That begins when the switch is done, or after BEGINS.
OURS, NETWORK, KEY, BEGINS = 30, 58, 45, 13
# The rest of the 90 s: GRACE and 1 for who has the lock, 1 to see who came meanwhile, BACK for the switch, and AFTER.
GRACE, BACK, AFTER = 3, 20, 7
OURS_END = 55  # then it can still restart
TRIAL = 300
HANGS = 600  # no switch takes that long
STEP = 6  # one command, or the time that a card needs for its connection. And the shortest look, with the pause before it
LOOK = 9  # all commands of one look together
SWITCH = 5  # most switches are done by then. A look before the end of one would say nothing, and make it slower
# Not below /var/lib: there, a service can take a folder of any name for itself.
HOME = Path("/nix/var/agos-guard")
AGENT_HOME = Path("/home/agent")
STATE, REASON, RESERVE, TOOLS = HOME / "trial.json", HOME / "went-back", HOME / "reserve", HOME / "tools"
SKIP = HOME / "skip"
FAILED_RELEASE = Path("/var/lib/agos/failed-release")
ROOTS = Path("/nix/var/nix/gcroots/agos-trial")
# What only this start of the machine needs. Everybody may look into the folder, because sshd reads the key as the agent.
RUN = Path("/run/agos-guard")
LOCKS, COPY, SEEN, FIRST, NONCE, WAYS = RUN / "locks", RUN / "trial.json", RUN / "seen", RUN / "first", RUN / "nonce", RUN / "ways.json"
SWITCH_LOCK = Path("/run/agos-activate.lock")
CURRENT, DEFAULT, LIVE = Path("/run/current-system"), Path("/nix/var/nix/profiles/system"), Path("/run/agos-live")
# The last switch is done, and only links in the home folder are missing. See activate.sh.
NO_HOME = Path("/run/agos-no-home")
GRUB, LOADER = Path("/boot/grub/grub.cfg"), Path("/boot/loader")
# An install over SSH is not confirmed yet. Until somebody has reached this start of it, its installer decides.
INSTALLER, REACHED = Path("/.agos-remote/confirm"), Path("/run/agos-reached")
# Addresses for documentation, which no network has.
HERE, THERE, HERE6, THERE6, SPACE = "198.51.100.1", "198.51.100.2", "2001:db8:a905::1", "2001:db8:a905::2", "agos-guard"
LOGIN = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=3", "-o", "ControlMaster=no", "-o", "ControlPath=none"]
STRANGER = ["-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR"]
BOOT, SYSRQ = Path("/proc/sys/kernel/random/boot_id"), Path("/proc/sysrq-trigger")
DHCP = ("dhcpcd.service", "NetworkManager.service", "systemd-networkd.service")
RESERVED = 16 * 2**20
LATE = "no time left"
# When everything that runs now must end, see within().
end_at = None
NOTIFY, WATCHDOG_EVERY, LAST_HEARTBEAT = "", 0.0, 0.0


def notify(message):
    if NOTIFY:
        with contextlib.suppress(OSError), socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as to:
            to.sendto(message.encode(), "\0" + NOTIFY[1:] if NOTIFY[0] == "@" else NOTIFY)


def heartbeat():
    global LAST_HEARTBEAT
    if WATCHDOG_EVERY and uptime() - LAST_HEARTBEAT >= WATCHDOG_EVERY:
        LAST_HEARTBEAT = uptime()
        notify("WATCHDOG=1")


@contextlib.contextmanager
def within(seconds):
    """All commands in it have this time together, and never more than what is around it."""
    global end_at
    around = end_at
    end_at = min(uptime() + seconds, around or float("inf"))
    try:
        yield
    finally:
        end_at = around


def allowed(seconds, always=False):
    return seconds if always or end_at is None else min(seconds, end_at - uptime())


def run(*command, seconds=STEP, always=False, **more):
    """Never fails and never hangs: what does not answer has the status 124, and what is not there 127."""
    time_left = allowed(seconds, always)
    if time_left <= 0:
        return subprocess.CompletedProcess(command, 124, "", LATE)
    try:
        if WATCHDOG_EVERY and time_left > WATCHDOG_EVERY:
            data = more.pop("input", None)
            deadline = uptime() + time_left
            with subprocess.Popen(command, stdin=subprocess.PIPE if data is not None else subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace", **more) as proc:
                while True:
                    remaining = deadline - uptime()
                    if remaining <= 0:
                        proc.kill()
                        said, _ = proc.communicate()
                        heartbeat()
                        return subprocess.CompletedProcess(command, 124, said or "", LATE if time_left < seconds else "no answer")
                    try:
                        out, err = proc.communicate(input=data, timeout=min(remaining, WATCHDOG_EVERY))
                        heartbeat()
                        return subprocess.CompletedProcess(command, proc.returncode, out, err)
                    except subprocess.TimeoutExpired:
                        data = None
                        heartbeat()
        done = subprocess.run(command, stdin=None if "input" in more else subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=time_left, **more)
        heartbeat()
        return done
    except subprocess.TimeoutExpired as late:
        heartbeat()
        said = late.stdout or ""
        return subprocess.CompletedProcess(command, 124, said if isinstance(said, str) else said.decode(errors="replace"), LATE if time_left < seconds else "no answer")
    except OSError as error:
        return subprocess.CompletedProcess(command, 127, "", str(error))


def say(text):
    with contextlib.suppress(OSError):
        print(text, file=sys.stderr, flush=True)


def uptime():
    return time.clock_gettime(time.CLOCK_BOOTTIME)


def read(path):
    with contextlib.suppress(OSError, UnicodeDecodeError):
        return Path(path).read_text().strip()
    return ""


def write(path, text, mode=0o600):
    """All of it or nothing. In /run, keep both names between looks, with the spare where only root can read it."""
    path.parent.mkdir(parents=True, exist_ok=True)
    runtime = RUN in path.parents
    new = LOCKS / (path.name + ".spare") if runtime else path.with_name(path.name + ".new")
    with open(os.open(new, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode), "w") as file:
        os.fchmod(file.fileno(), mode)
        file.write(text)
        file.flush()
        os.fsync(file.fileno())
    if runtime and path.exists():
        # renameat2 with RENAME_EXCHANGE. Both paths are absolute.
        if ctypes.CDLL(None, use_errno=True).renameat2(-100, os.fsencode(new), -100, os.fsencode(path), 2):
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error), path)
    else:
        new.replace(path)
        if runtime:
            new.touch(mode=mode)
    folder = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(folder)
    finally:
        os.close(folder)


def try_to(what, *args):
    """For what must not stop us on the way back, such as a write to a full disk."""
    try:
        what(*args)
        return True
    except OSError as error:
        say(f"{what.__name__} failed: {error}")
        return False


def folders():
    """Only root may open a lock: who can open one can also hold it."""
    for folder in (RUN, RUN / "keys"):
        folder.mkdir(mode=0o755, parents=True, exist_ok=True)
        folder.chmod(0o755)
    for folder in (HOME, LOCKS):
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        folder.chmod(0o700)


@contextlib.contextmanager
def lock(path, wait=True):
    with open(os.open(path, os.O_RDWR | os.O_CREAT, 0o600), "r+") as file:
        os.fchmod(file.fileno(), 0o600)
        try:
            fcntl.flock(file, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        except BlockingIOError:
            yield None
            return
        yield file


# The trial.
def load():
    """The copy in the memory is newer when the disk is full."""
    for path in (COPY, STATE):
        with contextlib.suppress(OSError, ValueError):
            return json.loads(path.read_text())
    return None


def on_disk(trial):
    write(STATE, json.dumps(trial))


def save(trial):
    """True when it is also on the disk."""
    if not try_to(write, COPY, json.dumps(trial)):
        COPY.unlink(missing_ok=True)
    return try_to(on_disk, trial)


def keep(trial):
    """A cleanup must not delete what we may need: both systems, and our tools."""
    ROOTS.mkdir(parents=True, exist_ok=True)
    paths = {trial["good"], trial["want"], *(os.path.realpath(tool) for tool in TOOLS.iterdir())}
    # No cleanup comes to what is not in the store.
    names = {Path(path).parts[3]: Path(*Path(path).parts[:4]) for path in paths if path.startswith("/nix/store/")}
    for name, path in names.items():
        if not (ROOTS / name).is_symlink():
            (ROOTS / name).symlink_to(path)
    for root in ROOTS.iterdir():
        if root.name not in names:
            root.unlink()


def end():
    for path in (STATE, COPY, RESERVE, *(TOOLS.iterdir() if TOOLS.is_dir() else ()), *(ROOTS.iterdir() if ROOTS.is_dir() else ())):
        path.unlink(missing_ok=True)


def next_start():
    """The system that the boot menu starts. A power cut while somebody writes it can leave another one than the profile.
    Nothing when we cannot know it, or when that entry has no starts left: then the newest one starts."""
    text = read(GRUB)
    if not text and (named := re.search(r"(?m)^(?:preferred|default) ([^*\s]+)$", read(LOADER / "loader.conf"))):
        # With a count of its starts, an entry has a longer name.
        entry = re.compile(re.escape(named[1].removesuffix(".conf")) + r"(\+[1-9]\d*(-\d+)?)?\.conf")
        text = "\n".join(read(path) for path in (LOADER / "entries").glob("*.conf") if entry.fullmatch(path.name))
    found = re.search(r"\binit=(\S+)/init\b", text)
    return os.path.realpath(found[1]) if found else ""


def is_default(system, menu=True):
    """"menu": the boot menu named our system before the change, so now it must do so too. Else nobody can say what it starts."""
    return os.path.realpath(DEFAULT) == system and (not menu or next_start() == system)


def arrived(system, menu=True):
    """It runs, it is the default, and the last switch said that it is done."""
    live = read(LIVE).split()
    done = set(live) <= {system} or live[-1] == system == read(NO_HOME)
    return os.path.realpath(CURRENT) == system and is_default(system, menu) and done


def switch_of(trial):
    """What a look belongs to, and when that switch did its last step. When this is another one at the end of the look,
    somebody has switched, and it says nothing."""
    at = 0
    for path in (LIVE, CURRENT, NO_HOME):
        with contextlib.suppress(OSError):
            at = max(at, path.lstat().st_mtime)
    return trial["since"], os.path.realpath(CURRENT), read(LIVE), at


def decide(trial, wrong, ours, sure, there, free, at, began, seen, due, whole, tried, repaired, went):
    """What to do now. Times are seconds since the start of the machine.
    wrong    why nobody can log in, or nothing. "ours": this machine refuses. "sure": more than one look says so
    there    arrived(want). free: nobody switches now
    began    when the look began that says this. seen: the last moment that somebody could log in
    due      when the machine must be on its way back
    whole    the last time that it was there, or that somebody switched
    tried    the last time that we went to "want". repaired: the last time that we repaired
    went     when the last switch of ours ended"""
    home = trial["want"] == trial["good"]
    if not wrong:
        if there:
            return "end" if free and (home or began - trial["since"] >= TRIAL) else "wait"
        if not free:
            return "back" if at - trial["since"] >= HANGS and not home else "wait"
        if at - whole < trial["ours"] or tried and at - tried < TRIAL:
            return "wait"
        return "go" if home or trial["by"] == "undo" else "back"
    lost_for = at - seen
    if not home:
        # Another look could end too late.
        return "back" if at + STEP > due or ours and sure and lost_for >= trial["ours"] - STEP else "wait"
    # From here on only the old system. An undo gets its time, unless it was cut off.
    if trial["by"] != "guard" and (there or not free) and lost_for < trial["ours"] - STEP:
        return "wait"
    # A restart that we only wanted, in this start of the machine, does not count.
    wants_restart = trial["restarted"] in ("", trial["boot"]) and lost_for >= trial["ours"] + 15 and (ours or not there or at - trial["since"] >= TRIAL)
    if not there:
        return "restart" if wants_restart and tried else "go" if not tried or at - tried >= STEP else "wait"
    if repaired > seen and wants_restart:
        return "restart"
    # A card that going back has turned on needs some seconds for its address, and a repair takes that away again.
    if went and at - went < STEP:
        return "wait"
    return "repair" if repaired <= seen or at - repaired >= OURS else "wait"


def installing():
    """Its installer counts each login as somebody who came in. So until then: no test login, and nothing goes back."""
    return INSTALLER.exists() and not REACHED.exists()


# Who can log in?
def revoke():
    # If even the helper is killed, only a forced echo from our addresses can remain until the next start, without its private key.
    for path in (RUN / "keys/agent", NONCE):
        with contextlib.suppress(FileNotFoundError):
            os.truncate(path, 0)
    # A previous trial can have used the tools of an older system.
    for path in (RUN / "key", RUN / "key.pub"):
        path.unlink(missing_ok=True)


@contextlib.contextmanager
def outside(look=True):
    """The lock also covers revocation, even when a look is cut short before the first command."""
    with open(os.open(LOCKS / "outside", os.O_RDWR | os.O_CREAT, 0o600), "r+") as file:
        while True:
            try:
                fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if allowed(1) <= 0:
                    raise TimeoutError("another test takes too long") from None
                time.sleep(0.05)
        revoke()
        try:
            yield file.fileno()
        finally:
            revoke()
            if look:
                # The cleanup keeps the lock and outlives the daemon thread that started it.
                threading.Thread(target=close, args=(os.dup(file.fileno()),), daemon=False).start()


# This child keeps the lock and an unnamed network. Its /tmp is private. EOF also comes after a SIGKILL of a
# pretrial look, which has no service to restart it. Nobody else inherits the writing end of the pipe.
HOLD = """
import os, signal, subprocess, sys
signal.signal(signal.SIGTERM, signal.SIG_IGN)
subprocess.run(["mount", "-n", "-t", "tmpfs", "-o", "mode=0700,size=1m", "tmpfs", "/tmp"], check=True)
os.write(1, b"+")
os.read(0, 1)
for path in sys.argv[1:]:
    try:
        os.truncate(path, 0)
    except FileNotFoundError:
        pass
"""


@contextlib.contextmanager
def network(held):
    command = ["unshare", "--mount", "--net", sys.executable, "-IS", "-c", HOLD, RUN / "keys/agent", NONCE]
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, pass_fds=(held,)) as child:
        try:
            if not select.select([child.stdout], [], [], max(0, allowed(STEP)))[0] or child.stdout.read(1) != b"+":
                child.kill()
                raise OSError("could not make a private network and key folder")
            yield Path("/proc") / str(child.pid)
            if child.poll() is not None:
                raise OSError("the private network ended during the look")
        finally:
            child.stdin.close()
            try:
                child.wait(timeout=1)
            except subprocess.TimeoutExpired:
                child.kill()


def open_outside(targets, proc):
    """Packets for the address of a card go through that card, as far as the firewall can tell."""
    inside = ["nsenter", f"--net={proc}/ns/net", "ip"]
    # A kernel without IPv6 needs only the first part.
    for needed, command in ((True, ["ip", "link", "add", SPACE, "type", "veth", "peer", "name", "out", "netns", proc.name]),
                            (True, ["ip", "addr", "add", f"{HERE}/30", "dev", SPACE]), (True, ["ip", "link", "set", SPACE, "up"]),
                            (True, [*inside, "addr", "add", f"{THERE}/30", "dev", "out"]), (True, [*inside, "link", "set", "out", "up"]),
                            (True, [*inside, "route", "add", "default", "via", HERE]),
                            (False, ["ip", "addr", "add", f"{HERE6}/126", "dev", SPACE, "nodad"]), (False, [*inside, "addr", "add", f"{THERE6}/126", "dev", "out", "nodad"]),
                            (False, [*inside, "-6", "route", "add", "default", "via", HERE6])):
        done = run(*command)
        if needed and done.returncode:
            return f"{' '.join(command)}: {done.stderr.strip()}"
    run("tc", "qdisc", "add", "dev", SPACE, "clsact")
    for card, address in targets:
        run("tc", "filter", "add", "dev", SPACE, "ingress", "protocol", "ipv6" if ":" in address else "ip", "flower", "dst_ip", address, "ip_proto", "tcp",
            "action", "mirred", "ingress", "redirect", "dev", card)
    done = run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", SPACE, "-f", str(proc / "root/tmp/key"))
    if done.returncode:
        return f"ssh-keygen: {done.stderr.strip()}"
    write(RUN / "keys/agent", f'restrict,from="{THERE},{THERE6}",command="echo {SPACE}" {read(proc / "root/tmp/key.pub")}\n', 0o644)
    return ""


def close(held=None):
    run("ip", "link", "del", SPACE, always=held is not None)
    if (Path("/run/netns") / SPACE).exists():
        run("ip", "netns", "del", SPACE, always=held is not None)
    if held is not None:
        os.close(held)


def login(proc, address):
    """2: it lets us in. 1: it asks for a key. 0: it does not answer. -1: it lets us in, and then nothing works. None: not measured."""
    done = run("nsenter", f"--net={proc}/ns/net", "ssh", "-F", "none", "-i", str(proc / "root/tmp/key"), "-o", "IdentitiesOnly=yes", *LOGIN, *STRANGER,
               "-o", "PermitLocalCommand=yes", "-o", "LocalCommand=echo entered", f"agent@{address}", "true")
    if SPACE in done.stdout:
        return 2
    if done.stderr == LATE or done.returncode == 127 or "nsenter:" in done.stderr:
        return None
    return -1 if "entered" in done.stdout else 1 if "Permission denied (" in done.stderr else 0


SAFE_KEY_OPTIONS = {
    "agent-forwarding", "no-agent-forwarding", "port-forwarding", "no-port-forwarding",
    "x11-forwarding", "no-x11-forwarding", "user-rc", "no-user-rc",
    "no-touch-required", "verify-required",
}
VALUED_SAFE_KEY_OPTIONS = {"permitopen", "permitlisten", "environment", "tunnel"}


def expiry_ok(value):
    utc = value.endswith(("Z", "z"))
    raw = value[:-1] if utc else value
    fmt = {8: "%Y%m%d", 12: "%Y%m%d%H%M", 14: "%Y%m%d%H%M%S"}.get(len(raw))
    if not fmt or not raw.isdigit():
        return False
    try:
        when = datetime.datetime.strptime(raw, fmt)
    except ValueError:
        return False
    if utc:
        when = when.replace(tzinfo=datetime.timezone.utc)
    return when.timestamp() > time.time()


def key_options(raw):
    """Normalized where/until options if authorized_keys options allow an interactive shell, else None."""
    if not raw:
        return ()
    parts, buf, quoted, escaped = [], [], False, False
    for ch in raw:
        if escaped:
            buf.append(ch)
            escaped = False
        elif ch == "\\" and quoted:
            escaped = True
        elif ch == '"':
            quoted = not quoted
            buf.append(ch)
        elif ch == "," and not quoted:
            parts.append("".join(buf))
            buf = []
        else:
            buf.append(ch)
    if quoted or escaped:
        return None
    parts.append("".join(buf))
    restricted, has_pty, scope = False, False, []
    for part in parts:
        if not part:
            return None
        name, sep, value = part.partition("=")
        name = name.lower()
        if sep and len(value) >= 2 and value[0] == '"' and value[-1] == '"':
            value = value[1:-1]
        if name == "restrict" and not sep:
            restricted = True
        elif name == "pty" and not sep:
            has_pty = True
        elif name == "from" and sep:
            if not value:
                return None
            if value != "*":
                scope.append(f"from={json.dumps(value)}")
        elif name == "expiry-time" and sep:
            if not expiry_ok(value):
                return None
            scope.append(f"expiry-time={json.dumps(value)}")
        elif name in SAFE_KEY_OPTIONS and not sep:
            continue
        elif name in VALUED_SAFE_KEY_OPTIONS and sep:
            continue
        else:
            return None
    return tuple(sorted(scope)) if not restricted or has_pty else None


def parse_key_line(line):
    line = line.strip()
    if not line or line.startswith("#"):
        return None
    if re.match(r"^(?:ssh|ecdsa|sk)-\S+[ \t]", line):
        opts, rest = "", line
    else:
        i, quoted, escaped = 0, False, False
        while i < len(line):
            ch = line[i]
            if escaped:
                escaped = False
            elif ch == "\\" and quoted:
                escaped = True
            elif ch == '"':
                quoted = not quoted
            elif ch in " \t" and not quoted:
                break
            i += 1
        if quoted or escaped or i >= len(line):
            return None
        opts, rest = line[:i], line[i:].lstrip(" \t")
    scope = key_options(opts)
    if scope is None:
        return None
    match = re.match(r"^((?:ssh|ecdsa|sk)-\S+)[ \t]+([A-Za-z0-9+/=]+)(?:[ \t]+(.*))?$", rest)
    if not match:
        return None
    key = f"{match[1]} {match[2]}"
    return (f"{','.join(scope)} {key}" if scope else key, (match[3] or "").strip())


KEY_SIG_ALGS = {
    "ssh-rsa": {"rsa-sha2-512", "rsa-sha2-256", "ssh-rsa"},
    "ssh-rsa-cert-v01@openssh.com": {"rsa-sha2-512-cert-v01@openssh.com", "rsa-sha2-256-cert-v01@openssh.com", "ssh-rsa-cert-v01@openssh.com"},
    "sk-ecdsa-sha2-nistp256@openssh.com": {"sk-ecdsa-sha2-nistp256@openssh.com", "webauthn-sk-ecdsa-sha2-nistp256@openssh.com"},
}


def key_type(key):
    parts = key.split()
    return next((parts[i] for i in range(len(parts) - 2, -1, -1) if parts[i].startswith(("ssh-", "ecdsa-", "sk-"))), parts[0] if parts else "")


def rsa_bits(key):
    """Bit length of an ssh-rsa (or ssh-rsa-cert-v01@openssh.com) public key modulus, or 0 if malformed."""
    try:
        parts = key.split()
        idx = next(i for i in range(len(parts) - 2, -1, -1) if parts[i].startswith(("ssh-", "ecdsa-", "sk-")))
        cert = "-cert-" in parts[idx]
        data = base64.b64decode(parts[idx + 1])
        off = 0
        for _ in range(4 if cert else 3):
            (n,) = struct.unpack_from(">I", data, off)
            off += 4
            if off + n > len(data):
                return 0
            field = data[off:off + n]
            off += n
        return int.from_bytes(field, "big").bit_length()
    except (StopIteration, IndexError, ValueError, struct.error):
        return 0


def strict_uids():
    """UIDs OpenSSH StrictModes accepts for agent's authorized_keys files and their parent folders."""
    uids = {0}
    with contextlib.suppress(KeyError):
        uids.add(pwd.getpwnam("agent").pw_uid)
    return uids


def agent_ids():
    """(uid, gids) of agent for permission checks, or (None, set()) if agent does not exist."""
    try:
        pw = pwd.getpwnam("agent")
    except KeyError:
        return None, set()
    return pw.pw_uid, {pw.pw_gid, *(g.gr_gid for g in grp.getgrall() if "agent" in g.gr_mem)}


def agent_can(st, bit, uid, gids):
    if st.st_uid == uid:
        return bool(st.st_mode & (bit << 6))
    if st.st_gid in gids:
        return bool(st.st_mode & (bit << 3))
    return bool(st.st_mode & bit)


def agent_readable(path, root_dir=None):
    """Whether agent can traverse every parent folder up to root_dir (or /) and read path."""
    uid, gids = agent_ids()
    try:
        if not agent_can(Path(path).stat(), 4, uid, gids):
            return False
    except OSError:
        return False
    paths = [Path(path)]
    if root_dir is None:
        real = Path(os.path.realpath(path))
        if real != paths[0]:
            paths.append(real)
    stop = Path(root_dir) if root_dir else None
    for p in paths:
        cur = p.parent
        while True:
            try:
                if not agent_can(cur.stat(), 1, uid, gids):
                    return False
            except OSError:
                return False
            if (stop and cur == stop) or cur.parent == cur:
                break
            cur = cur.parent
    return True


def strict_ok(path, stop=None, follow=True):
    """Whether OpenSSH StrictModes accepts path and its parent folders up to stop."""
    uids = strict_uids()
    cur = Path(os.path.realpath(path)) if follow else Path(path)
    stop_real = Path(os.path.realpath(stop)) if (stop and follow) else (Path(stop) if stop else None)
    while True:
        try:
            st = cur.stat()
        except OSError:
            return False
        if st.st_uid not in uids or (st.st_mode & 0o022):
            return False
        if stop_real and cur == stop_real:
            return True
        if cur.parent == cur:
            return True
        cur = cur.parent
        if stop_real and not (stop_real == cur or stop_real in cur.parents):
            return True


def match_pattern(pattern, value, is_addr=False):
    matched = False
    for item in pattern.split(","):
        neg = item.startswith("!")
        pat = item[1:] if neg else item
        hit = False
        if is_addr and "/" in pat:
            with contextlib.suppress(ValueError):
                hit = ipaddress.ip_address(value) in ipaddress.ip_network(pat, strict=False)
        else:
            hit = fnmatch.fnmatchcase(value, pat)
        if hit:
            if neg:
                return False
            matched = True
    return matched


def match_user(entry, user, addr):
    if "@" in entry:
        u_pat, h_pat = entry.split("@", 1)
        return match_pattern(u_pat, user) and match_pattern(h_pat, addr, is_addr=True)
    return match_pattern(entry, user)


def agent_groups():
    try:
        pw = pwd.getpwnam("agent")
    except KeyError:
        return set()
    groups = set()
    with contextlib.suppress(KeyError):
        groups.add(grp.getgrgid(pw.pw_gid).gr_name)
    groups.update(g.gr_name for g in grp.getgrall() if "agent" in g.gr_mem)
    return groups


def sshd_policy(system="", addr=""):
    """Effective sshd policy for agent from sshd -T. Returns (allowed, files, algorithms) or None on fallback."""
    config = f"{system}/etc/ssh/sshd_config"
    if not os.path.exists(config):
        return None
    addr = addr or "127.0.0.1"
    host = "localhost" if addr == "127.0.0.1" else addr
    sshd = shutil.which("sshd") or ("/usr/sbin/sshd" if os.access("/usr/sbin/sshd", os.X_OK) else "sshd")
    done = run(sshd, "-T", "-f", config, "-C", f"user=agent,host={host},addr={addr}")
    if done.returncode != 0 or not done.stdout:
        say(f"sshd -T failed for {config}: {(done.stderr or '').strip() or done.returncode}; falling back to reading the file")
        return None
    opts, lists = {}, {"allowusers": [], "denyusers": [], "allowgroups": [], "denygroups": []}
    for line in done.stdout.splitlines():
        parts = line.split(None, 1)
        if len(parts) < 2:
            continue
        key, val = parts[0].lower(), parts[1].strip()
        if key in lists:
            lists[key].extend(val.split())
        else:
            opts[key] = val
    if opts.get("pubkeyauthentication", "yes").lower() == "no":
        return False, [], set(), 0, True
    methods = opts.get("authenticationmethods", "any").lower().split()
    if "any" not in methods and "publickey" not in methods:
        return False, [], set(), 0, True
    if any(match_user(p, "agent", addr) for p in lists["denyusers"]):
        return False, [], set(), 0, True
    if lists["allowusers"] and not any(match_user(p, "agent", addr) for p in lists["allowusers"]):
        return False, [], set(), 0, True
    if lists["denygroups"] or lists["allowgroups"]:
        groups = agent_groups()
        if any(match_pattern(p, g) for p in lists["denygroups"] for g in groups):
            return False, [], set(), 0, True
        if lists["allowgroups"] and not any(match_pattern(p, g) for p in lists["allowgroups"] for g in groups):
            return False, [], set(), 0, True
    files = opts.get("authorizedkeysfile", ".ssh/authorized_keys .ssh/authorized_keys2").split()
    if files == ["none"]:
        return False, [], set(), 0, True
    algs = set(opts["pubkeyacceptedalgorithms"].split(",")) if "pubkeyacceptedalgorithms" in opts else None
    min_rsa = int(opts["requiredrsasize"]) if opts.get("requiredrsasize", "").isdigit() else 1024
    strict_modes = opts.get("strictmodes", "yes").lower() != "no"
    return True, files, algs, min_rsa, strict_modes


def named_keys(system="", addr=""):
    """The keys that sshd takes for the agent, without ours, each with its comment. Or those that it will take in another system."""
    policy = sshd_policy(system, addr)
    if policy is not None:
        allowed, files, algs, min_rsa, strict_modes = policy
        if not allowed:
            return {}
    else:
        files = [f for line in (re.findall(r"(?mi)^AuthorizedKeysFile\s+(.*)$", read(f"{system}/etc/ssh/sshd_config")) or [".ssh/authorized_keys"]) for f in line.split()]
        algs, min_rsa, strict_modes = None, 1024, True
    found = {}
    home_str = str(AGENT_HOME)
    home_real = Path(os.path.realpath(AGENT_HOME))
    for file in files:
        if file == "none":
            continue
        orig = Path(AGENT_HOME, file.replace("%%", "%").replace("%h", home_str).replace("%u", "agent"))
        is_etc = orig.parts[1] == "etc" if len(orig.parts) > 1 else False
        if is_etc:
            path = Path(f"{system}{orig}")
        elif RUN in orig.parents or os.path.realpath(orig).startswith("/nix/store/"):
            # A home profile can link this file, but sshd refuses a file in a folder that a group can write, like the store.
            continue
        else:
            path = orig
        if path.exists():
            if not agent_readable(path, Path(system) if is_etc and system else None):
                continue
            if strict_modes:
                p_real = Path(os.path.realpath(path))
                if is_etc:
                    stop = Path(system) / "etc" if system else None
                elif p_real == home_real or home_real in p_real.parents:
                    stop = home_real
                else:
                    stop = None
                if not strict_ok(path, stop, follow=not (is_etc and system)):
                    continue
        for line in read(path).splitlines():
            if parsed := parse_key_line(line):
                ktype = key_type(parsed[0])
                if algs is not None and not ((KEY_SIG_ALGS.get(ktype) or {ktype}) & algs):
                    continue
                if ktype in ("ssh-rsa", "ssh-rsa-cert-v01@openssh.com") and rsa_bits(parsed[0]) < min_rsa:
                    continue
                found[parsed[0]] = parsed[1]
    return found


def fingerprint(key):
    """As sshd writes it into the journal."""
    with contextlib.suppress(ValueError, IndexError):
        parts = key.split()
        blob = next((parts[i + 1] for i in range(len(parts) - 2, -1, -1) if parts[i].startswith(("ssh-", "ecdsa-", "sk-"))), parts[1])
        return "SHA256:" + base64.b64encode(hashlib.sha256(base64.b64decode(blob)).digest()).decode().rstrip("=")
    return key


def ip(*what):
    with contextlib.suppress(ValueError):
        return json.loads(run("ip", "-j", *what).stdout or "[]")
    return []


def cards():
    """What can lead to another machine: real cards, and what has the default route. With one address of each family."""
    default = {route.get("dev") for family in "46" for route in ip(f"-{family}", "route", "show", "default")}
    found = {}
    for card in ip("addr"):
        name = card.get("ifname", "?")
        if name in default or Path("/sys/class/net", name, "device").exists():
            addresses = {}
            for a in card["addr_info"]:
                if a["scope"] == "global" and not any(a.get(flag) for flag in ("temporary", "deprecated", "tentative", "dadfailed")):
                    addresses.setdefault("6" if a["family"] == "inet6" else "4", a["local"])
            found[name] = {"up": "UP" in card["flags"], "carrier": "LOWER_UP" in card["flags"], "addresses": addresses}
    return found


def defaults():
    """The default routes that can work, as card and router, for each family."""
    found = {}
    for family in "46":
        for route in ip(f"-{family}", "route", "show", "default"):
            for hop in route.get("nexthops", [route]):
                if route.get("type", "unicast") == "unicast" and not {"linkdown", "dead"} & set(hop.get("flags", [])):
                    found.setdefault(family, []).append([hop.get("dev", "?"), hop.get("gateway", "")])
    return found


def router(card, address):
    """A ping goes through the firewall, and the other one does not. Some routers answer only that."""
    answers = []
    together(*(lambda how=how, limit=limit: answers.append(run(how, "-c", "1", limit, "2", "-I", card, address).returncode)
               for how, limit in (("ping", "-W"), ("arping", "-w"))))
    return 0 in answers


# "asked" comes first: then we know that it is there, also when the rest hangs.
ASK = """echo asked
for to in %s ${SSH_CONNECTION%%%% *}; do
  echo "got $(ssh -o BatchMode=yes -o ConnectTimeout=2 -o ControlMaster=no -o ControlPath=none -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "agent@$to" cat %s 2>&1)" &
done
ip -o addr show scope global; wait"""


def ask(name, ours, known=()):
    """Asks another machine to log in here, with the keys that agents have on both, and to bring back a number that is new
    each time. 2: it can. 1: its key is refused. 0: it is there and cannot. None: it does not answer. And its addresses in our
    own network: without the internet, a tailnet is away."""
    results, number = [], read(NONCE)

    def one(to):
        more = ["-o", "StrictHostKeyChecking=accept-new"] if to == name else ["-o", f"HostName={to}", "-o", f"HostKeyAlias={name}", "-o", "StrictHostKeyChecking=yes"]
        done = run("runuser", "-u", "agent", "--", "env", "HOME=/home/agent", "ssh", *LOGIN, *more, name, ASK % (" ".join(ours), NONCE))
        lines = done.stdout.split("\n")
        level = None
        if "asked" in lines:
            level = 2 if number and done.returncode == 0 and f"got {number}" in lines else 1 if "Permission denied (" in done.stdout else None if done.returncode == 124 else 0
        results.append((level, re.findall(r"\binet6? ([0-9a-f.:]+)/", done.stdout)))

    together(*(lambda to=to: one(to) for to in (name, *known)))
    return max((level for level, _ in results if level is not None), default=None), [a for _, found in results for a in found][:4]


def together(*jobs):
    threads = [threading.Thread(target=job, daemon=True) for job in jobs]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()


def look(before=None):
    """Which ways in work now. With "before", only those that worked then. What could not be tested is None, and never a no:
    a test that fails says nothing about the login."""
    try:
        with within(LOOK), outside() as held:
            return look_now(before, held)
    except Exception as error:
        return unmeasured(str(error) or repr(error))


def unmeasured(why):
    return {"measured": False, "why": why, "at": uptime(), "own": None, "cards": {}, "others": {}, "keys": []}


def look_now(before, held):
    system = os.path.realpath(CURRENT)
    now = {"at": uptime(), "boot": read(BOOT), "system": system, "cards": cards(), "others": {}, "routers": [], "keys": [], "proven": [], "own": None,
           # Only an older release without agos-guard of its own cannot know the folder of our key.
           "knows": str(RUN) in read("/etc/ssh/sshd_config"), "older": not os.path.lexists(f"{system}/sw/bin/agos-guard")}
    routes = defaults()
    now["default"] = sorted(routes)
    if allowed(1) <= 0:
        raise TimeoutError(LATE)
    targets = [(name, family, address) for name, card in now["cards"].items() if card["up"] and card["carrier"] for family, address in card["addresses"].items()]
    for card in now["cards"].values():
        card["logins"] = {}
    others = before["others"] if before else {name: [] for name in read(CURRENT / "agos/others").split()}
    ours = [address for _, _, address in targets]

    def client():
        """What the last login from outside says, see logins()."""
        came = [] if before else logins(None)[0]
        address = before["client"] if before else came[-1][2] if came else ""
        way = run("ip", "route", "get", address).returncode if address else 2
        now["client"] = address if way == 0 else None if way in (124, 127) else ""
        keys = sorted(named_keys("", address or (ours[0] if ours else "")))
        now["keys"] = keys
        if not before:
            now["proven"] = known_to_work(keys, {key for _, key, _ in came})

    close()
    (RUN / "keys").mkdir(mode=0o755, exist_ok=True)
    (RUN / "keys").chmod(0o755)
    write(NONCE, secrets.token_hex(16), 0o644)
    with contextlib.ExitStack() as keep:
        try:
            proc = keep.enter_context(network(held))
        except OSError as error:
            # Other machines can still bring back the challenge.
            why = str(error) or repr(error)
        else:
            why = open_outside([(card, address) for card, _, address in targets], proc)
        together(client, *(lambda r=r: router(*r) and now["routers"].append(r) for family in routes.values() for r in family if r[1]),
                 *(lambda n=n, k=k: now["others"].update({n: ask(n, ours, k)}) for n, k in others.items()),
                 *([] if why else [lambda: now.update(own=login(proc, HERE)), *(lambda c=c, f=f, a=a: now["cards"][c]["logins"].update({f: login(proc, a)}) for c, f, a in targets)]))
        # Without its redirect, a login did not go through the card, and says nothing about it.
        redirected = run("tc", "filter", "show", "dev", SPACE, "ingress").stdout.split()
        for card, family, address in targets:
            if address not in redirected:
                now["cards"][card]["logins"][family] = None
    now["measured"] = now["own"] is not None or any(can == 2 for can, _ in now["others"].values())
    now["why"] = why or ("" if now["measured"] else LATE)
    if not before:
        # Only these can be lost.
        now["others"] = {name: known for name, (can, known) in now["others"].items() if can == 2}
    return now


def guess():
    """Instead of a look while the installer confirms. So the rule is that SSH must let the agent in, through any of these
    cards. Nobody knows which card or which other machine could be used before."""
    found, routes = cards(), defaults()
    for card in found.values():
        card["logins"] = dict.fromkeys(card["addresses"], 2) if card["up"] and card["carrier"] else {}
    came = logins(None)[0]
    addr = (came[-1][2] if came else "") or next((a for c in found.values() for a in c["addresses"].values()), "")
    mine = sorted(named_keys("", addr))
    return {"measured": True, "guessed": True, "own": 2, "cards": found, "others": {}, "client": "", "default": sorted(routes),
            "routers": [r for family in routes.values() for r in family if r[1] and router(*r)],
            "proven": known_to_work(mine, {key for _, key, _ in came}), "keys": mine}


def yes(level):
    return level is not None and level > 0


def need(ways):
    return 1 if ways.get("older") and not ways.get("knows") and ways.get("proven") else 2


def works(ways):
    """Could somebody log in?"""
    want = need(ways)
    if ways["others"] or any(level is not None and level >= want for card in ways["cards"].values() for level in card["logins"].values()):
        return True
    measured = [level for card in ways["cards"].values()
                if card["up"] and card["carrier"] and card["addresses"]
                for level in card["logins"].values() if level is not None]
    return not measured and ways["own"] is not None and ways["own"] >= want


def ssh_is_off(system):
    """The config says so, with "ssh: false", see compose/units.blood. Then nobody has to be able to log in."""
    return os.path.realpath(f"{system}/units/sshd.service") == "/dev/null"


def judge(before, now, working=(), entered=False):
    """Nothing when somebody can log in. Or what is wrong, and whose fault it is: "machine", only the "network", or a "key".
    "working": the keys of now that somebody has used. "entered": one of them on this system."""
    others = {name: now["others"].get(name, (None, []))[0] for name in before["others"]}
    if 2 in others.values():
        return None, ""
    if not now["measured"]:
        return f"nobody could test the login: {now['why']}", "network"
    machine = [f"{name} cannot log in here" for name, can in others.items() if can == 0]
    network = []
    # Somebody else has a key, and that is enough.
    key = [f"the SSH key of {name} does not open this machine any more" for name, can in others.items() if can == 1 and not entered]
    before_need = need(before)
    enough = lambda level: 1 if now.get("older") and not now["knows"] else 2
    had = {name: {f: level for f, level in card["logins"].items() if level is not None and level >= before_need} for name, card in before["cards"].items()}
    had = {name: logins for name, logins in had.items() if logins}
    if before.get("guessed") and any(yes(level) and level >= enough(2) for card in now["cards"].values() for level in card["logins"].values()):
        had = {}
    connected = {name for name in had if name in now["cards"] and all(now["cards"][name][k] for k in ("up", "carrier", "addresses"))}
    for name in sorted(connected):
        logins = now["cards"][name]["logins"]
        for family, level in had[name].items():
            # An IPv6 address comes from the router, and can go when that one does.
            if family not in logins and (family == "4" or not logins):
                network.append(f"{name} has no IPv{family} address")
            elif logins.get(family, 2) is None:
                network.append(f"nobody could test the login through {name}")
            elif logins.get(family, 2) < enough(level):
                machine.append(f"SSH does not {'let the agent in' if logins[family] else 'answer'} on {name} with IPv{family}")
        # What nobody could test is no login.
        if not machine and not network and not any(yes(level) and level >= enough(max(had[name].values())) for level in logins.values()):
            network.append(f"the address of {name} that let somebody in is gone")
    # A router that starts again takes the link, the address and the routes with it. The old system cannot bring them back.
    lost = [name for name in had if name not in connected and now["cards"].get(name, {}).get("up")]
    if had and not connected:
        (network if lost else machine).append("the network card has no connection" if lost else "no network card is on")
    elif connected:
        machine.extend(f"{name} is off" for name in sorted(had) if name in now["cards"] and not now["cards"][name]["up"])
    if before["own"] is not None and before["own"] >= before_need and now["own"] is not None and now["own"] < enough(before["own"]):
        machine.append("SSH does not let the agent in" if now["own"] else "SSH does not answer")
    if others and not works({**before, "others": {}}) and all(can is None for can in others.values()):
        network.append("no other machine answered")
    for family in before["default"]:
        if family not in now["default"] and (family == "4" or not now["default"]):
            # A lease that is renewed takes neither the address nor the route. So with all addresses it is this machine.
            (machine if not lost and any(family in now["cards"][name]["addresses"] for name in connected) else network).append(f"there is no default route for IPv{family}")
    if before["client"] and not now["client"]:
        (network if lost or now["client"] is None else machine).append("there is no route to the last one who logged in" if now["client"] == "" else "nobody could test the route to the last one who logged in")
    if before["routers"] and now["default"] and not now["routers"]:
        network.append("the router does not answer")
    if not machine and not network and set(before["keys"]) - set(now["keys"]) and not (set(before.get("proven", ())) | set(working)) & set(now["keys"]):
        key.append("no SSH key that is known to work opens this machine any more, and nobody has logged in with a new one")
    return "; ".join(machine + network + key) or None, "machine" if machine else "network" if network else "key" if key else ""


def logins(cursor, since=None):
    """Who logged in as the agent from outside since the last time: when, with which key, from where. That proves two things:
    this key works, and at that moment somebody could log in. It says nothing about now, and never makes a test good that fails."""
    done = run("journalctl", "--quiet", "--output=short-unix", "--show-cursor", "--identifier=sshd", "--identifier=sshd-session", "_UID=0",
               r"--grep=^Accepted \S+ for agent from ",
               f"--after-cursor={cursor}" if cursor else f"--since=@{int(since)}" if since is not None else "--since=-7d")
    own = {a["local"] for card in ip("addr") for a in card["addr_info"]}
    if not own:
        return [], cursor
    own |= {THERE, THERE6, "127.0.0.1", "::1"}
    found = re.search(r"(?m)^-- cursor: (.*)$", done.stdout)
    lines = re.findall(r"(?m)^(\d+\.\d+) \S+ \S+: Accepted \S+ for agent from (\S+) port \d+(?:.*?(SHA256:\S+))?", done.stdout)
    return [(float(at), key, address) for at, address, key in lines if address not in own], found[1] if found else cursor


def known_to_work(keys, used):
    return [key for key in keys if fingerprint(key) in used]


# What ran before.
def rules(table):
    """The policy and the lines of INPUT, and the names of all chains that somebody made."""
    lines = run(table, "-w", "2", "-S", seconds=3).stdout.splitlines()
    return {"policy": next((l.split()[-1] for l in lines if l.startswith("-P INPUT ")), None),
            "lines": [l for l in lines if l.startswith("-A INPUT ")], "chains": [l.split()[1] for l in lines if l.startswith("-N ")]}


def snapshot():
    """Only what somebody set. What comes from DHCP is asked for again, because it can be old by then."""
    units = run("systemctl", "list-units", "--type=service,socket", "--state=active", "--plain", "--no-legend", "--full").stdout
    return {
        "units": [line.split()[0] for line in units.splitlines() if line.strip()],
        "up": [name for name, card in cards().items() if card["up"]],
        "addresses": [[card["ifname"], f"{a['local']}/{a['prefixlen']}"] for card in ip("addr") for a in card["addr_info"]
                      if a["scope"] == "global" and a.get("valid_life_time", 0) == 2**32 - 1 and card["ifname"] != SPACE],
        "routes": {f: [r for r in run("ip", f"-{f}", "route").stdout.splitlines() if not re.search(r"\bproto (kernel|ra|dhcp)\b", r) and SPACE not in r] for f in "46"},
        "default": sorted(defaults()),
        "input": {table: rules(table) for table in ("iptables", "ip6tables")},
    }


def restore(before, seconds=3):
    """The services first: some of them make the network. Then only what is still missing."""
    shown = run("systemctl", "show", "--property=Id,LoadState,ActiveState,UnitFileState", *before["units"], seconds=2).stdout if before["units"] else ""
    stopped = []
    for text in shown.split("\n\n"):
        unit = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
        if unit.get("LoadState") == "loaded" and unit.get("ActiveState") in ("inactive", "failed") and unit.get("UnitFileState") != "transient":
            stopped.append(unit["Id"])
    if stopped:
        say(f"starting {' '.join(stopped)}")
        run("systemctl", "reset-failed", *stopped, seconds=1)
        run("systemctl", "start", *stopped, seconds=seconds)
    for name in before["up"]:
        if not cards().get(name, {"up": True})["up"]:
            say(f"turning on {name}")
            run("ip", "link", "set", name, "up")
    have = [[card["ifname"], f"{a['local']}/{a['prefixlen']}"] for card in ip("addr") for a in card["addr_info"]]
    for name, address in before["addresses"]:
        if [name, address] not in have:
            run("ip", "addr", "add", address, "dev", name, *([] if ":" in address else ["broadcast", "+"]))
    for family, routes in before["routes"].items():
        have = {route.split()[0] for route in run("ip", f"-{family}", "route").stdout.splitlines() if route}
        for route in routes:
            if route.split()[0] not in have:
                run("ip", f"-{family}", "route", "add", *[w for w in route.split() if w not in ("linkdown", "dead")])
    if set(before["default"]) - set(defaults()) or not any(card["addresses"] for card in cards().values()):
        # It comes from DHCP then. The connections of now go on.
        run("systemctl", "restart", "--no-block", *(unit for unit in DHCP if unit in before["units"]))


def restore_firewall(before, jumps=False):
    """The firewall of the old system makes its own rules again. Then the lines of INPUT that came or went since. A new
    jump to a chain can be from Tailscale or Docker, so it goes only as the last step, and only when its chain is new."""
    changed = False
    if not jumps:
        say("making the firewall again")
        run("systemctl", "restart", "firewall.service", seconds=3)
    for table, old in before["input"].items():
        now = rules(table)
        if not old["policy"] or not now["policy"]:
            continue
        current = list(now["lines"])
        for line in now["lines"]:
            words = shlex.split(line)
            target = words[words.index("-j") + 1] if "-j" in words else ""
            if line not in old["lines"] and (target not in now["chains"] or jumps and target not in old["chains"]):
                say(f"{table}: taking away {line}")
                if run(table, "-w", "2", "-D", *words[1:], seconds=3).returncode == 0 and line in current:
                    current.remove(line)
                changed = True
        if jumps:
            continue
        for i, line in enumerate(old["lines"]):
            if line not in current:
                words = shlex.split(line)
                pos = current.index(old["lines"][i - 1]) + 1 if i and old["lines"][i - 1] in current else next(
                    (current.index(r) for r in old["lines"][i + 1:] if r in current), len(current))
                cmd = ("-I", "INPUT", str(pos + 1), *words[2:]) if pos < len(current) else tuple(words)
                if run(table, "-w", "2", *cmd, seconds=3).returncode == 0:
                    current.insert(pos, line)
                changed = True
        if old["policy"] != now["policy"]:
            run(table, "-w", "2", "-P", "INPUT", old["policy"], seconds=3)
            changed = True
    return changed


# The steps of a trial.
def begin(new, by):
    """The caller has the lock of the switch. When this fails, nothing has changed, and nothing may."""
    new, current, old = os.path.realpath(new), os.path.realpath(CURRENT), load()
    trial = dict(old) if old else None
    if not trial:
        skip = SKIP.exists()
        SKIP.unlink(missing_ok=True)
        ways = guess() if installing() else baseline(current)
        if not ways["measured"]:
            if not skip:
                sys.exit(f"agos-guard: nobody could test whether you can log in here: {ways['why']}. To make the next change without a way back: agos guard skip")
            say(f"nobody could test whether you can log in here, so this change does not go back by itself: {ways['why']}")
            return
        if not works(ways):
            if any(level == 1 for level in (ways["own"], *(l for c in ways["cards"].values() for l in c["logins"].values()))):
                say("nothing proves that somebody can log in here now (SSH only refused our key). So this change does not go back by itself")
            else:
                say("nobody can log in here now. So nobody can lose that, and this change does not go back by itself")
            return
        for name, card in ways["cards"].items():
            if None in card["logins"].values() or (card["up"] and card["carrier"] and set(card["addresses"]) - set(card["logins"])):
                say(f"no login through {name} can be tested. When a change closes SSH only there, it does not go back by itself")
        trial = {"good": current, "before": snapshot(), "ways": ways, "changes": [], "menu": next_start() == current}
    # Only what was made since the last good one.
    changes = [] if new == trial["good"] else [*(c for c in trial["changes"] if c != new), new]
    wait = os.environ.get("AGOS_GUARD_WAIT")
    addr = trial["ways"].get("client") or next((a for c in trial["ways"]["cards"].values() for a in c["addresses"].values()), "")
    had, stay = named_keys(current, addr), named_keys(new, addr)
    now = uptime()
    seen = float(read(SEEN) or 0) if old else 0
    key_since = old["key_since"] if old and old.get("key_since") and seen <= old["key_since"] else now
    same_keys = bool(old) and set(had) == set(stay)
    kept = set(had) & set(stay)
    kept_fps = {fingerprint(k) for k in kept}
    confirmed = {fp: {**info, "system": new} for fp, info in ((old or {}).get("confirmed") or {}).items()
                 if info.get("system") == current and fp in kept_fps}
    unproven = kept if not old or old["ways"]["others"] else kept - set(old["ways"].get("proven", ()))
    if old and {fingerprint(k) for k in unproven} - confirmed.keys():
        since_key = old.get("keyed") or CURRENT.lstat().st_mtime
        with within(1):
            recent = logins(None, since=since_key)[0]
        for when, fp, _ in recent:
            if when > since_key and fp in kept_fps and when > confirmed.get(fp, {}).get("at", 0):
                confirmed[fp] = {"at": when, "system": new}
    trial.update(want=new, attempts=0, keyed=(old.get("keyed") or CURRENT.lstat().st_mtime) if same_keys else 0, confirmed=confirmed, by=by, since=now, key_since=key_since, boot=read(BOOT), changes=changes, last=current, restarted="", why="", waits=installing(),
                 holder=owner("/proc/self/fd/9"), ours=int(wait or OURS), network=int(wait or NETWORK), key=int(wait or KEY))
    try:
        if not old:
            pin(trial["good"])
        reserve()
        keep(trial)
        on_disk(trial)
        write(COPY, json.dumps(trial))
        if not old:
            write(SEEN, str(now))
        start_watcher()
    except Exception as error:
        if old:
            save(old)
        else:
            end()
        sys.exit(f"agos-guard: nobody would look after this change: {error}")
    if trial["waits"]:
        say("the install over SSH is not confirmed yet. Until then, nothing goes back. After it, SSH must let the agent in through one of the network cards")
    if ssh_is_off(new):
        say("this config turns SSH off. Nobody can log in after this change, and it does not go back for that")
        return
    full = max(0, trial["key"] - STEP)
    left = max(0, min(full, int(max(seen + trial["network"], key_since + trial["key"]) - STEP - now))) if key_since < now else full
    soon = f" within {left} seconds {'from now' if key_since < now else 'after this change'}, or it goes back"
    if not trial["ways"]["keys"]:
        say("no SSH key here can be judged. When a change replaces the SSH keys, it does not go back by itself")
    elif set(trial["ways"]["keys"]) - set(stay) and not (set(trial["ways"].get("proven", ())) & set(stay) or any(fingerprint(k) in confirmed for k in stay)):
        names = ", ".join(name or fingerprint(key) for key, name in stay.items())
        say((f"of the SSH keys that stay, none was used here in 7 days: {names}. Log in with one of them" if stay else "no SSH key stays. Log in") + soon)
    elif trial["ways"]["others"] and set(had) - set(stay):
        say(f"an SSH key goes away. If it is the only one of another machine ({', '.join(trial['ways']['others'])}), log in with a key that stays{soon}")


def baseline(current):
    """How somebody can log in before the change. Twice, when nobody could test it."""
    with lock(LOCKS / "look"):
        ways = json.loads(read(WAYS) or "{}")
    if ways.get("system") == current and ways.get("boot") == read(BOOT) and uptime() - ways["at"] <= 60 and ways["measured"] and works(ways):
        return ways
    ways = look()
    return ways if ways["measured"] else look()


def pin(good):
    """The tools of the good system, because the new ones can be broken. A release without them gets ours."""
    TOOLS.mkdir(mode=0o700, exist_ok=True)
    ours = {"agos-guard": sys.argv[0], "agos-activate": os.environ["AGOS_ACTIVATE"]}
    theirs = {name: f"{good}/sw/bin/{name}" for name in ours}
    for name, path in (theirs if all(os.access(path, os.X_OK) for path in theirs.values()) else ours).items():
        (TOOLS / name).unlink(missing_ok=True)
        (TOOLS / name).symlink_to(os.path.realpath(path))


def reserve():
    """Space for the way back, on a disk that the change fills."""
    if not RESERVE.exists() or RESERVE.stat().st_blocks * 512 < RESERVED:
        with open(os.open(RESERVE, os.O_WRONLY | os.O_CREAT, 0o600), "wb") as file:
            os.posix_fallocate(file.fileno(), 0, RESERVED)


def start_watcher():
    """Only root can have the lock, so whoever has it watches. Otherwise it is there when systemd says so."""
    for _ in range(3):
        with lock(LOCKS / "watch", wait=False) as free:
            pass
        if not free:
            return
        done = run("systemd-run", "--quiet", "--collect", f"--unit=agos-guard-{int(uptime() * 1000)}", "--description=Go back when nobody can log in",
                   "--service-type=notify", "--property=NotifyAccess=main", "--property=Restart=on-failure",
                   "--property=RestartForceExitStatus=SIGHUP SIGINT SIGTERM SIGPIPE", "--property=RestartSec=1",
                   "--property=WatchdogSec=20", "--property=StartLimitIntervalSec=0", "--property=OOMScoreAdjust=-900",
                   "--property=SyslogIdentifier=agos-guard", str(TOOLS / "agos-guard"), "watch", seconds=10)
        if done.returncode == 0:
            return
        time.sleep(0.2)
    raise OSError(done.stderr.strip() or "the service does not start")


def ready():
    """Tells systemd that we watch now, and enables watchdog pings when systemd asks for them."""
    global NOTIFY, WATCHDOG_EVERY, LAST_HEARTBEAT
    NOTIFY = os.environ.pop("NOTIFY_SOCKET", "")
    usec = os.environ.pop("WATCHDOG_USEC", "")
    pid = os.environ.pop("WATCHDOG_PID", "")
    WATCHDOG_EVERY = int(usec) / 3e6 if usec.isdigit() and int(usec) > 0 and pid in ("", str(os.getpid())) else 0.0
    LAST_HEARTBEAT = uptime()
    notify("READY=1")


def owner(fd):
    """Who took the lock of the switch that this open file has. Its children have it too, and it can be gone itself."""
    with contextlib.suppress(OSError):
        if os.readlink(fd) == str(SWITCH_LOCK):
            found = re.search(r"\bFLOCK\s+ADVISORY\s+(?:WRITE|READ)\s+(\d+)", Path(str(fd).replace("/fd/", "/fdinfo/")).read_text())
            return int(found[1]) if found else None
    return None


def holders():
    """Who has the lock of the switch, and from whom. Who only waits for it has the file open too, but no lock."""
    return {int(fd.parts[2]): of for fd in Path("/proc").glob("[0-9]*/fd/*")
            if int(fd.parts[2]) != os.getpid() and (of := owner(fd)) is not None}


def take_switch_lock(trial, patience):
    """Who made the change that we judged gets some seconds, and is ended then. Somebody else may be repairing, and has until
    "patience". Nothing when there is another trial: look at that first. Who was ended and does not go away hangs in the
    kernel and does nothing any more, so we go on. Meanwhile, who waits for this lock lets us go first, see activate.sh."""
    try_to(write, FIRST, "", 0o644)
    file = open(os.open(SWITCH_LOCK, os.O_RDWR | os.O_CREAT, 0o600), "r+")
    start, last = uptime(), {}
    while True:
        with contextlib.suppress(BlockingIOError):
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return file
        if (load() or {}).get("since") != trial["since"]:
            file.close()
            return None
        now = holders()
        mine = set(now.values()) <= {trial["holder"], os.getpid()}
        until = start + GRACE if mine else max(start + GRACE, patience)
        if uptime() >= until:
            # Not who has it only for a moment, to see that we go first.
            for pid in (pid for pid, of in now.items() if last.get(pid) == of):
                with contextlib.suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGKILL)
            if uptime() >= until + 1:
                with contextlib.suppress(BlockingIOError):
                    fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    return file
                say("who has the lock of the switch was ended, and does not go away")
                file.close()
                return False
        last = now
        heartbeat()
        time.sleep(0.2)


@contextlib.contextmanager
def alone(judged, patience):
    """The lock of the switch and the trial, or nothing when it is not the one any more that was judged."""
    file = take_switch_lock(judged, patience)
    try:
        trial = load() if file is not None else None
        yield file, trial if trial and trial["since"] == judged["since"] else None
    finally:
        if file:
            file.close()
        FIRST.unlink(missing_ok=True)


def go(step, trial, file, why, spare, lost):
    """To the system that must be live. "back": from now on that is the good one. "spare": seconds for what comes after the
    switch. "lost": in this trial, somebody could not log in, or nobody could test it."""
    began = uptime()
    trial["lost"] = lost or trial.get("lost", False)
    RESERVE.unlink(missing_ok=True)
    if step == "back":
        trial.update(want=trial["good"], by="guard", since=began, why=why, attempts=0)
        save(trial)
        say(f"going back to {trial['good']}: {why}")
        try_to(explain, trial)
    if not arrived(trial["want"], trial["menu"]):
        # The first one must fit into the 90 s. What failed then can be slow, and no restart helps before "good" is the default.
        most = min(BACK * 2 ** trial["attempts"], TRIAL)
        trial["attempts"] += 1
        save(trial)
        env = {**os.environ, "AGOS_STEP": str(max(8, most // 3)), "AGOS_MENU": "1" if trial["menu"] else ""}
        if file:
            # The number that agos-activate expects when somebody has the lock for it. Afterwards it is only reserved again:
            # a second number would keep the lock when "file" is closed, and nobody could ever switch again.
            os.dup2(file.fileno(), 9)
            try:
                done = run(str(TOOLS / "agos-activate"), "--back", trial["want"], seconds=most,
                           env={**env, "AGOS_LOCKED": "1"}, pass_fds=(9,))
            finally:
                reserve_number()
        else:
            env.pop("AGOS_LOCKED", None)
            done = run(str(TOOLS / "agos-activate"), "--back", trial["want"], "--unlocked", seconds=most, env=env)
        say((done.stdout + done.stderr).strip())
    if trial["want"] == trial["good"]:
        with within(max(AFTER, spare - uptime())):
            # It refuses everybody until it has started. Without a login that failed, or when this switch back started it already, that is for nothing.
            if trial["lost"] and not sshd_is_new(trial, began):
                run("systemctl", "restart", "--no-block", "sshd.service")
            restore(trial["before"])


def reserve_number():
    """Nobody else here may get 9, the number of the lock for agos-activate: who has it would close the lock, see outside()."""
    null = os.open("/dev/null", os.O_RDWR)
    if null != 9:
        os.dup2(null, 9, inheritable=False)
        os.close(null)


def sshd_is_new(trial, since=None):
    """sshd blocks an address after some logins that failed. Only one that started since we went back has forgotten them."""
    if "sshd.service" not in trial["before"]["units"]:
        return True
    started = run("systemctl", "show", "--property=ActiveEnterTimestampMonotonic", "--value", "sshd.service").stdout.strip()
    return started.isdigit() and uptime() - (time.monotonic() - int(started) / 1e6) >= (trial["since"] if since is None else since)


def explain(trial):
    write(REASON, f"{' '.join(trial['changes'])} went back to {trial['good']}: {trial['why']}\n")
    # The updater would install this release again in 10 minutes. Only when the update was the last change: after another
    # one, nobody knows which it was. Then the updater tries the release again, and it gets a trial of its own.
    version = read(f"{trial['changes'][-1]}/etc/agos/version") if trial["changes"] else ""
    if version and version != read(f"{trial['last']}/etc/agos/version"):
        write(FAILED_RELEASE, version + "\n", 0o644)


def repair(before, ways, fresh=False):
    say("the old system is live, and still nobody can log in. Repairing")
    with within(4):
        restore_firewall(before)
    if not fresh:
        with within(3):
            restore(before, 3)
    after = look(ways)
    if not after["measured"]:
        return None
    if judge(ways, after)[1] == "machine" and restore_firewall(before, jumps=True):
        return None
    return after


def restart(trial):
    """Once, and only when the disk says that it was once. Otherwise the machine could restart for ever."""
    if not is_default(trial["good"], trial["menu"]):
        say("no restart, because it would start another system than the old one")
        return False
    trial["restarted"] = trial["boot"]
    if not save(trial) or json.loads(read(STATE) or "{}").get("restarted") != trial["boot"]:
        say("still nobody can log in. No restart, because the disk does not take the note that there was one")
        return False
    say("still nobody can log in, so this machine restarts")
    # write() already synced STATE and its folder; keep sync bounded.
    run("sync", "-f", str(STATE), seconds=2)
    # Without waiting for the services: one of them can be the reason.
    run("systemctl", "reboot", "--force", seconds=5)
    heartbeat()
    time.sleep(10)
    SYSRQ.write_text("b")
    return True


def nap(seconds):
    """Until the trial ends, at most."""
    until = uptime() + seconds
    while uptime() < until and (COPY.exists() or STATE.exists()):
        heartbeat()
        time.sleep(0.2)


def one_look(trial, cursor, seconds):
    """Everything that the decision needs, at once."""
    facts = {"came": ([], cursor), "ways": unmeasured("the look failed")}
    with within(seconds):
        together(lambda: facts.update(came=logins(cursor)), lambda: facts.update(ways=look(trial["ways"])))
    return facts["ways"], *facts["came"]


def ago(when):
    """A time of the clock as seconds since the start of the machine. Never later than now, also when somebody set the clock."""
    return uptime() - max(0, time.time() - when)


def watch():
    # Before the first file and the first thread.
    reserve_number()
    with lock(LOCKS / "watch", wait=False) as mine:
        if not mine:
            ready()
            return
        FIRST.unlink(missing_ok=True)
        trial = load()
        if trial and trial["boot"] != read(BOOT):
            with lock(SWITCH_LOCK):
                trial = load()
                if trial:
                    now_boot = uptime()
                    trial.update(boot=read(BOOT), since=now_boot, key_since=now_boot)
                    save(trial)
        elif trial:
            with lock(SWITCH_LOCK, wait=False) as free:
                if free and (trial := load()):
                    try_to(write, COPY, json.dumps(trial))
        ready()
        # "came": the last login with each key. "looks": how many since "seen" say that nobody can log in.
        cursor, came, looks, due, key_due = None, {}, 0, None, None
        seen = float(read(SEEN) or uptime())
        whole, tried, told, repaired, went, since, lost, reused = uptime(), 0, 0, 0, 0, None, False, None
        while True:
            heartbeat()
            at, trial = uptime(), load()
            if trial and (trial["waits"] or installing()):
                seen = whole = at
                try_to(write, SEEN, str(at))
                with lock(SWITCH_LOCK, wait=False) as free:
                    trial = load() if free else None
                    if trial and trial["waits"] != installing():
                        trial.update(waits=installing(), since=at)
                        save(trial)
                nap(1)
                continue
            if trial and at - trial["since"] < SWITCH:
                with lock(SWITCH_LOCK, wait=False) as free:
                    pass
                if not free:
                    time.sleep(0.1)
                    continue
            if trial:
                now, began = switch_of(trial), at
                home = trial["want"] == trial["good"]
                if trial["since"] != since:
                    since, tried, told, repaired = trial["since"], 0, 0, 0
                    if home:
                        looks, due, key_due = 0, None, None
                if reused and reused[0] == (since, now):
                    ways, new, began = reused[1], [], reused[1].get("at", at)
                else:
                    ways, new, cursor = one_look(trial, cursor, LOOK if home else min(LOOK, max(4, (due or seen + trial["network"]) - at)))
                reused = None
                heartbeat()
                interactive = {fingerprint(k) for k in (ways["keys"] if ways["measured"] else named_keys())} if new else set()
                for when, key, _ in new:
                    if when > CURRENT.lstat().st_mtime >= came.get(key, 0):
                        say(f"somebody logged in to this system with {key or 'something else than a key'}")
                    came[key] = max(when, came.get(key, 0))
                    # Only a login with an interactive key advances seen.
                    if key in interactive and ways["own"] != -1 and ago(when) > seen:
                        seen, looks, key_due = ago(when), 0, None
            with lock(SWITCH_LOCK, wait=False) as free:
                trial = load()
                if not trial:
                    if free:
                        # Before the lock of the switch: who begins a trial then sees that nobody watches.
                        fcntl.flock(mine, fcntl.LOCK_UN)
                        return
                    time.sleep(0.2)
                    continue
                if trial["since"] != since or switch_of(trial) != now:
                    continue
                if free and not COPY.exists():
                    try_to(write, COPY, json.dumps(trial))
                since_key = trial["keyed"] or CURRENT.lstat().st_mtime
                cur_sys = os.path.realpath(CURRENT)
                confirmed = dict(trial.get("confirmed") or {})
                fresh_keys = [key for key in known_to_work(ways["keys"], came) if came[fingerprint(key)] > since_key]
                if free and cur_sys == trial["want"] and fresh_keys:
                    changed_confirmed = False
                    for key in fresh_keys:
                        fp = fingerprint(key)
                        if confirmed.get(fp, {}).get("system") != cur_sys:
                            confirmed[fp] = {"at": came[fp], "system": cur_sys}
                            changed_confirmed = True
                    if changed_confirmed:
                        trial["confirmed"] = confirmed
                        save(trial)
                kept = {fp for fp, info in confirmed.items() if info.get("system") == cur_sys and info.get("at", 0) > 0}
                working = [key for key in ways["keys"] if fingerprint(key) in kept or came.get(fingerprint(key), 0) > since_key]
                entered = bool(working)
                wrong, fault = (None, "") if ssh_is_off(trial["want"]) else judge(trial["ways"], ways, working, entered)
                there = arrived(trial["want"], trial["menu"])
                if wrong:
                    looks += ways["measured"]
                else:
                    if looks:
                        say("somebody can log in again")
                    seen, looks, key_due = max(seen, began), 0, None
                lost = lost or trial.get("lost", False) or bool(wrong)
                try_to(write, SEEN, str(seen))
                if there or not free:
                    whole = at
                at, due = uptime(), seen + trial["network"]
                if fault == "key":
                    base = trial.get("key_since", since)
                    if free and key_due is None:
                        key_due = min(ago(now[-1]), base + BEGINS) + trial["key"]
                    due = max(due, min(key_due if key_due is not None else min(at, base + BEGINS) + trial["key"], base + BEGINS + trial["key"]))
                step = decide(trial, wrong, fault == "machine", looks > 1, there, bool(free), at, began, seen, due, whole, tried, repaired, went)
                if step == "end" and lost and trial["by"] == "guard" and at - since < TRIAL and not sshd_is_new(trial):
                    run("systemctl", "restart", "sshd.service", seconds=10)
                    step = "wait"
                if step == "end":
                    say("the trial is over: somebody can log in")
                    end()
                    fcntl.flock(mine, fcntl.LOCK_UN)
                    return
            if wrong:
                say(f"nobody can log in since {uptime() - seen:.0f} s: {wrong}")
            elif not there and tried != told:
                told = tried
                say(f"somebody can log in, but {trial['want']} is not complete or not the default. Another attempt comes in {TRIAL} s")
            if step == "wait":
                nap(2 if wrong else min(5, trial["ours"] / 3))
                continue
            with alone(trial, at + 20 if home else due) as (file, trial):
                if not trial:
                    continue
                if (uptime() > at + 1 or fault == "key") and ways["own"] != -1:
                    # It took a while, or a key login came during the look. Who came meanwhile moves the time, and the next look reads that.
                    with within(1):
                        recent = logins(cursor)[0]
                        if recent:
                            allowed_keys = {fingerprint(k) for k in (ways["keys"] if ways["measured"] else named_keys())}
                            if any(key in allowed_keys for _, key, _ in recent):
                                continue
                if step == "restart":
                    if restart(trial):
                        return
                    # Nothing is left but to try the other two again.
                    tried = repaired = 0
                elif step == "repair":
                    with within(10):
                        checked = repair(trial["before"], trial["ways"], went > repaired)
                    repaired = uptime()
                    if isinstance(checked, dict) and checked.get("measured"):
                        reused = ((since, switch_of(trial)), checked)
                else:
                    tried = uptime()
                    go(step, trial, file, wrong or "the switch to it was cut off", seen + OURS_END if fault == "machine" else 0, lost)
                    went = uptime()
            if step == "restart":
                nap(5)


def status():
    trial = load()
    if trial and trial["want"] != trial["good"]:
        left = TRIAL - (uptime() - trial["since"])
        changes = trial.get("changes") or [trial["want"]]
        print(f"{' '.join(changes)} {'are' if len(changes) > 1 else 'is'} on trial" + (", when the install over SSH is confirmed" if trial["waits"] else f" for {max(left, 0):.0f} more seconds"))
        print(f"The way back is {trial['good']}")
    elif trial:
        print(f"going back to {trial['good']} is not finished yet" + (f" (from {' '.join(trial['changes'])})" if trial.get("changes") else ""))
    else:
        print("nothing is on trial")
    if REASON.exists():
        print(f"The last time: {read(REASON)}")


def main():
    if os.geteuid() != 0:
        os.execv("/run/wrappers/bin/sudo", ["sudo", "-n", *sys.argv])
    folders()
    what = sys.argv[1:]
    if what and what[0] in ("watch", "look", "begin", "accept"):
        # A restart without a trial, a skipped look and a cached baseline can all return without looking.
        with lock(LOCKS / "outside", wait=False) as free:
            if free:
                revoke()
    if what == ["look"]:
        with lock(LOCKS / "look"):
            if not COPY.exists() and not installing():
                write(WAYS, json.dumps(look()))
    elif len(what) == 3 and what[0] == "begin" and what[2] in ("apply", "undo"):
        begin(*what[1:])
    elif what == ["restore"]:
        trial = load()
        # What ran before belongs to the good system, and to no other one.
        if trial and os.path.realpath(CURRENT) == trial["good"]:
            restore(trial["before"])
    elif what == ["accept"]:
        with lock(SWITCH_LOCK):
            trial = load()
            if trial and not arrived(trial["want"], trial["menu"]):
                sys.exit("agos-guard: the last switch is not complete. Run agos apply again")
            with within(LOOK + STEP), outside(look=False):
                end()
    elif what == ["skip"]:
        write(SKIP, "")
    elif what == ["watch"]:
        watch()
    elif not what:
        status()
    else:
        sys.exit("usage: agos-guard [accept | skip | look | begin SYSTEM apply|undo | restore | watch]")


if __name__ == "__main__":
    main()
