"""Takes a change back when nobody can log in any more.
  agos-guard                  what is on trial, and why the last change went back
  agos-guard accept           ends the trial: the system that runs is the new way back
  agos-guard look             finds out who can log in now. "agos apply" runs it while it reads the config
  agos-guard begin SYSTEM BY  before a switch to SYSTEM, by "apply" or "undo". Fails when nothing would look after it
  agos-guard restore          after a change that failed: starts what ran before, and puts the network back
  agos-guard watch            the service that looks. It goes on without the one who made the change

The trial is one file, and each write replaces all of it. It says what somebody wants, and never what was done:
  good, before, ways   the way back, what ran there, and the logins that worked there. They never change
  want, by, since      the system that must be live, who wants it (apply, undo, guard), and since when
  changes              every system since "good", because they all go back together
  boot, restarted      the start of the machine that "since" belongs to, and the one that we ended with a restart
Whether "want" is live and the default is looked up each time. Who writes the trial has the lock of the switch."""
import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import secrets
import shlex
import signal
import socket
import subprocess
import sys
import threading
import time

# Seconds without a login, until the machine goes back. When it is the machine itself that refuses, a restart
# must fit into the 90 s of S5.1 too. When only the network is silent, maybe a router starts again.
OURS, NETWORK = 30, 65
# Until then, going back must be done: after it comes the restart, or the 90 s are over.
OURS_END, NETWORK_END = 55, 88
TRIAL = 300
HANGS = 600  # no switch takes that long
STEP = 6  # one command, or the time that a card needs for its connection
LOOK = 9  # all commands of one look together
SWITCH = 5  # most switches are done by then. A look before the end of one would say nothing, and make it slower
# Not below /var/lib: there, a service can take a folder of any name for itself.
HOME = Path("/nix/var/agos-guard")
STATE, REASON, RESERVE, TOOLS = HOME / "trial.json", HOME / "went-back", HOME / "reserve", HOME / "tools"
FAILED_RELEASE = Path("/var/lib/agos/failed-release")
ROOTS = Path("/nix/var/nix/gcroots/agos-trial")
# What only this start of the machine needs. Everybody may look into the folder, because sshd reads the key as the agent.
RUN = Path("/run/agos-guard")
LOCKS, COPY, SEEN, FIRST, NONCE, WAYS = RUN / "locks", RUN / "trial.json", RUN / "seen", RUN / "first", RUN / "nonce", RUN / "ways.json"
SWITCH_LOCK = Path("/run/agos-activate.lock")
CURRENT, DEFAULT, LIVE = Path("/run/current-system"), Path("/nix/var/nix/profiles/system"), Path("/run/agos-live")
GRUB, LOADER = Path("/boot/grub/grub.cfg"), Path("/boot/loader")
# An install over SSH is not confirmed yet, and decides for itself.
INSTALLER = Path("/.agos-remote/confirm")
# Addresses for documentation, which no network has.
HERE, THERE, HERE6, THERE6, SPACE = "198.51.100.1", "198.51.100.2", "2001:db8:a905::1", "2001:db8:a905::2", "agos-guard"
LOGIN = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=3"]
STRANGER = ["-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR"]
BOOT, SYSRQ = Path("/proc/sys/kernel/random/boot_id"), Path("/proc/sysrq-trigger")
DHCP = ("dhcpcd.service", "NetworkManager.service", "systemd-networkd.service")
RESERVED = 16 * 2**20
# When everything that runs now must end, see run().
end_at = None
# When the look that runs now must end, see look().
look_end = None


