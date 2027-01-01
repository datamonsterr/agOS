"""Takes a change back when nobody can log in any more.
  agos-guard               what is on trial, and why the last change went back
  agos-guard accept        ends the trial: the system that runs is the new way back
  agos-guard look          finds out who can log in now. "agos apply" runs it while it reads the config
  agos-guard begin SYSTEM  before a switch: from now on, SYSTEM is on trial
  agos-guard restore       after going back: starts what ran before, and puts the network back
  agos-guard watch         the service that looks. It goes on without the one who made the change

The trial is one file, and each write replaces all of it. So after a power cut or a kill it is one of these:
  no file             nothing is on trial
  systems [A, B, C]   A is the last good one, and the way back. The others are on trial, each for its own time. The one
                      that runs can also be A, when the switch never came that far
  "back" is there     it goes back to A, or is there already and waits for the first login
Nix keeps the systems in it, because each one is also a root."""
import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import threading
import time

# Seconds without a login, until the machine goes back. When it is the machine itself that refuses, a restart
# must fit into the 90 s of S5.1 too. When only the network is silent, maybe a router starts again.
OURS, NETWORK = 30, 65
TRIAL = 300
STEP = 6  # the longest time that one look takes
STATE = Path("/var/lib/agos/trial.json")
REASON = Path("/var/lib/agos/went-back")
ROOTS = Path("/nix/var/nix/gcroots/agos-trial")
RUN = Path("/run/agos-guard")
SWITCH_LOCK = "/run/agos-activate.lock"
CURRENT = Path("/run/current-system")
# An address range for documentation, which no network has.
HERE, THERE, SPACE = "198.51.100.1", "198.51.100.2", "agos-guard"
LOGIN = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=3"]
STRANGER = ["-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR"]
BOOT = "/proc/sys/kernel/random/boot_id"


def run(*command, seconds=STEP, **more):
    """Never fails and never hangs: what does not answer has the status 124."""
    try:
        return subprocess.run(command, stdin=None if "input" in more else subprocess.DEVNULL, capture_output=True, text=True, errors="replace", timeout=seconds, **more)
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(command, 124, "", "no answer")


def say(text):
    print(text, file=sys.stderr, flush=True)


def uptime():
    return time.clock_gettime(time.CLOCK_BOOTTIME)


def read(path):
    with contextlib.suppress(OSError):
        return Path(path).read_text().strip()
    return ""


def write(path, text):
    """On the disk, all of it or nothing."""
    path.parent.mkdir(parents=True, exist_ok=True)
    new = path.with_suffix(".new")
    with open(new, "w") as file:
        file.write(text)
        file.flush()
        os.fsync(file.fileno())
    new.replace(path)
    folder = os.open(path.parent, os.O_RDONLY)
    os.fsync(folder)
    os.close(folder)


@contextlib.contextmanager
def lock(name, wait=True):
    RUN.mkdir(mode=0o755, exist_ok=True)
    with open(RUN / f"{name}.lock", "w") as file:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
        except BlockingIOError:
            yield None
            return
        yield file


# The trial. Each of these needs lock("state").
def load():
    return json.loads(STATE.read_text()) if STATE.exists() else None


def save(trial):
    ROOTS.mkdir(parents=True, exist_ok=True)
    paths = {s["path"] for s in trial["systems"]}
    for path in paths:
        root = ROOTS / Path(path).name
        if not root.is_symlink():
            root.symlink_to(path)
    write(STATE, json.dumps(trial))
    for root in ROOTS.iterdir():
        if os.readlink(root) not in paths:
            root.unlink()


def end():
    STATE.unlink(missing_ok=True)
    for root in ROOTS.iterdir() if ROOTS.is_dir() else ():
        root.unlink()


# Who can log in?
@contextlib.contextmanager
def outside():
    """A network of its own on this machine, and a key that opens only from there, runs only "echo", and is in memory
    until the end of this. A login from there goes through the firewall, as one from another machine does. One program
    at a time has it. Nobody may wait for it with lock("state"): who has it needs that one to end."""
    with lock("outside"):
        try:
            open_outside()
            yield
        finally:
            close()