def run(*command, seconds=STEP, **more):
    """Never fails and never hangs: what does not answer has the status 124, and what is not there 127."""
    if end_at is not None:
        seconds = min(seconds, max(1, end_at - uptime()))
    if look_end is not None:
        seconds = min(seconds, look_end - uptime())
        if seconds <= 0:
            return subprocess.CompletedProcess(command, 124, "", "no time left")
    try:
        return subprocess.run(command, stdin=None if "input" in more else subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=seconds, **more)
    except subprocess.TimeoutExpired as late:
        said = late.stdout or ""
        return subprocess.CompletedProcess(command, 124, said if isinstance(said, str) else said.decode(errors="replace"), "no answer")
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
    """On the disk, all of it or nothing."""
    path.parent.mkdir(parents=True, exist_ok=True)
    new = path.with_name(path.name + ".new")
    with open(os.open(new, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode), "w") as file:
        file.write(text)
        file.flush()
        os.fsync(file.fileno())
    new.replace(path)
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
    RUN.mkdir(mode=0o755, exist_ok=True)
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
    Nothing when we cannot know it."""
    text = read(GRUB)
    if not text:
        named = re.search(r"(?m)^(?:preferred|default) ([^*\s]+)$", read(LOADER / "loader.conf"))
        # With a count of its starts, an entry has a longer name.
        text = "\n".join(read(entry) for entry in (LOADER / "entries").glob(f"{named[1].removesuffix('.conf')}*.conf")) if named else ""
    found = re.search(r"\binit=(\S+)/init\b", text)
    return os.path.realpath(found[1]) if found else ""


def is_default(system, menu=True):
    """"menu": the boot menu named our system before the change. One that somebody else wrote says nothing."""
    return os.path.realpath(DEFAULT) == system and (not menu or next_start() in ("", system))


def arrived(system, menu=True):
    """It runs, it is the default, and no switch stopped halfway: then /run/agos-live has more names, see activate.sh."""
    live = read(LIVE).split()
    return os.path.realpath(CURRENT) == system and is_default(system, menu) and (set(live) <= {system} or live[-2:] == [system] * 2)


def switch_of(trial):
    """What a look belongs to, and when that switch did its last step. When this is another one at the end of the look,
    somebody has switched, and it says nothing."""
    at = 0
    for path in (LIVE, CURRENT):
        with contextlib.suppress(OSError):
            at = max(at, path.lstat().st_mtime)
    return trial["since"], os.path.realpath(CURRENT), read(LIVE), at


def was_restarted(trial):
    """A restart that we only wanted, in this start of the machine, does not count."""
    return trial["restarted"] not in ("", trial["boot"])


def decide(trial, wrong, ours, there, free, at, seen, whole, tried, repaired, stuck=False):
    """What to do now. Times are seconds since the start of the machine.
    wrong    why nobody can log in, or nothing. "ours": this machine refuses, and it is not only the network
    there    arrived(want). free: nobody switches now
    seen     the last time that a login worked. whole: the last time that it was there, or that somebody switched
    tried    the last time that we went to "want". repaired: the last time that we repaired
    stuck    somebody has the lock of the switch, and we could not end them"""
    home = trial["want"] == trial["good"]
    if not wrong:
        if there:
            return "end" if free and (home or at - trial["since"] >= TRIAL) else "wait"
        if not free:
            return "back" if at - trial["since"] >= HANGS and not home else "wait"
        if at - whole < trial["ours"] or tried and at - tried < TRIAL:
            return "wait"
        return "go" if home or trial["by"] == "undo" else "back"
    if stuck and not was_restarted(trial) and at - seen >= trial["ours"] - STEP:
        return "restart"
    if not home:
        return "back" if at - seen >= (trial["ours"] if ours else trial["network"]) - STEP else "wait"
    # From here on only the old system. An undo gets its time, unless it was cut off.
    if trial["by"] != "guard" and (there or not free) and at - seen < trial["ours"] - STEP:
        return "wait"
    lost_for = at - seen
    wants_restart = not was_restarted(trial) and lost_for >= trial["ours"] + 15 and (ours or not there or at - trial["since"] >= TRIAL)
    if not there:
        return "restart" if wants_restart and tried else "go" if not tried or at - tried >= STEP else "wait"
    if repaired > seen and wants_restart:
        return "restart"
    # A card that going back has turned on needs some seconds for its connection.
    if tried and at - tried < STEP:
        return "wait"
    return "repair" if repaired <= seen or at - repaired >= OURS else "wait"


# Who can log in?
@contextlib.contextmanager
def outside(targets):
    """A network of its own on this machine, and a key that opens only from there, runs only "echo", and is in memory
    until the end of this. A login from there goes through the firewall, as one from another machine does. Each address
    of a card gets its packets through that card, as far as the firewall can tell. One program at a time has it."""
    global look_end
    with lock(LOCKS / "outside"):
        try:
            open_outside(targets)
            yield
        finally:
            look_end = None
            close()


def open_outside(targets):
    close()
    for command in (["netns", "add", SPACE], ["link", "add", SPACE, "type", "veth", "peer", "name", "out", "netns", SPACE],
                    ["addr", "add", f"{HERE}/30", "dev", SPACE], ["addr", "add", f"{HERE6}/126", "dev", SPACE, "nodad"], ["link", "set", SPACE, "up"],
                    ["-n", SPACE, "addr", "add", f"{THERE}/30", "dev", "out"], ["-n", SPACE, "addr", "add", f"{THERE6}/126", "dev", "out", "nodad"],
                    ["-n", SPACE, "link", "set", "out", "up"],
                    ["-n", SPACE, "route", "add", "default", "via", HERE], ["-n", SPACE, "-6", "route", "add", "default", "via", HERE6]):
        run("ip", *command)
    run("tc", "qdisc", "add", "dev", SPACE, "clsact")
    for card, address in targets:
        run("tc", "filter", "add", "dev", SPACE, "ingress", "protocol", "ipv6" if ":" in address else "ip", "flower", "dst_ip", address, "ip_proto", "tcp",
            "action", "mirred", "ingress", "redirect", "dev", card)
    (RUN / "keys").mkdir(mode=0o755, exist_ok=True)
    run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", SPACE, "-f", str(RUN / "key"))
    write(RUN / "keys/agent", f'restrict,from="{THERE},{THERE6}",command="echo {SPACE}" {read(RUN / "key.pub")}\n', 0o644)
    write(NONCE, secrets.token_hex(16), 0o644)


def close():
    for file in (RUN / "keys/agent", RUN / "key", RUN / "key.pub", NONCE):
        file.unlink(missing_ok=True)
    run("ip", "link", "del", SPACE)
    run("ip", "netns", "del", SPACE)


def login(address):
    """2: it lets us in. 1: it asks for a key. 0: nothing."""
    done = run("ip", "netns", "exec", SPACE, "ssh", "-F", "none", "-i", str(RUN / "key"), "-o", "IdentitiesOnly=yes", *LOGIN, *STRANGER, f"agent@{address}", "true")
    return 2 if SPACE in done.stdout else 1 if "Permission denied (publickey)" in done.stderr else 0


def keys():
    """The keys that sshd takes for the agent, without ours."""
    found = set()
    for files in re.findall(r"(?mi)^AuthorizedKeysFile\s+(.*)$", read("/etc/ssh/sshd_config")) or [".ssh/authorized_keys"]:
        for file in files.split():
            path = Path("/home/agent", file.replace("%h", "/home/agent").replace("%u", "agent"))
            if RUN not in path.parents:
                found.update(re.findall(r"(?m)^[^#\n]*?\b((?:ssh|ecdsa|sk)-\S+ [A-Za-z0-9+/=]+)", read(path)))
    return sorted(found)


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


def router(card, address):
    """How it answers. A ping goes through the firewall, and the other one does not. Some routers answer only that."""
    for how, limit in (("ping", "-W"), ("arping", "-w")):
        if run(how, "-c", "1", limit, "2", "-I", card, address).returncode == 0:
            return True
    return False


# "asked" comes first: then we know that it is there, also when the rest hangs.
ASK = """echo asked
for to in %s ${SSH_CONNECTION%%%% *}; do
  echo "got $(ssh -o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "agent@$to" cat %s)" &