def open_outside():
    close()
    for command in (["netns", "add", SPACE], ["link", "add", SPACE, "type", "veth", "peer", "name", "out", "netns", SPACE],
                    ["addr", "add", f"{HERE}/30", "dev", SPACE], ["link", "set", SPACE, "up"],
                    ["-n", SPACE, "addr", "add", f"{THERE}/30", "dev", "out"], ["-n", SPACE, "link", "set", "out", "up"]):
        run("ip", *command)
    (RUN / "keys").mkdir(mode=0o755, exist_ok=True)
    run("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", SPACE, "-f", str(RUN / "key"))
    (RUN / "keys/agent").write_text(f'restrict,from="{THERE}",command="echo {SPACE}" {read(RUN / "key.pub")}\n')


def close():
    for file in ("keys/agent", "key", "key.pub"):
        (RUN / file).unlink(missing_ok=True)
    run("ip", "link", "del", SPACE)
    run("ip", "netns", "del", SPACE)


def through(card):
    """From here on, the login comes in through this card, as far as the firewall can tell. None: through none."""
    run("tc", "qdisc", "del", "dev", SPACE, "clsact")
    return not card or (
        run("tc", "qdisc", "add", "dev", SPACE, "clsact").returncode == 0
        and run("tc", "filter", "add", "dev", SPACE, "ingress", "protocol", "ip", "matchall", "action", "mirred", "ingress", "redirect", "dev", card).returncode == 0
    )


def card_login():
    """The best login through a card that is on. A card without a cable counts: that is not about SSH."""
    return max([0, *(login() for name, link in links().items() if link["up"] and through(name))])


def login():
    """2: it lets us in. 1: it asks for a key. 0: nothing."""
    done = run("ip", "netns", "exec", SPACE, "ssh", "-F", "none", "-i", str(RUN / "key"), "-o", "IdentitiesOnly=yes", *LOGIN, *STRANGER, f"agent@{HERE}", "true")
    return 2 if SPACE in done.stdout else 1 if "Permission denied (publickey)" in done.stderr else 0


def knows_our_key():
    """An older release does not know the folder of our key, and can only ask for one."""
    return str(RUN) in read("/etc/ssh/sshd_config")


def keys():
    """The keys that sshd takes for the agent, without ours."""
    found = set()
    for files in re.findall(r"(?mi)^AuthorizedKeysFile\s+(.*)$", read("/etc/ssh/sshd_config")) or [".ssh/authorized_keys"]:
        for file in files.split():
            path = Path("/home/agent", file.replace("%h", "/home/agent").replace("%u", "agent"))
            if RUN not in path.parents:
                found.update(re.findall(r"(?m)^[^#\n]*?\b((?:ssh|ecdsa|sk)-\S+ [A-Za-z0-9+/=]+)", read(path)))
    return sorted(found)


def links():
    """What can lead to another machine: real cards, and what has the default route."""
    default = {r.get("dev") for family in "46" for r in json.loads(run("ip", "-j", f"-{family}", "route", "show", "default").stdout or "[]")}
    return {
        link["ifname"]: {
            "up": "UP" in link["flags"],
            "carrier": "LOWER_UP" in link["flags"],
            "addresses": [[f"{a['local']}/{a['prefixlen']}", a.get("valid_life_time", 0)] for a in link["addr_info"] if a["scope"] == "global" and not a.get("temporary")],
        }
        for link in json.loads(run("ip", "-j", "addr").stdout or "[]")
        if link.get("ifname") in default or Path("/sys/class/net", link.get("ifname", "?"), "device").exists()
    }


def routers():
    """Each router that answers, and how we asked it."""
    found = []
    for route in json.loads(run("ip", "-j", "-4", "route", "show", "default").stdout or "[]"):
        if "gateway" in route:
            for how in ("ping", "arping"):
                if answers([how, route["dev"], route["gateway"]]):
                    found.append([how, route["dev"], route["gateway"]])
                    break
    return found


def answers(router):
    how, card, address = router
    # A ping goes through the firewall, and the other one does not. Some routers answer only that.
    return run(how, "-c", "1", *(["-w", "2"] if how == "arping" else ["-W", "2"]), "-I", card, address).returncode == 0


ASK = """for to in %s ${SSH_CONNECTION%%%% *}; do
  [ "$(ssh -o BatchMode=yes -o ConnectTimeout=2 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR "agent@$to" cat %s)" = %s ] && echo yes && break
done; echo asked; ip -o addr show scope global"""


def ask(name, known=()):
    """Asks another machine to log in here, with the keys that agents have on both. True, False (it is there and cannot),
    or None: nobody knows. Without the internet, a tailnet is away, so its addresses in our own network count too."""
    ours = [a.split("/")[0] for link in links().values() for a, _ in link["addresses"]]
    script = ASK % (" ".join(ours), BOOT, read(BOOT))
    results = []

    def one(to):
        more = ["-o", "StrictHostKeyChecking=accept-new"] if to == name else ["-o", f"HostName={to}", "-o", f"HostKeyAlias={name}", "-o", "StrictHostKeyChecking=yes"]
        results.append(run("runuser", "-u", "agent", "--", "env", "HOME=/home/agent", "ssh", *LOGIN, *more, name, script).stdout.split("\n"))

    together(*(lambda to=to: one(to) for to in (name, *known)))
    addresses = [a for lines in results for a in re.findall(r"\binet6? ([0-9a-f.:]+)/", "\n".join(lines))]
    yes = any("yes" in lines for lines in results)
    return True if yes else False if any("asked" in lines for lines in results) else None, addresses[:4]


def together(*jobs):
    threads = [threading.Thread(target=job) for job in jobs]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()


def look():
    """Which ways in work now. Only these can be lost."""
    ways = {"at": uptime(), "boot": read(BOOT), "system": os.path.realpath(CURRENT), "others": {}}

    def other(name):
        answer, addresses = ask(name)
        if answer:
            ways["others"][name] = addresses

    with outside():
        names = read(CURRENT / "agos/others").split()

        def own():
            ways["login"] = card_login()
            ways["card"] = ways["login"] > 0
            if not ways["card"]:
                through(None)
                ways["login"] = login()

        together(own, lambda: ways.update(routers=routers()), *(lambda n=n: other(n) for n in names))
    ways["links"] = any(l["carrier"] and l["addresses"] for l in links().values())
    ways["keys"] = keys()
    return ways


def logged_in(cursor):
    """Somebody who came from outside since the last look."""
    done = run("journalctl", "--boot", "--quiet", "--output=cat", "--show-cursor", "--identifier=sshd", "--identifier=sshd-session", "_UID=0",
               *([f"--after-cursor={cursor}"] if cursor else ["--lines=0"]))
    own = {a["local"] for link in json.loads(run("ip", "-j", "addr").stdout or "[]") for a in link["addr_info"]} | {THERE}
    found = re.search(r"(?m)^-- cursor: (.*)$", done.stdout)
    who = set(re.findall(r"(?m)^Accepted \S+ for \S+ from (\S+) port", done.stdout))
    return bool(who - own), found[1] if found else cursor


def missing(ways):
    """Nothing when somebody can log in. Or what is wrong, and whether it is this machine or only the network."""
    answer, wrong, silent = {}, [], []
    jobs = [lambda n=n, a=a: answer.update({n: ask(n, a)[0]}) for n, a in ways["others"].items()]

    def own():
        if not ways["card"]:
            through(None)
        answer["/login"] = card_login() if ways["card"] else login()

    together(own, lambda: answer.update({"/router": any([answers(r) for r in ways["routers"]])}), *jobs)
    others = {n: a for n, a in answer.items() if n[0] != "/"}
    if any(others.values()):
        return None
    for name, can in others.items():
        if can is False:
            wrong.append(f"{name} cannot log in here")
    wanted = min(ways["login"], 2 if knows_our_key() else 1)
    if answer["/login"] < wanted:
        wrong.append("SSH does not answer" if answer["/login"] == 0 else "SSH does not let the agent in")
    if ways["links"]:
        now = links().values()
        if not any(l["up"] and l["addresses"] for l in now):
            wrong.append("no network card is up and has an address")
        elif not any(l["carrier"] and l["addresses"] for l in now):
            silent.append("the network card has no connection")
    if ways["routers"] and not answer["/router"]:
        silent.append("the router does not answer")
    # Every other machine is gone at once. When no router says that our network works, we are the one that is away.
    elif others and not ways["routers"]:
        silent.append("no other machine answers")
    if wrong or silent:
        return "; ".join(wrong + silent), bool(wrong)
    if ways["keys"] and not set(ways["keys"]) & set(keys()):
        return "none of the SSH keys from before opens this machine any more, and nobody has logged in with a new one", False
    return None