done
ip -o addr show scope global; wait"""


def ask(name, ours, known=()):
    """Asks another machine to log in here, with the keys that agents have on both, and to bring back a number that is new
    each time. True, False (it is there and cannot), or None: it does not answer. And its addresses in our own network:
    without the internet, a tailnet is away."""
    results = []

    def one(to):
        more = ["-o", "StrictHostKeyChecking=accept-new"] if to == name else ["-o", f"HostName={to}", "-o", f"HostKeyAlias={name}", "-o", "StrictHostKeyChecking=yes"]
        done = run("runuser", "-u", "agent", "--", "env", "HOME=/home/agent", "ssh", *LOGIN, *more, name, ASK % (" ".join(ours), NONCE))
        lines = done.stdout.split("\n")
        results.append((done.returncode == 0 and f"got {read(NONCE)}" in lines, "asked" in lines, re.findall(r"\binet6? ([0-9a-f.:]+)/", done.stdout)))

    together(*(lambda to=to: one(to) for to in (name, *known)))
    addresses = [a for _, _, found in results for a in found]
    return True if any(yes for yes, _, _ in results) else False if any(there for _, there, _ in results) else None, addresses[:4]


def together(*jobs):
    threads = [threading.Thread(target=job, daemon=True) for job in jobs]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()


def look(before=None):
    """Which ways in work now. With "before", only those that worked then. What has no answer at the end does not work."""
    global look_end
    look_end = uptime() + LOOK
    try:
        return look_now(before)
    finally:
        look_end = None


def look_now(before):
    now = {"at": uptime(), "boot": read(BOOT), "system": os.path.realpath(CURRENT), "cards": cards(), "others": {}, "routers": [], "keys": keys(),
           # An older release does not know the folder of our key, and can only ask for one.
           "knows": str(RUN) in read("/etc/ssh/sshd_config")}
    targets = [(name, family, address) for name, card in now["cards"].items() if card["up"] and card["carrier"] for family, address in card["addresses"].items()]
    for card in now["cards"].values():
        card["logins"] = {}
    others = before["others"] if before else {name: [] for name in read(CURRENT / "agos/others").split()}
    routes = before["routers"] if before else [[r["dev"], r["gateway"]] for r in ip("-4", "route", "show", "default") if "gateway" in r]
    ours = [address for _, _, address in targets]

    def other(name, known):
        now["others"][name] = ask(name, ours, known)

    def gateway(route):
        if router(*route):
            now["routers"].append(route)

    def card_login(card, family, address):
        now["cards"][card]["logins"][family] = login(address)

    with outside([(card, address) for card, _, address in targets]):
        together(lambda: now.update(own=login(HERE)), *(lambda t=t: card_login(*t) for t in targets),
                 *(lambda r=r: gateway(r) for r in routes), *(lambda n=n, k=k: other(n, k) for n, k in others.items()))
    if not before:
        # Only these can be lost.
        now["others"] = {name: known for name, (can, known) in now["others"].items() if can}
    return now


def works(ways):
    """Could somebody log in?"""
    return bool(ways["own"] or ways["others"] or any(any(card["logins"].values()) for card in ways["cards"].values()))


def judge(before, now):
    """Nothing when somebody can log in. Or what is wrong, and whether it is this machine or only the network."""
    others = {name: now["others"].get(name, (None, []))[0] for name in before["others"]}
    if any(others.values()):
        return None, False
    wrong = [f"{name} cannot log in here" for name, can in others.items() if can is False]
    silent = []
    enough = lambda level: min(level, 2 if now["knows"] else 1)
    had = {name: card for name, card in before["cards"].items() if any(card["logins"].values())}
    connected = {name for name in had if name in now["cards"] and all(now["cards"][name][k] for k in ("up", "carrier", "addresses"))}
    for name in sorted(connected):
        logins = now["cards"][name]["logins"]
        for family, level in had[name]["logins"].items():
            # An IPv6 address comes from the router, and can go when that one does.
            if family not in logins and (family == "4" or not logins):
                silent.append(f"{name} has no IPv{family} address")
            elif logins.get(family, 2) < enough(level):
                wrong.append(f"SSH does not {'let the agent in' if logins[family] else 'answer'} on {name} with IPv{family}")
        # What nobody could test is no login.
        if not wrong and not silent and not any(level >= enough(max(had[name]["logins"].values())) for level in logins.values()):
            silent.append(f"the address of {name} that let somebody in is gone")
    if had and not connected:
        up = [name for name in had if now["cards"].get(name, {}).get("up")]
        (silent if up else wrong).append("the network card has no connection" if up else "no network card is on")
    if now["own"] < enough(before["own"]):
        wrong.append("SSH does not let the agent in" if now["own"] else "SSH does not answer")
    if before["routers"] and not now["routers"]:
        silent.append("the router does not answer")
    if not wrong and not silent and before["keys"] and not set(before["keys"]) & set(now["keys"]):
        silent.append("none of the SSH keys from before opens this machine any more, and nobody has logged in with a new one")
    return "; ".join(wrong + silent) or None, bool(wrong)


def logged_in(cursor, after):
    """Somebody who came from outside since the last look, and after that time: who came before a switch has seen the
    system before."""
    done = run("journalctl", "--boot", "--quiet", "--output=short-unix", "--show-cursor", "--identifier=sshd", "--identifier=sshd-session", "_UID=0",
               *([f"--after-cursor={cursor}"] if cursor else [f"--since=@{int(after)}"]))
    own = {a["local"] for card in ip("addr") for a in card["addr_info"]} | {THERE, THERE6}
    found = re.search(r"(?m)^-- cursor: (.*)$", done.stdout)
    who = {address for at, address in re.findall(r"(?m)^(\d+\.\d+) \S+ \S+: Accepted \S+ for \S+ from (\S+) port", done.stdout) if float(at) > after}
    return bool(who - own), found[1] if found else cursor


# What ran before.
def rules(table):
    """The policy and the lines of INPUT, and the names of all chains that somebody made."""
    lines = run(table, "-w", "2", "-S").stdout.splitlines()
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
        "input": {table: rules(table) for table in ("iptables", "ip6tables")},
    }


def restore(before):
    """The services first: some of them make the network. Then only what is still missing."""
    shown = run("systemctl", "show", "--property=Id,LoadState,ActiveState,UnitFileState", *before["units"]).stdout if before["units"] else ""
    stopped = []
    for text in shown.split("\n\n"):
        unit = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
        if unit.get("LoadState") == "loaded" and unit.get("ActiveState") in ("inactive", "failed") and unit.get("UnitFileState") != "transient":
            stopped.append(unit["Id"])
    if stopped:
        say(f"starting {' '.join(stopped)}")
        run("systemctl", "reset-failed", *stopped)
        run("systemctl", "start", *stopped, seconds=10)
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


def restore_firewall(before, jumps=False):
    """The firewall of the old system makes its own rules again. Then the lines of INPUT that came or went since. A new
    jump to a chain can be from Tailscale or Docker, so it goes only as the last step, and only when its chain is new."""
    if not jumps:
        say("making the firewall again")
        run("systemctl", "restart", "firewall.service", seconds=10)
    for table, old in before["input"].items():
        now = rules(table)
        if not old["policy"] or not now["policy"]:
            continue
        for line in now["lines"]:
            words = shlex.split(line)
            target = words[words.index("-j") + 1] if "-j" in words else ""
            if line not in old["lines"] and (target not in now["chains"] or jumps and target not in old["chains"]):
                say(f"{table}: taking away {line}")
                run(table, "-w", "2", "-D", *words[1:])
        if jumps:
            continue
        for line in old["lines"]:
            if line not in now["lines"]:
                run(table, "-w", "2", *shlex.split(line))
        if old["policy"] != now["policy"]:
            run(table, "-w", "2", "-P", "INPUT", old["policy"])


# The steps of a trial.
def begin(new, by):
    """The caller has the lock of the switch. When this fails, nothing has changed, and nothing may. Also during an install
    over SSH, which can end before this change does: until then, the watcher only waits."""
    new, current, old = os.path.realpath(new), os.path.realpath(CURRENT), load()
    trial = dict(old) if old else None
    if not trial:
        with lock(LOCKS / "look"):
            ways = json.loads(read(WAYS) or "{}")
        fresh = ways.get("system") == current and ways.get("boot") == read(BOOT) and uptime() - ways["at"] <= 60
        if not fresh or not works(ways):
            ways = look()
        if not works(ways):
            say("nobody can log in here now. So nobody can lose that, and this change does not go back by itself")
            return
        trial = {"good": current, "before": snapshot(), "ways": ways, "changes": [], "menu": next_start() == current}
    # Only what was made since the last good one.
    changes = [] if new == trial["good"] else [*(c for c in trial["changes"] if c != new), new]
    trial.update(want=new, by=by, since=uptime(), boot=read(BOOT), changes=changes, last=current, restarted="", why="",
                 ours=int(os.environ.get("AGOS_GUARD_WAIT", OURS)), network=int(os.environ.get("AGOS_GUARD_WAIT", NETWORK)))
    try:
        if not old:
            pin(trial["good"])
        reserve()
        keep(trial)
        on_disk(trial)
        write(COPY, json.dumps(trial))
        if not old:
            write(SEEN, str(uptime()))
        start_watcher()
    except Exception as error:
        if old:
            save(old)
        else:
            end()
        sys.exit(f"agos-guard: nobody would look after this change: {error}")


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
                   "--service-type=notify", "--property=NotifyAccess=main", "--property=Restart=on-failure", "--property=RestartSec=1",
                   "--property=StartLimitIntervalSec=0", "--property=OOMScoreAdjust=-900", "--property=SyslogIdentifier=agos-guard",
                   str(TOOLS / "agos-guard"), "watch", seconds=10)
        if done.returncode == 0:
            return
        time.sleep(0.2)
    raise OSError(done.stderr.strip() or "the service does not start")


def ready():
    """Tells systemd that we watch now."""
    address = os.environ.pop("NOTIFY_SOCKET", "")
    if address:
        with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as to:
            to.sendto(b"READY=1", "\0" + address[1:] if address[0] == "@" else address)


def holders():
    """Who has the lock of the switch. Who only waits for it has the file open too, but no lock."""
    found = set()
    for fd in Path("/proc").glob("[0-9]*/fd/*"):
        with contextlib.suppress(OSError, ValueError):
            if os.readlink(fd) == str(SWITCH_LOCK) and "FLOCK" in (fd.parent.parent / "fdinfo" / fd.name).read_text():
                found.add(int(fd.parts[2]))
    return found - {os.getpid()}


def take_switch_lock(seconds):
    """Who switches now works on a system that we take back. Waits, and then ends it. Nothing when it does not end.
    Meanwhile, who waits for this lock lets us go first, see activate.sh."""
    try_to(write, FIRST, "", 0o644)
    file = open(os.open(SWITCH_LOCK, os.O_RDWR | os.O_CREAT, 0o600), "r+")
    start, last = uptime(), set()
    while uptime() < start + seconds + 3:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return file
        except BlockingIOError:
            time.sleep(0.2)
        if uptime() > start + seconds:
            now = holders()
            # Not who has it only for a moment, to see that we go first.
            for pid in now & last:
                with contextlib.suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGKILL)
            last = now
    file.close()
    say("somebody has the lock of the switch, and does not end")
    return None


@contextlib.contextmanager
def alone(since):
    """The lock of the switch, or nothing when who has it does not end. And the trial, or nothing when somebody made
    another change meanwhile: look at that one first."""
    file = take_switch_lock(5)
    try:
        trial = load()
        yield file, trial if trial and trial["since"] == since else None
    finally:
        if file:
            file.close()
        FIRST.unlink(missing_ok=True)


def go(step, trial, file, why):
    """To the system that must be live. "back": from now on that is the good one."""
    RESERVE.unlink(missing_ok=True)
    if step == "back":
        trial.update(want=trial["good"], by="guard", since=uptime(), why=why)
        save(trial)
        say(f"going back to {trial['good']}: {why}")
        try_to(explain, trial)
    if not arrived(trial["want"], trial["menu"]):
        # The number that agos-activate expects when somebody has the lock for it.
        os.dup2(file.fileno(), 9)
        try:
            done = run(str(TOOLS / "agos-activate"), "--back", trial["want"], seconds=25, env={**os.environ, "AGOS_LOCKED": "1"}, pass_fds=(9,))
        finally:
            if file.fileno() != 9:
                os.close(9)
        say((done.stdout + done.stderr).strip())
    if trial["want"] == trial["good"]:
        restore(trial["before"])
        # It blocks an address after some logins that failed, and still would for some seconds. Sessions go on.
        if "sshd.service" in trial["before"]["units"]:
            run("systemctl", "restart", "sshd.service", seconds=10)


def explain(trial):
    write(REASON, f"{' '.join(trial['changes'])} went back to {trial['good']}: {trial['why']}\n")
    # The updater would install this release again in 10 minutes. Only when the update was the last change: after another
    # one, nobody knows which it was. Then the updater tries the release again, and it gets a trial of its own.
    version = read(f"{trial['changes'][-1]}/etc/agos/version") if trial["changes"] else ""
    if version and version != read(f"{trial['last']}/etc/agos/version"):
        write(FAILED_RELEASE, version + "\n", 0o644)


def repair(before, ways):
    say("the old system is live, and still nobody can log in. Repairing")
    restore(before)
    if any(unit in before["units"] for unit in DHCP) and not any(card["addresses"] for card in cards().values()):
        run("systemctl", "restart", *(unit for unit in DHCP if unit in before["units"]), seconds=10)
    restore_firewall(before)
    if judge(ways, look(ways))[1]:
        restore_firewall(before, jumps=True)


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
    run("sync", "-f", str(STATE))
    # Without waiting for the services: one of them can be the reason.
    run("systemctl", "reboot", "--force", seconds=10)
    time.sleep(10)
    SYSRQ.write_text("b")
    return True


def nap(seconds):
    """Until the trial ends, at most."""
    until = uptime() + seconds
    while uptime() < until and COPY.exists():
        time.sleep(0.2)


def one_look(trial, cursor, after):
    """Everything that the decision needs, at once. "after": when the last switch ended."""
    facts = {}
    together(lambda: facts.update(here=logged_in(cursor, after)), lambda: facts.update(ways=look(trial["ways"])))
    here, cursor = facts.get("here", (False, cursor))
    if "ways" not in facts:
        raise RuntimeError("the look failed")
    wrong, ours = (None, False) if here else judge(trial["ways"], facts["ways"])
    return here, cursor, wrong, ours, facts["ways"]["keys"]


def watch():
    global end_at
    with lock(LOCKS / "watch", wait=False) as mine:
        if not mine:
            return
        FIRST.unlink(missing_ok=True)
        # Who came before us was counted, when somebody watched then.
        cursor, started = None, time.time()
        trial = load()
        if trial and trial["boot"] != read(BOOT):
            with lock(SWITCH_LOCK):
                trial = load()
                if trial:
                    trial.update(boot=read(BOOT), since=uptime())
                    save(trial)
        elif trial:
            try_to(write, COPY, json.dumps(trial))
        ready()
        seen = float(read(SEEN) or uptime())
        whole, tried, repaired, stuck, since = uptime(), 0, 0, False, None
        while True:
            at, end_at = uptime(), None
            trial = load()
            if trial and INSTALLER.exists():
                seen = whole = at
                try_to(write, SEEN, str(at))
                with lock(SWITCH_LOCK, wait=False) as free:
                    if free:
                        trial["since"] = at
                        save(trial)
                nap(10)
                continue
            if trial and at - trial["since"] < SWITCH:
                with lock(SWITCH_LOCK, wait=False) as free:
                    pass
                if not free:
                    time.sleep(0.1)
                    continue
            now = switch_of(trial) if trial else None
            here, next_cursor, wrong, ours, new_keys = one_look(trial, cursor, max(now[-1], started)) if trial else (False, cursor, None, False, [])
            with lock(SWITCH_LOCK, wait=False) as free:
                trial = load()
                if not trial:
                    if free:
                        # Before the lock of the switch: who begins a trial then sees that nobody watches.
                        fcntl.flock(mine, fcntl.LOCK_UN)
                        return
                    time.sleep(0.2)
                    continue
                if switch_of(trial) != now:
                    continue
                cursor = next_cursor
                if not wrong:
                    seen = at
                    try_to(write, SEEN, str(at))
                if trial["since"] != since:
                    since, tried, repaired, stuck = trial["since"], 0, 0, False
                there = arrived(trial["want"], trial["menu"])
                if there or not free:
                    whole = at
                # Somebody has the new key. The old one stays: it opens the good system.
                if here and free and not set(new_keys) <= set(trial["ways"]["keys"]):
                    trial["ways"]["keys"] = sorted({*trial["ways"]["keys"], *new_keys})
                    save(trial)
                step = decide(trial, wrong, ours, there, bool(free), at, seen, whole, tried, repaired, stuck)
                if step == "end":
                    say("the trial is over: somebody can log in")
                    end()
                    fcntl.flock(mine, fcntl.LOCK_UN)
                    return
            if wrong:
                say(f"nobody can log in since {uptime() - seen:.0f} s: {wrong}")
            if step == "wait":
                nap(2 if wrong else min(10, trial["ours"] / 3))
                continue
            # Later than that, it is one more attempt, and has its own time.
            end_at = seen + (trial["ours"] + OURS_END - OURS if ours else trial["network"] + NETWORK_END - NETWORK) if wrong else None
            if end_at is not None and end_at < at + 10:
                end_at = at + 30
            with alone(trial["since"]) as (file, trial):
                if not trial:
                    continue
                if step == "restart":
                    if restart(trial):
                        return
                    # Nothing is left but to try the other two again.
                    tried = repaired = 0
                elif not file:
                    stuck = True
                elif step == "repair":
                    repair(trial["before"], trial["ways"])
                    repaired = uptime()
                else:
                    tried = uptime()
                    go(step, trial, file, wrong or "the switch to it was cut off")
            if step == "restart" or stuck:
                nap(5)


def status():
    trial = load()
    if trial and trial["want"] != trial["good"]:
        left = TRIAL - (uptime() - trial["since"])
        print(f"{trial['want']} is on trial for {max(left, 0):.0f} more seconds\nThe way back is {trial['good']}")
    else:
        print("nothing is on trial")
    if REASON.exists():
        print(f"The last time: {read(REASON)}")


def main():
    if os.geteuid() != 0:
        os.execv("/run/wrappers/bin/sudo", ["sudo", "-n", *sys.argv])
    folders()
    what = sys.argv[1:]
    if what == ["look"]:
        with lock(LOCKS / "look"):
            if not COPY.exists():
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
            end()
    elif what == ["watch"]:
        watch()
    elif not what:
        status()
    else:
        sys.exit("usage: agos-guard [accept | look | begin SYSTEM apply|undo | restore | watch]")


if __name__ == "__main__":
    main()