# What ran before.
def snapshot():
    units = run("systemctl", "list-units", "--type=service,socket", "--state=active", "--plain", "--no-legend", "--full").stdout
    return {
        "units": [line.split()[0] for line in units.splitlines() if line.strip()],
        "links": links(),
        "routes": {f: [r for r in run("ip", f"-{f}", "route").stdout.splitlines() if "proto kernel" not in r and "proto ra" not in r] for f in "46"},
        "input": {t: run(t, "-w", "2", "-S", "INPUT").stdout for t in ("iptables", "ip6tables")},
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
    now = links()
    for name, link in before["links"].items():
        if name not in now or not link["up"]:
            continue
        if not now[name]["up"]:
            say(f"turning on {name}")
            run("ip", "link", "set", name, "up")
        for address, seconds in link["addresses"]:
            if address not in [a for a, _ in now[name]["addresses"]]:
                life = ["valid_lft", str(seconds), "preferred_lft", str(seconds)] if 0 < seconds < 2**32 - 1 else []
                run("ip", "addr", "add", address, "dev", name, *([] if ":" in address else ["broadcast", "+"]), *life)
    for family, routes in before["routes"].items():
        have = run("ip", f"-{family}", "route").stdout.splitlines()
        for route in routes:
            if route not in have:
                run("ip", f"-{family}", "route", "add", *[w for w in route.split() if w not in ("linkdown", "dead")])


def restore_firewall(before):
    """The firewall of the old system makes its own rules again. Nobody else takes away what came before them."""
    say("making the firewall again")
    run("systemctl", "restart", "firewall.service", seconds=10)
    for table, rules in before["input"].items():
        if rules and run(table, "-w", "2", "-S", "INPUT").stdout != rules:
            policy, *lines = rules.splitlines()
            # --noflush keeps the other chains, and also the lines of this one.
            done = run(f"{table}-restore", "-w", "2", "--noflush", input="\n".join(["*filter", f":INPUT {policy.split()[-1]} [0:0]", "-F INPUT", *lines, "COMMIT", ""]))
            if done.returncode:
                say(done.stderr.strip())


# The steps of a trial.
def somebody_else_decides():
    """After an install over SSH, until its installer is off the disk."""
    return Path("/.agos-remote/confirm").exists() and "active" in run("systemctl", "is-active", "agos-way-in", "agos-confirm").stdout.split()


def begin(new):
    if somebody_else_decides():
        return
    new = os.path.realpath(new)
    with lock("look"):
        current, ways = os.path.realpath(CURRENT), json.loads(read(RUN / "ways.json") or "{}")
        old = ways.get("system") != current or ways.get("boot") != read(BOOT) or uptime() - ways["at"] > 60
        # A trial that ends at this moment leaves none.
        if old and not STATE.exists():
            ways, old = look(), False
    with lock("state"):
        trial, now = load(), uptime()
        if not trial and old:
            ways = None
        if not trial:
            if not ways:
                raise SystemExit("the trial before this one ended at this moment")
            if not ways["login"] and not ways["others"]:
                say("nobody can log in here now, so this change has no trial")
                return
            trial = {"systems": [{"path": current}], "ways": ways, "before": snapshot()}
        paths = [s["path"] for s in trial["systems"]]
        if new in paths:
            # Undo, or a change that failed its check. What came after it is not a way back.
            trial["systems"] = trial["systems"][:paths.index(new) + 1]
            if new == paths[0]:
                trial["back"] = {"at": now}
        else:
            trial.pop("back", None)
            trial["systems"].append({"path": new, "since": now})
        trial.update(boot=read(BOOT), activate=os.environ["AGOS_ACTIVATE"], ours=int(os.environ.get("AGOS_GUARD_WAIT", OURS)),
                     network=int(os.environ.get("AGOS_GUARD_WAIT", NETWORK)))
        save(trial)
        # Who watches ends only with this lock, and after a look at the trial.
        with lock("watch", wait=False) as free:
            pass
        if free:
            run("systemd-run", "--quiet", "--collect", f"--unit=agos-guard-{int(now * 1000)}", "--description=Go back when nobody can log in",
                "--property=Restart=on-failure", "--property=RestartSec=1", "--property=StartLimitIntervalSec=0", "--property=OOMScoreAdjust=-900",
                "--property=SyslogIdentifier=agos-guard", f"--setenv=PATH={os.environ['PATH']}", sys.argv[0], "watch")


def started_again(trial):
    """The boot loader took the default. So a switch that was cut off never happened."""
    current, paths = os.path.realpath(CURRENT), [s["path"] for s in trial["systems"]]
    trial["boot"] = read(BOOT)
    if current not in paths:
        trial["systems"] = [{"path": current}]
    else:
        trial["systems"] = [{"path": p, "since": uptime()} for p in paths[:paths.index(current) + 1]]
    if len(trial["systems"]) == 1:
        trial["back"] = {"at": uptime(), "restarted": True}
    elif "back" in trial:
        trial["back"] = {"at": uptime(), "why": trial["back"].get("why", "")}
    save(trial)


def take_switch_lock(seconds):
    """Who switches now works on a system that we take back. Waits, and then ends it."""
    file = open(SWITCH_LOCK, "w")
    end_at = uptime() + seconds
    while True:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return file
        except BlockingIOError:
            time.sleep(0.2)
        if uptime() > end_at:
            for fd in Path("/proc").glob("[0-9]*/fd/*"):
                with contextlib.suppress(OSError):
                    if int(fd.parts[2]) != os.getpid() and os.readlink(fd) == SWITCH_LOCK:
                        os.kill(int(fd.parts[2]), signal.SIGKILL)


def go_back(why):
    """To the last good system. When this is ended in the middle, it starts from here again."""
    with lock("state"):
        trial = load()
        trial["back"] = {"at": uptime(), "why": why}
        save(trial)
    good, bad = trial["systems"][0]["path"], trial["systems"][-1]["path"]
    before_bad = trial["systems"][-2]["path"] if len(trial["systems"]) > 1 else good
    write(REASON, f"{bad} went back to {good}: {why}\n")
    # The updater would install this release again in 10 minutes. Only when the update was the last change: after another
    # one, nobody knows which it was. Then the updater tries the release again, and it gets a trial of its own.
    version = read(f"{bad}/etc/agos/version")
    if version and version != read(f"{before_bad}/etc/agos/version"):
        write(Path("/var/lib/agos/failed-release"), version + "\n")
    file = take_switch_lock(5)
    # The number that agos-activate expects when somebody has the lock for it.
    os.dup2(file.fileno(), 9)
    done = run(trial["activate"], "--back", good, seconds=25, env={**os.environ, "AGOS_LOCKED": "1"}, pass_fds=(9,))
    say((done.stdout + done.stderr).strip())
    restore(trial["before"])
    with lock("state"):
        trial["systems"] = trial["systems"][:1]
        trial["back"]["done"] = True
        save(trial)
    os.close(9)
    file.close()


def restart():
    """The last way back. True when it has been tried already."""
    with lock("state"):
        trial = load()
        if trial["back"].get("restarted"):
            say("a restart did not help, so no change is the reason")
            end()
            return
        trial["back"]["restarted"] = True
        save(trial)
    say("still nobody can log in, so this machine restarts")
    run("sync", "-f", str(STATE))
    # Without waiting for the services: one of them can be the reason.
    run("systemctl", "reboot", "--force", seconds=10)
    time.sleep(10)
    Path("/proc/sysrq-trigger").write_text("b")


def stood(at, here):
    """Somebody can log in. True when the trial is over."""
    trial = load()
    systems, count = trial["systems"], len(trial["systems"])
    if "back" in trial:
        end()
        return True
    while len(systems) > 1 and at - systems[1]["since"] >= TRIAL:
        systems.pop(0)
    if len(systems) == 1:
        end()
        return True
    new_keys = here and trial["ways"]["keys"] != keys()
    if new_keys:
        trial["ways"]["keys"] = keys()
    if len(systems) < count:
        trial["before"] = snapshot()
    if new_keys or len(systems) < count:
        save(trial)
    return False


def nap(seconds):
    """Until the trial ends, at most."""
    until = uptime() + seconds
    while uptime() < until and STATE.exists():
        time.sleep(0.2)


def watch_trial(cursor):
    last, tried = uptime(), False
    while True:
        at = uptime()
        with lock("state"):
            trial = load()
            if not trial:
                return
        here, cursor = logged_in(cursor)
        wrong = None if here else missing(trial["ways"])
        if not wrong:
            last, tried = at, False
            with lock("state"):
                if stood(at, here):
                    say("the trial is over: somebody can log in")
                    return
            nap(min(10, trial["ours"] / 3))
            continue
        why, ours = wrong
        back = trial.get("back")
        say(f"nobody can log in since {uptime() - last:.0f} s: {why}")
        if back and "why" in back and not back.get("done"):
            go_back(back["why"])
        elif back and back.get("done") and ours and not tried or back and at - last >= trial["ours"] - STEP and not tried:
            tried = True
            restore(trial["before"])
            restore_firewall(trial["before"])
        # The old system is live by now, as S5.1 wants. This is one more attempt. When only the network is silent, maybe
        # it is not about this machine, and a restart ends the work of all agents. So that one comes later.
        elif back and at - last >= trial["ours"] + 25 and (ours or at - back["at"] >= TRIAL):
            return restart()
        elif not back and at - last >= (trial["ours"] if ours else trial["network"]) - STEP:
            go_back(why)
        else:
            nap(2)


def watch():
    with lock("watch", wait=False) as mine:
        while mine:
            with lock("state"):
                trial = load()
                if not trial:
                    # Before the other lock: who begins a trial now sees that nobody watches, and starts a new one.
                    fcntl.flock(mine, fcntl.LOCK_UN)
                    return
                if trial["boot"] != read(BOOT):
                    started_again(trial)
            with outside():
                watch_trial(logged_in(None)[1])


def status():
    with lock("state"):
        trial = load()
    if trial and len(trial["systems"]) > 1:
        left = TRIAL - (uptime() - trial["systems"][-1]["since"])
        print(f"{trial['systems'][-1]['path']} is on trial for {max(left, 0):.0f} more seconds\nThe way back is {trial['systems'][0]['path']}")
    else:
        print("nothing is on trial")
    if REASON.exists():
        print(f"The last time: {read(REASON)}")


def main():
    if os.geteuid() != 0:
        os.execv("/run/wrappers/bin/sudo", ["sudo", "-n", *sys.argv])
    RUN.mkdir(mode=0o755, exist_ok=True)
    what = sys.argv[1:]
    if what == ["look"]:
        with lock("look"):
            if not STATE.exists() and not somebody_else_decides():
                write(RUN / "ways.json", json.dumps(look()))
    elif len(what) == 2 and what[0] == "begin":
        begin(what[1])
    elif what == ["restore"]:
        with lock("state"):
            trial = load()
        if trial:
            restore(trial["before"])
    elif what == ["accept"]:
        with lock("state"):
            end()
    elif what == ["watch"]:
        watch()
    elif not what:
        status()
    else:
        sys.exit("usage: agos-guard [accept | look | begin SYSTEM | restore | watch]")


main()
