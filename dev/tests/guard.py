"""The guard without a VM: every combination of its decision, and its service in a made-up machine with a clock of its
own, where each write, each command and the service itself fail once. dev/check runs this."""
import base64
import contextlib
import importlib.util
import io
import itertools
import json
import os
from pathlib import Path
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

# No compiled files between the sources.
sys.dont_write_bytecode = True
os.umask(0o022)
spec = importlib.util.spec_from_file_location("guard", Path(__file__).parents[2] / "nix/agos/guard.py")
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)
KEYS = {name: "ssh-ed25519 " + base64.b64encode(name.encode()).decode() for name in ("old", "new", "wrong")}
real_sleep = time.sleep
GOOD, BAD, OTHER = (f"/nix/store/{name}-agos-vm" for name in ("good", "bad", "other"))
SAID, WANTED = [], sys.argv[1:]
g.say = SAID.append
threading.excepthook = lambda failure: None
# The time of the disk is not part of this.
g.os.fsync = lambda file: None


class Crash(Exception):
    """The service was killed."""


class Restart(Exception):
    """The machine starts again."""


class Late(Exception):
    """The time of a test is over."""


class Sysrq:
    """Never the real one: as root, this test would restart the computer that it runs on."""

    def write_text(self, text):
        raise Restart


class Machine:
    """What the guard sees. "refuses": the systems that let nobody in. "sticky": going back does not help, and a restart
    does. "dead": nothing helps. "fail": the number of the write or command that fails. "slow": each step takes all the time
    that it may have, and then works. "breaks": seconds from now until "refuses" begins. "fault": what the look sees then. "hangs": so many switches back do nothing.
    "needs": seconds until a switch back has made its system the default. It runs before that."""

    def __init__(self, current=GOOD, default=GOOD, refuses=(), ours=True, sticky=False, dead=False, fail=None, how="error", full=False, slow=False, breaks=0, keys=None, fault="machine", hangs=0, needs=0):
        Machine.last = self
        self.folder = Path(tempfile.mkdtemp(dir=root))
        self.refuses, self.ours, self.sticky, self.dead, self.full = set(refuses), ours, sticky, dead, full
        self.fail, self.how, self.calls = fail, how, 0
        self.now, self.boot_at, self.restarts, self.boots, self.lost_at, self.back_at, self.activations = 1000.0, 0.0, 0, 0, None, None, 0
        self.stuck, self.slow, self.fault_is, self.keys, self.events, self.looks = sticky, slow, fault if ours else "network", keys or {}, [], 0
        self.until, self.held, self.hangs, self.needs = float("inf"), None, hangs, needs
        self.breaks_at, self.epoch, self.ran = self.now + breaks, time.time() - self.now, []
        f = self.folder
        g.HOME, g.RUN, g.ROOTS = f / "home", f / "run", f / "roots"
        g.STATE, g.REASON, g.RESERVE, g.TOOLS = (g.HOME / n for n in ("trial.json", "went-back", "reserve", "tools"))
        g.LOCKS, g.COPY, g.SEEN, g.FIRST, g.NONCE, g.WAYS = (g.RUN / n for n in ("locks", "trial.json", "seen", "first", "nonce", "ways.json"))
        g.SWITCH_LOCK, g.CURRENT, g.DEFAULT, g.LIVE, g.NO_HOME, g.SKIP = (f / n for n in ("switch.lock", "current", "default", "live", "no-home", "home/skip"))
        g.INSTALLER, g.REACHED, g.BOOT, g.FAILED_RELEASE, g.RESERVED = f / "confirm", f / "reached", f / "boot", f / "failed-release", 4096
        g.GRUB, g.LOADER = f / "grub.cfg", f / "loader"
        g.GRUB.write_text(f"linux /kernel init={g.DEFAULT}/init\nlinux /kernel init={OTHER}/init\n")
        self.at_look, self.logins_ = None, []
        os.environ["AGOS_ACTIVATE"] = "/nix/store/tools-agos-activate/bin/agos-activate"
        sys.argv = ["/nix/store/tools-agos-guard/bin/agos-guard"]
        g.uptime, g.run, g.look, g.logins = lambda: self.now - self.boot_at, self.run, self.look, self.logins
        g.time, g.SYSRQ = self, Sysrq()
        g.write, g.nap = self.write, self.nap
        g.strict_uids = lambda: {0, os.geteuid()}
        g.agent_ids = lambda: (os.geteuid(), {os.getegid()})
        g.end_at = None
        g.network = lambda held: contextlib.nullcontext(f / "proc/123")
        self.link(g.CURRENT, current)
        self.link(g.DEFAULT, default)
        g.BOOT.write_text("0")
        g.SWITCH_LOCK.touch()
        g.folders()

    def link(self, path, to):
        with contextlib.suppress(FileNotFoundError):
            path.unlink()
        path.symlink_to(to)
        self.stamp(path)

    def stamp(self, path):
        os.utime(path, (self.time(), self.time()), follow_symlinks=False)

    def live(self, text):
        g.LIVE.write_text(text)
        self.stamp(g.LIVE)

    def system(self):
        return os.path.realpath(g.CURRENT)

    def lets_in(self):
        return not self.dead and (self.system() not in self.refuses or self.now < self.breaks_at) and not (self.stuck and self.lost_at)

    def sleep(self, seconds):
        end = self.now + seconds
        for event in sorted((e for e in self.events if e[0] <= end), key=lambda e: e[0]):
            self.events.remove(event)
            self.now = max(self.now, event[0])
            event[1]()
        self.now = max(self.now, end)
        if self.lets_in():
            if self.lost_at and self.back_at is None:
                self.back_at = self.now
        elif self.lost_at is None:
            self.lost_at = self.breaks_at if self.breaks_at > self.now - seconds else self.now
        if self.now > self.until:
            raise Late

    def time(self):
        return self.epoch + self.now

    def monotonic(self):
        return self.now - self.boot_at

    def nap(self, seconds):
        self.sleep(seconds)

    def fault(self):
        self.calls += 1
        if self.calls == self.fail:
            if self.how == "crash":
                raise Crash
            return True
        return False

    def write(self, path, text, mode=0o600):
        if self.fault() or self.full and (g.HOME if self.full is True else self.full) in path.parents:
            raise OSError("no space left")
        real_write(path, text, mode)

    def run(self, *command, seconds=6, **more):
        bad = self.fault()
        seconds = g.allowed(seconds)
        if seconds <= 0:
            return subprocess.CompletedProcess(command, 124, "", g.LATE)
        self.ran.append(command)
        if not command[0].endswith("agos-activate"):
            self.sleep(seconds if self.slow else 0.1)
        if command[0].endswith("agos-activate"):
            self.activations += 1
            check("the space is free before the switch", not g.RESERVE.exists())
            self.sleep(seconds - 0.1 if self.slow else 4)
            if not bad and self.activations > self.hangs:
                self.link(g.CURRENT, command[2])
                if seconds < self.needs:
                    self.live(f"{g.read(g.LIVE)}\n{command[2]}")
                    return subprocess.CompletedProcess(command, 124, "", "no answer")
                self.link(g.DEFAULT, command[2])
                self.live(command[2])
                g.GRUB.write_text(f"init={g.DEFAULT}/init\n")
        if command[:2] == ("systemctl", "reboot") and not bad:
            raise Restart
        return subprocess.CompletedProcess(command, int(bad), "", "it failed" if bad else "")

    def ways(self, can):
        level = 2 if can else 0
        return {"at": self.now, "boot": g.read(g.BOOT), "system": self.system(), "others": {}, "routers": [["eth0", "router"]], "keys": self.keys.get(self.system(), [KEYS["old"]]), "knows": True,
                "default": ["4"], "client": "", "measured": True, "why": "", "own": level if self.fault_is == "machine" else 2, "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": level if self.fault_is == "machine" else 2}}}}

    def look(self, before=None):
        self.looks += 1
        now = self.ways(self.lets_in())
        self.sleep(g.allowed(g.LOOK) if self.slow else min(3, g.allowed(3)))
        if self.at_look:
            self.at_look()
            return now
        now = self.ways(self.lets_in())
        if not self.lets_in() and self.fault_is == "network":
            now["routers"] = []
        if not before:
            now["others"] = {name: known for name, (_, known) in now["others"].items()}
            now["proven"] = g.known_to_work(now["keys"], {key for _, key, _ in self.logins_})
        return now

    def logins(self, cursor, since=None):
        """Each login is in the journal once."""
        rows = self.logins_[cursor or 0:]
        if cursor is None and since is not None:
            rows = [row for row in rows if row[0] >= int(since)]
        return rows, len(self.logins_)

    def enter(self, key="old"):
        self.logins_.append((self.time(), g.fingerprint(KEYS[key]), "192.0.2.9"))

    def begin(self, new, by="apply"):
        g.begin(new, by)

    def switch(self, new, default=None):
        self.link(g.CURRENT, new)
        self.link(g.DEFAULT, default or new)
        self.live(new)

    def watch(self, seconds):
        """systemd starts it again after a second, and a restart starts the default."""
        self.until = self.now + seconds
        while True:
            try:
                g.watch()
                return "over"
            except Late:
                return "goes on"
            except (Crash, OSError, RuntimeError) as error:
                SAID.append(f"the service ended: {error!r}")
                # The end of the time can also come in one of its threads.
                if self.now > self.until:
                    return "goes on"
                self.now += 1
            except Restart:
                self.restarts += 1
                self.start_again()

    def start_again(self):
        """Without the 90 s of a slow PC: 30 s."""
        self.stuck = False
        self.boots += 1
        g.BOOT.write_text(str(self.boots))
        shutil.rmtree(g.RUN)
        g.folders()
        # No program from before has a lock any more.
        if self.held:
            self.held.close()
        self.link(g.CURRENT, os.path.realpath(g.DEFAULT))
        g.LIVE.unlink(missing_ok=True)
        self.now += 30
        self.boot_at = self.now


real_write, real_look, real_run, real_logins = g.write, g.look, g.run, g.logins
root = tempfile.mkdtemp(dir="/dev/shm" if os.path.isdir("/dev/shm") else None)
failed = 0


def check(name, good, details=""):
    global failed
    if not good:
        failed += 1
        print(f"FAIL {name}: {details}\n  " + "\n  ".join(SAID[-8:]))


def trial_of(m, new, by="apply", default=None):
    m.until = m.now + 1000
    m.begin(new, by)
    m.switch(new, default)


def every_decision():
    """Every combination. What each answer needs, and what each state must lead to."""
    answers = set()
    for home, by, wrong, ours, sure, there, free, restarted in itertools.product((True, False), ("apply", "undo", "guard"), ("no login", None), *[(True, False)] * 5):
        for lost, age, whole, tried, repaired in itertools.product((0, 10, 24, 30, 52, 53, 58, 90, 400), (0, 30, 299, 300, 600), (0, 29, 30), (None, 0, 6, 299, 300), (None, 0, 30)):
            at = 1000.0
            t = {"want": GOOD if home else BAD, "good": GOOD, "by": by, "since": at - age, "ours": 30, "network": 58, "boot": "b", "restarted": "a" if restarted else "b" if home else ""}
            seen = at if not wrong else at - lost
            args = (t, wrong, ours, sure, there, free, at, at, seen, seen + 58, at - whole, 0 if tried is None else at - tried, 0 if repaired is None else at - repaired, 0 if tried is None else at - tried)
            step = g.decide(*args)
            answers.add(step)
            case = (step, home, by, wrong, ours, sure, there, free, restarted, lost, age, whole, tried, repaired)
            # The look began some seconds ago. What it says is as old as that.
            if g.decide(*args[:7], at - 6, *args[8:]) != step:
                check("an older look changes only the end of a trial", step == "end" and age < 306, case)
            # A new key has more time: until "due", and not a moment less.
            if wrong and not home and not ours and lost > 52:
                check("a new key has its time", g.decide(*args[:9], at + 7, *args[10:]) == "wait" and g.decide(*args[:9], at + 5, *args[10:]) == "back", case)
            due = lost > 52 or ours and sure and lost >= 24
            if step == "end":
                check("ends only when it is there", not wrong and there and free and (home or age >= 300), case)
            if step == "back":
                check("goes back only from a change", not home and (wrong and due or not wrong and not there), case)
            if step == "restart":
                check("restarts once, and only the old system", home and wrong and not restarted and lost >= 45, case)
            if step == "repair":
                check("repairs only the old system", home and wrong and there, case)
                check("a card that was just turned on has 6 s to connect", tried is None or tried >= 6, case)
            if wrong and not home and due:
                check("no login: back", step == "back", case)
            if wrong and home and not there and free and tried is None:
                check("an undo that was cut off goes on at once", step == "go", case)
            if wrong and home and by == "guard":
                check("always does something for the old system", step != "wait" or tried in (0,) or repaired in (0,), case)
            if not wrong and not there and free and whole >= 30 and tried is None:
                check("a switch that was cut off ends", step == ("go" if home or by == "undo" else "back"), case)
            if not wrong and not there and not free and not home and age >= 600:
                check("a switch that hangs ends", step == "back", case)
    check("every answer happens", answers == {"end", "wait", "back", "go", "repair", "restart"}, answers)


def each_bad_state_ends():
    """Nobody can log in. Somebody has the lock for a while, one step fails once, and maybe no restart is possible. From each
    of these it comes to a login, or to the old system with its one restart."""
    for held, fail, no_note, ours, sticky in itertools.product((0, 30, 200), (None, "agos-activate", "reboot", "systemctl"), (False, True), (True, False), (False, True)):
        m = Machine(refuses=[BAD], ours=ours, sticky=sticky)
        trial_of(m, BAD)
        m.until = m.now + 2000
        lock = open(g.SWITCH_LOCK, "r+")
        if held:
            # An old kernel step: no signal ends it, and no program is found that has it.
            g.fcntl.flock(lock, g.fcntl.LOCK_EX)
            m.events.append((m.now + held, lock.close))
            m.held = lock
        real, failed_once = m.run, []

        def run(*command, real=real, failed_once=failed_once, fail=fail, **more):
            if fail and not failed_once and any(fail in word for word in command):
                failed_once.append(1)
                return subprocess.CompletedProcess(command, 1, "", "no")
            return real(*command, **more)

        g.run, g.holders, real_holders = run, dict, g.holders
        if no_note:
            real_save = g.save
            g.save = lambda trial: real_save(trial) and not trial["restarted"]
        try:
            end = m.watch(1500)
        finally:
            lock.close()
            g.holders = real_holders
            if no_note:
                g.save = real_save
        check("a login, or the old system with one restart", m.system() == GOOD and (end == "over" or sticky and no_note), (held, fail, no_note, ours, sticky, end, m.system(), m.restarts))


def slowest():
    """Each step takes all the time that it may have, and the login breaks at any moment. From then on, 90 s."""
    longest, twice = {}, 0
    for fault in ("machine", "network"):
        for tenth in range(0, 400, 7):
            m = Machine(refuses=[BAD], ours=fault == "machine", slow=True, breaks=tenth / 10 + 60)
            m.until = m.now + 1000
            m.slow = False
            trial_of(m, BAD)
            m.slow, real = True, g.take_switch_lock
            g.take_switch_lock = lambda *a, m=m, real=real: m.sleep(4) or real(*a)
            try:
                m.watch(400)
            finally:
                g.take_switch_lock = real
            check("the old system comes back", m.system() == GOOD and m.back_at, (fault, tenth, m.system()))
            longest[fault] = max(longest.get(fault, 0), (m.back_at or 9999) - m.lost_at)
    # A wrong key. The switch itself is slow too: the login is gone after a second, and it is done later.
    for done, hangs in itertools.product((1, 5, 13, 20, 30), (0, 1)):
        m = Machine(refuses=[BAD], keys={GOOD: [KEYS["old"]], BAD: [KEYS["wrong"]]}, fault="key", hangs=hangs)
        m.until = m.now + 1000
        m.begin(BAD)
        lock = open(g.SWITCH_LOCK, "r+")
        g.fcntl.flock(lock, g.fcntl.LOCK_EX)
        m.live(f"{GOOD}\n{BAD}")
        m.events += [(m.now + 1, lambda m=m: m.link(g.CURRENT, BAD)), (m.now + done, lambda m=m, lock=lock: (m.switch(BAD), lock.close()))]
        start, m.slow, real = m.now, True, g.take_switch_lock
        g.take_switch_lock = lambda *a, m=m, real=real: m.sleep(4) or real(*a)
        try:
            m.watch(400)
        finally:
            g.take_switch_lock = real
        check("the old key works again", m.system() == GOOD and m.back_at, (done, m.system()))
        if hangs:
            twice = max(twice, (m.back_at or 9999) - m.lost_at)
            continue
        longest["key"] = max(longest.get("key", 0), (m.back_at or 9999) - m.lost_at)
        going = next(s for s in SAID[::-1] if s.startswith("nobody can log in since"))
        check("and there were at least 39 s for the new one", m.back_at - 24 - start - min(done, 13) >= g.KEY - g.STEP, (done, m.back_at - 24 - start, going))
    # The one case that can take longer: the first switch back hangs until its time is over, and the second needs all of its time.
    for fault, moment in itertools.product(("machine", "network"), range(0, 40, 3)):
        m = Machine(refuses=[BAD], ours=fault == "machine", breaks=moment + 60, hangs=1)
        trial_of(m, BAD)
        m.slow = True
        end = m.watch(1000)
        check("the second attempt brings it back", m.system() == GOOD and m.back_at, (fault, moment, end, m.system()))
        twice = max(twice, (m.back_at or 9999) - m.lost_at)
    print(f"     longest when the first switch back hangs: {twice:.0f} s")
    check("and that has an end too", twice <= 150, twice)
    print("     longest time without a login: " + ", ".join(f"{fault} {seconds:.0f} s" for fault, seconds in longest.items()))
    check("in 90 s", max(longest.values()) <= 90, longest)


def slow_way_back():
    """Making the old system the default takes longer than the first attempt may. Only then can the machine restart into it."""
    for needs, sticky in itertools.product((15, 25, 55, 100), (False, True)):
        m = Machine(refuses=[BAD], needs=needs, sticky=sticky)
        trial_of(m, BAD)
        end = m.watch(1500)
        check("it is the default in the end, and somebody can log in", m.system() == GOOD == os.path.realpath(g.DEFAULT) and m.back_at and end == "over", (needs, sticky, end, m.activations, m.back_at, SAID[-4:]))
        check("with few attempts", m.activations <= 4, (needs, sticky, m.activations))


def router_takes_the_link():
    """A router that starts again turns the link off: no carrier, no address, no routes. The old system cannot help, and a restart would
    only end the work of the agents."""
    for away, stays in ((20, True), (35, True), (45, True), (90, False), (180, False)):
        m = Machine()
        gone, real = [], m.ways
        m.ways = lambda can, real=real, gone=gone: {**real(can), **({"client": "", "default": [], "routers": [], "cards": {"eth0": {"up": True, "carrier": False, "addresses": {}, "logins": {}}}} if gone else {"client": "192.0.2.9"})}
        trial_of(m, BAD)
        m.events += [(m.now + 60, lambda gone=gone: gone.append(1)), (m.now + 60 + away, gone.clear)]
        end = m.watch(1500)
        check("a good change stays for 45 s, and nothing restarts", m.system() == (BAD if stays else GOOD) and not m.restarts and end == "over", (away, m.system(), m.restarts, end, SAID[-4:]))


def keys_of_a_fleet():
    """"b" is another machine, which has only the old key. Its owner has both."""
    def machine(**systems):
        m = Machine(keys={at: [KEYS[name] for name in names] for at, names in ((GOOD, systems["good"]), (BAD, systems["first"]), (OTHER, systems.get("second", ())))})
        real = m.ways
        m.ways = lambda can: {**real(can), "others": {"b": (2 if KEYS["old"] in m.keys[m.system()] else 1, [])}}
        g.named_keys = lambda system="", *_: {key: "" for key in m.keys[system or m.system()]}
        m.until = m.now + 2000
        SAID.clear()
        return m

    # The key that stays was used lately. Only "b" can lose its way in, so somebody must know it before.
    for comes in (False, True):
        m = machine(good=["old", "new"], first=["new"])
        m.enter("old")
        m.enter("new")
        m.now += 1000
        m.begin(BAD)
        check("it warns before the switch, and names the machine", any(" b" in s and "within 39 seconds after this change" in s for s in SAID), SAID)
        m.switch(BAD)
        if comes:
            m.events.append((m.now + 20, lambda m=m: m.enter("new")))
        end = m.watch(1000)
        check("the key goes only after a login", m.system() == (BAD if comes else GOOD) and end == "over", (comes, m.system(), end, SAID[-4:]))
    # Another change after the login, with the same keys. The login still counts.
    m = machine(good=["old"], first=["new"], second=["new"])
    m.enter("old")
    trial_of(m, BAD)
    m.events.append((m.now + 5, lambda: m.enter("new")))
    m.watch(40)
    m.until = m.now + 2000
    m.begin(OTHER)
    m.switch(OTHER)
    end = m.watch(1000)
    check("the next change does not ask for a login again", m.system() == OTHER and end == "over" and not m.activations, (m.system(), end, SAID[-4:]))
    # But a change of the keys does.
    m = machine(good=["old"], first=["old", "new"], second=["new"])
    m.enter("old")
    trial_of(m, BAD)
    m.events.append((m.now + 5, lambda: m.enter("old")))
    m.watch(40)
    m.until = m.now + 2000
    m.begin(OTHER)
    m.switch(OTHER)
    end = m.watch(1000)
    check("other keys need a new login", m.system() == GOOD and end == "over", (m.system(), end, SAID[-4:]))


def faults():
    """Nothing fails. Then each write and command fails once, or the service is killed there."""
    yield {}
    calls = Machine.last.calls
    for how in ("error", "crash"):
        for n in range(1, calls + 5):
            yield {"fail": n, "how": how}


def old_system_comes_back():
    for ours, full in itertools.product((True, False), (False, True)):
        for fault in faults():
            m = Machine(refuses=[BAD], ours=ours)
            trial_of(m, BAD)
            m.calls, m.full = 0, full
            m.fail, m.how = fault.get("fail"), fault.get("how")
            end = m.watch(1000)
            case = (ours, full, fault, end, m.system(), m.lost_at, m.back_at, m.restarts)
            check("the old system is live and the default", m.system() == GOOD == os.path.realpath(g.DEFAULT) and end == "over", case)
            # One that is killed while it goes back needs some seconds more, and has them: 90 s.
            check("in 90 s", m.back_at and m.back_at - m.lost_at <= 90, case)
            check("without a restart", m.restarts == 0, case)
            check("nothing is left", not g.STATE.exists() and not g.COPY.exists() and not g.RESERVE.exists(), case)
            if not full and not fault:
                check("it says why, with each system", g.read(g.REASON).startswith(f"{BAD} went back to {GOOD}: "), g.read(g.REASON))


def restart_helps():
    for fault in faults():
        m = Machine(refuses=[BAD], sticky=True)
        trial_of(m, BAD)
        m.calls, m.fail, m.how = 0, fault.get("fail"), fault.get("how")
        end = m.watch(1000)
        case = (fault, end, m.system(), m.restarts, m.back_at and m.back_at - m.lost_at)
        check("one restart helps", m.restarts == 1 and end == "over" and m.system() == GOOD, case)
        if not fault:
            check("the restart is early enough", m.back_at - m.lost_at <= 60 + 30 + 3, case)


def never_restarts_for_ever():
    for ours, full in itertools.product((True, False), (False, True)):
        m = Machine(refuses=[BAD], ours=ours, dead=True)
        m.dead = False
        trial_of(m, BAD)
        m.dead, m.full = True, full
        end = m.watch(4000)
        check("at most one restart, and none with a full disk", m.restarts == (0 if full else 1) and end == "goes on", (ours, full, m.restarts, end))
        check("it stays at the old system", m.system() == GOOD and "Repairing" in " ".join(SAID[-20:]), (ours, full, m.system()))


def good_change_stays():
    for fault in faults():
        m = Machine()
        trial_of(m, BAD)
        m.calls, m.fail, m.how = 0, fault.get("fail"), fault.get("how")
        start = m.now
        end = m.watch(1000)
        check("a good change stays", m.system() == BAD and end == "over" and m.now - start >= 290 and not m.activations, (fault, end, m.system(), m.now - start))


def evidence_is_of_this_switch():
    """A look takes seconds, and somebody can switch meanwhile."""
    # An undo to a system that does not let in any more. What was seen belongs to the one before.
    m = Machine()
    trial_of(m, BAD)
    m.until = m.now + 1000

    def undo():
        m.at_look = None
        m.refuses = {GOOD}
        m.begin(GOOD, "undo")
        m.switch(GOOD)

    m.at_look = undo
    m.watch(25)
    check("a login into the system before does not end the trial", g.STATE.exists() and not any("trial is over" in s for s in SAID[-4:]), SAID[-4:])


def a_login_proves_its_moment():
    """Somebody logs in, then the SSH server stops, and then the five minutes are over."""
    for stops in (120, *range(285, 312, 3)):
        m = Machine(refuses=[BAD], breaks=stops)
        trial_of(m, BAD)
        m.events.append((m.now + stops - 2, m.enter))
        end = m.watch(1000)
        check("a login from before does not end the trial", m.system() == GOOD and end == "over" and m.back_at - m.lost_at <= 60, (stops, m.system(), end, SAID[-4:]))
    # While people come in, it waits. What the machine sees of itself is not all.
    m = Machine(refuses=[BAD])
    trial_of(m, BAD)
    m.events += [(m.now + n, m.enter) for n in range(5, 100, 10)]
    start = m.now
    m.watch(1000)
    check("the last login moves the time", m.system() == GOOD and m.back_at - start >= 110, m.back_at - start)


def nobody_stays_blocked():
    """sshd blocks who tried in vain, until it starts again. That can fail, and the guard can be killed just before."""
    for how, n in itertools.product(("error", "crash"), range(12)):
        m = Machine(refuses=[BAD])
        real, started, seen, armed = m.run, [1.0], [], []

        def run(*c, **k):
            if c[:2] == ("systemctl", "list-units"):
                return subprocess.CompletedProcess(c, 0, "sshd.service loaded active running\n", "")
            if "--property=ActiveEnterTimestampMonotonic" in c:
                return subprocess.CompletedProcess(c, 0, f"{started[0] * 1e6:.0f}\n", "")
            if armed and m.system() == GOOD and g.load():
                seen.append(c)
                if len(seen) in (n, n + 1):
                    if how == "crash":
                        raise Crash
                    return subprocess.CompletedProcess(c, 1, "", "no")
            if c[:2] == ("systemctl", "restart") and "sshd.service" in c:
                started[0] = m.now
            return real(*c, **k)

        g.run = run
        trial_of(m, BAD)
        armed.append(True)
        blocked = m.now + 1
        end = m.watch(1000)
        check("sshd has started since", end == "over" and m.system() == GOOD and started[0] > blocked, (how, n, end, started))


def sshd_starts_again_only_after_a_lockout():
    """It refuses everybody for a moment then. So once when somebody could not log in, or when nobody could test it, and
    never when only a switch is finished that was cut off or this switch back already started sshd."""
    cases = (
        ("an undo that was cut off", "undo", (), None, 0, 0),
        ("a change that was cut off", "apply", (), None, 0, 0),
        ("a lockout", "apply", (BAD,), None, 0, 1),
        ("a lockout whose switch back started sshd", "apply", (BAD,), "back", 0, 0),
        ("a cut-off undo in a lockout", "undo", (BAD,), None, 0, 1),
        ("a cut-off undo that started sshd before logins failed", "undo", (BAD,), "undo", 0, 1),
        ("a second attempt after the first started sshd", "apply", (BAD,), "first", 1, 1),
        ("nobody could test it", "undo", None, None, 0, 1),
    )
    for what, by, before, fresh, hangs, times in cases:
        m = Machine(refuses=before or (), hangs=hangs)
        real, look, started, restarts = m.run, m.look, [1.0], []

        def run(*c, **k):
            if c[:2] == ("systemctl", "list-units"):
                return subprocess.CompletedProcess(c, 0, "sshd.service loaded active running\n", "")
            if "--property=ActiveEnterTimestampMonotonic" in c:
                return subprocess.CompletedProcess(c, 0, f"{started[-1] * 1e6:.0f}\n", "")
            if len(c) > 1 and c[1] == "--back":
                done = real(*c, **k)
                if fresh == "back" or fresh == "first" and m.activations == 1:
                    started.append(m.now)
                return done
            if c[:2] == ("systemctl", "restart") and "sshd.service" in c:
                restarts.append(m.now)
                started.append(m.now)
            return real(*c, **k)

        g.run = run
        trial_of(m, BAD)
        if by == "undo":
            m.begin(GOOD, "undo")
            if fresh == "undo":
                started.append(m.now)
        m.live(f"{GOOD}\n{BAD}")
        if before is None:
            g.look = lambda b=None: look(b) | ({"measured": False, "why": "no answer", "own": None} if m.system() == BAD else {})
        end = m.watch(1000)
        check(f"{what}: sshd starts {times} times", end == "over" and m.system() == GOOD and len(restarts) == times, (end, m.system(), restarts, started))


def ssh_is_off_on_purpose():
    """The config has "ssh: false". Nobody can log in then, and that is what somebody wants."""
    folder = Path(tempfile.mkdtemp())
    (folder / "off/units").mkdir(parents=True)
    (folder / "off/units/sshd.service").symlink_to("/dev/null")
    (folder / "on").mkdir()
    real = g.ssh_is_off
    check("a masked sshd", real(folder / "off") and not real(folder / "on"), "")
    for off, want in ((BAD, BAD), ("", GOOD)):
        SAID.clear()
        m = Machine(refuses=[BAD])
        g.ssh_is_off = lambda system: system == off
        try:
            m.begin(BAD)
            m.switch(BAD)
            end = m.watch(1000)
        finally:
            g.ssh_is_off = real
        check(f"{off or 'nobody'} turned it off", end == "over" and m.system() == want, (end, m.system()))
        check("it says so", any("turns SSH off" in s for s in SAID) == bool(off), SAID[-5:])


def card_gets_its_seconds():
    """Going back turns the card on, and it needs some seconds for its address. A repair in that time takes the address away again."""
    real = g.go
    for needs, repairs in ((4, False), (60, True)):
        SAID.clear()
        m = Machine(refuses=[BAD], fault="network")
        m.begin(BAD)
        m.switch(BAD)
        back, ran = [], []

        def go(*a):
            real(*a)
            back.append(m.now)
            m.dead = True
            m.events.append((m.now + needs, lambda: setattr(m, "dead", False)))

        real_repair = g.repair
        g.go, g.repair = go, lambda *a: (ran.append(m.now), real_repair(*a))
        try:
            end = m.watch(400)
        finally:
            g.go, g.repair = real, real_repair
        check(f"a card that needs {needs} s", m.system() == GOOD and end == "over" and bool(ran) == repairs, (end, back, ran))
        check("a repair waits some seconds, and not long", not ran or 1 <= ran[0] - back[0] <= 12, (back, ran))


def who_came_long_ago():
    """The service was killed while nobody can log in, and its journal has somebody from before that."""
    m = Machine(refuses=[BAD])
    m.enter()
    m.now += 100
    m.breaks_at = m.now
    trial_of(m, BAD)
    real_write(g.SEEN, str(m.now))
    m.watch(1000)
    check("that does not count again", m.system() == GOOD and m.back_at - m.lost_at <= 45, (m.system(), m.back_at - m.lost_at))


def who_came_from_outside():
    Machine()
    g.logins, said = real_logins, []
    g.run = lambda *c, **k: subprocess.CompletedProcess(c, 0, said[0] if c[0] == "journalctl" else json.dumps([{"ifname": "eth0", "addr_info": [{"local": "192.0.2.1"}]}]), "")
    line = "100.500000 vm sshd-session[7]: Accepted {} for {} from {} port 5 ssh2{}\n-- cursor: s=1;i=2\n"
    print_ = "SHA256:iK0/x+y"
    for how, user, who, rest, want in (
        ("publickey", "agent", "192.0.2.9", f": ED25519 {print_}", [(100.5, print_, "192.0.2.9")]), ("publickey", "agent", "2001:db8::9", f": ED25519 {print_}", [(100.5, print_, "2001:db8::9")]),
        ("publickey", "agent", "192.0.2.1", f": ED25519 {print_}", []), ("publickey", "agent", g.THERE, f": ED25519 {print_}", []),
        ("publickey", "agent", "127.0.0.1", f": ED25519 {print_}", []), ("publickey", "agent", "::1", f": ED25519 {print_}", []), ("publickey", "root", "192.0.2.9", f": ED25519 {print_}", []),
        # That proves no key, only the moment.
        ("password", "agent", "192.0.2.9", "", [(100.5, "", "192.0.2.9")]),
    ):
        said[:] = [line.format(how, user, who, rest)]
        check("a login", g.logins("c") == (want, "s=1;i=2"), (how, user, who, g.logins("c")))
    # Without its own addresses, nobody knows who came from outside. The next look reads the same lines again.
    said[:] = [line.format("publickey", "agent", "192.0.2.1", f": ED25519 {print_}")]
    real = g.run
    g.run = lambda *c, **k: real(*c, **k) if c[0] == "journalctl" else subprocess.CompletedProcess(c, 124, "", g.LATE)
    check("no answer about the addresses", g.logins("c") == ([], "c"), g.logins("c"))
    # ssh-keygen -l says the same.
    key = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl"
    check("the name of a key", g.fingerprint(key) == "SHA256:+DiY3wvvV6TuJJhbpZisF/zLDA0zPMSvHdkr4UvCOqU", g.fingerprint(key))


def quiet_while_it_switches():
    """A look would take time from the switch. But one that hangs must not stop all looks."""
    for held, looks in ((2, 0), (100, 1)):
        m = Machine(refuses=[BAD])
        m.until = m.now + 1000
        m.begin(BAD)
        start, seen = m.now, []
        real = m.look
        g.look = lambda before=None: seen.append(m.now) or real(before)
        with g.lock(g.SWITCH_LOCK):
            m.watch(held)
        check("no look for 5 s, and then one", bool(seen) == bool(looks) and all(at - start >= 4.9 for at in seen), (held, seen, start))


def menu_of_the_boot_loader():
    """The power went after GRUB got the new system by its own path, and before the profile had it."""
    for refuses in ((), (BAD,)):
        m = Machine(refuses=refuses)
        trial_of(m, BAD, default=GOOD)
        g.GRUB.write_text(f"linux /kernel init={BAD}/init\n")
        m.start_again()
        m.link(g.CURRENT, BAD)
        end = m.watch(1000)
        check("the menu starts the good system again", g.GRUB.read_text() == f"init={g.DEFAULT}/init\n" and m.system() == GOOD and end == "over", (refuses, g.GRUB.read_text(), end))
    m = Machine()
    trial_of(m, GOOD, "undo")
    g.GRUB.write_text(f"linux /kernel init={BAD}/init\n")
    check("it is not there when the next start is of another one", not g.arrived(GOOD))
    for text in ("", "linux /kernel init=/nix/va"):
        g.GRUB.write_text(text)
        check("nor when nobody can know it", not g.arrived(GOOD) and g.arrived(GOOD, menu=False), text)
    g.GRUB.write_text(f"init={GOOD}/init\n")
    check("by its own path is good too", g.arrived(GOOD))
    g.GRUB.unlink()
    (g.LOADER / "entries").mkdir(parents=True)
    (g.LOADER / "loader.conf").write_text("timeout 5\npreferred nixos-abc.conf\ndefault nixos-*\n")
    (g.LOADER / "entries/nixos-abc+2-1.conf").write_text(f"options init={BAD}/init quiet\n")
    check("also with UEFI", not g.arrived(GOOD))
    (g.LOADER / "entries/nixos-abc+2-1.conf").write_text(f"options init={g.DEFAULT}/init quiet\n")
    check("and there it can be right", g.arrived(GOOD))
    for count, want in (("", True), ("+3", True), ("+2-1", True), ("+10-1", True), ("+0-3", False), ("+0", False)):
        [path.rename(g.LOADER / f"entries/nixos-abc{count}.conf") for path in (g.LOADER / "entries").iterdir()]
        check("an entry without starts left does not start", g.arrived(GOOD) == want, count)
    # The mark of a switch that is done, when only links in the home folder are missing.
    [path.rename(g.LOADER / "entries/nixos-abc.conf") for path in (g.LOADER / "entries").iterdir()]
    for live, mark, want in ((f"{BAD}\n{GOOD}\n{GOOD}", "", False), (f"{BAD}\n{GOOD}", GOOD, True), (f"{BAD}\n{GOOD}", BAD, False), (GOOD, "", True), (f"{GOOD}\n{BAD}", GOOD, False)):
        m.live(live)
        g.NO_HOME.write_text(mark)
        check("a switch that is done says so", g.arrived(GOOD) == want, (live, mark))
    # Somebody has a menu of their own.
    m = Machine()
    g.GRUB.write_text("init=/other/linux/init\n")
    trial_of(m, BAD)
    end = m.watch(1000)
    check("a menu that never named us does not take back a good change", m.system() == BAD and end == "over", (m.system(), end))


def look_has_an_end():
    """Every command hangs."""
    m = Machine()
    g.look, g.run = real_look, real_run
    start = m.now

    def hangs(command, timeout=None, **more):
        # Nobody waits for the cleanup.
        if threading.current_thread().daemon or threading.current_thread() is threading.main_thread():
            m.now += timeout
        raise subprocess.TimeoutExpired(command, timeout)

    real, g.subprocess.run = g.subprocess.run, hangs
    g.CURRENT.with_name("sshd").touch()
    try:
        ways = g.look()
    finally:
        g.subprocess.run = real
    check("the look ends", m.now - start <= g.LOOK + 0.1, m.now - start)
    check("and it says nothing", not ways["measured"], ways)


def only_a_key_that_was_used():
    """"old" works, and nobody has "wrong"."""
    both = {GOOD: [KEYS["old"]], BAD: [KEYS["old"], KEYS["wrong"]], OTHER: [KEYS["wrong"]]}
    for ended in (False, True):
        m = Machine(keys=both)
        m.enter()
        trial_of(m, BAD)
        m.until = m.now + 2000
        m.events.append((m.now + 20, m.enter))
        m.watch(400 if ended else 60)
        check("the first change is good", m.system() == BAD and g.STATE.exists() != ended, SAID[-3:])
        SAID.clear()
        m.until = m.now + 1000
        m.begin(OTHER)
        check("it says so before the switch", any("within 39 seconds after this change" in s for s in SAID), SAID)
        m.switch(OTHER)
        end = m.watch(1000)
        check("a key that nobody used is no way in", m.system() == (BAD if ended else GOOD) and end == "over" and not m.restarts, (ended, m.system(), end, SAID[-5:]))
    # Its name. sshd refuses a file that a home profile links into the store, so its keys let nobody in.
    Machine()
    system, home, linked = root + "/system", {"/home/agent/.ssh/authorized_keys": f"{KEYS['wrong']} of the home"}, {}
    for file, text in (("sshd_config", "AuthorizedKeysFile %h/.ssh/authorized_keys /etc/ssh/authorized_keys.d/%u\n"),
                       ("authorized_keys.d/agent", f"# {KEYS['old']} off\n{KEYS['new']} my laptop\n")):
        Path(system, "etc/ssh", file).parent.mkdir(parents=True, exist_ok=True)
        Path(system, "etc/ssh", file).write_text(text)
    real_read, real_path = g.read, os.path.realpath
    g.read = lambda path: home[str(path)] if str(path) in home else real_read(path)
    os.path.realpath = lambda path, **k: linked.get(str(path)) or real_path(path, **k)
    try:
        check("the keys of another system", g.named_keys(system) == {KEYS["new"]: "my laptop", KEYS["wrong"]: "of the home"}, g.named_keys(system))
        linked["/home/agent/.ssh/authorized_keys"] = "/nix/store/home/files/.ssh/authorized_keys"
        check("not those of a link into the store", g.named_keys(system) == {KEYS["new"]: "my laptop"}, g.named_keys(system))
    finally:
        g.read, os.path.realpath = real_read, real_path
    # Somebody has the new one. Also when the login comes while the switch still runs, and another machine has only the old one.
    for late in (False, True):
        m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["new"]]})
        real = m.ways
        m.ways = lambda can, real=real, m=m: {**real(can), "others": {"b": (2 if m.system() == GOOD else 1, [])}}
        m.enter()
        m.until = m.now + 1000
        SAID.clear()
        m.begin(BAD)
        g.load()["ways"]["others"] == {"b": []} or check("the other machine counts", False, g.load()["ways"]["others"])
        with g.lock(g.SWITCH_LOCK):
            m.link(g.CURRENT, BAD)
            m.now += 1
            if late:
                m.enter("new")
            m.now += 3
            m.switch(BAD)
            g.os.utime(g.CURRENT, (m.time() - 4, m.time() - 4), follow_symlinks=False)
        if not late:
            m.events.append((m.now + 25, lambda m=m: m.enter("new")))
        end = m.watch(1000)
        check("a new key stays", m.system() == BAD and end == "over" and not m.activations, (late, m.system(), end, SAID[-4:]))
        check("and it says which one", any(g.fingerprint(KEYS["new"]) in s for s in SAID), SAID[-4:])


def who_has_the_lock():
    """A real program has the lock of the switch: the one that made the bad change, or one that makes another change."""
    for who in ("the same", "another", "a repair"):
        m = Machine(refuses=[BAD])
        m.until = m.now + 1000
        holder = subprocess.Popen([sys.executable, "-c", "import fcntl,os,sys,time; f=open(sys.argv[1],'r+'); fcntl.flock(f,2); extra=open(os.devnull); print(1,flush=True); time.sleep(60)", g.SWITCH_LOCK.as_posix()], stdout=subprocess.PIPE)
        holder.stdout.readline()
        trial_of(m, BAD)
        trial = g.load()
        check("who has it is found", g.holders() == {holder.pid: holder.pid}, g.holders())
        # To look through all programs of this computer takes long.
        g.holders, real = lambda: {holder.pid: holder.pid} if holder.poll() is None else {}, g.holders
        trial["holder"] = holder.pid if who == "the same" else 1
        g.save(trial)
        start = m.now
        if who == "a repair":
            m.events.append((m.now + 1, lambda: g.save({**trial, "since": m.now})))
        # Simulated time runs far faster than wall time, so wait for the killed child to release its flock.
        real_kill = g.os.kill

        def kill_and_reap(pid, sig, h=holder, rk=real_kill):
            rk(pid, sig)
            if pid == h.pid and sig == g.signal.SIGKILL:
                h.wait()

        g.os.kill = kill_and_reap
        try:
            file = g.take_switch_lock(trial, m.now + 15)
        finally:
            g.os.kill, g.holders = real_kill, real
        took = m.now - start
        alive = holder.poll() is None
        holder.kill()
        holder.wait()
        if file:
            file.close()
        want = {"the same": (False, True, 3, 4.5), "another": (False, True, 15, 16.5), "a repair": (True, False, 1, 2)}[who]
        check(who, (alive, bool(file)) == want[:2] and want[2] <= took <= want[3], (who, alive, bool(file), took))


def the_lock_is_number_9():
    """The thread that cleans up after a look closes its own number while the way back runs, or just before. When that was 9, it closed the
    lock that agos-activate got, and the guard ended in the middle of going back. Here the files and the threads are real."""
    for early in (False, True):
        # As in a new process.
        with contextlib.suppress(OSError):
            os.close(9)
        m = Machine(refuses={BAD})
        m.begin(BAD)
        m.switch(BAD)
        ended, got = threading.Event(), []

        def clean():
            """What still cleans up does it now."""
            ended.set()
            for thread in threading.enumerate():
                if thread not in (threading.main_thread(), threading.current_thread()) and thread not in lookers:
                    thread.join()
            ended.clear()

        def look(before=None):
            lookers.update(t for t in threading.enumerate() if t._target is not g.close)
            clean()
            with g.outside():
                ways = m.look(before)
                # The next number is 9, or a later one when somebody has it.
                low = [os.dup(0)]
                while low[-1] < 9:
                    low.append(os.dup(0))
                os.close(low.pop())
            for number in low:
                os.close(number)
            return ways

        def run(*command, **more):
            if command[:3] in (("ip", "link", "del"), ("ip", "netns", "del")):
                ended.wait(10)
                return subprocess.CompletedProcess(command, 0, "", "")
            if command[0].endswith("agos-activate"):
                if early:
                    clean()
                child = subprocess.Popen(["sleep", "10"], pass_fds=more["pass_fds"])
                clean()
                got.append(g.owner(Path(f"/proc/{child.pid}/fd/9")))
                child.kill()
                child.wait()
            return m.run(*command, **more)

        lookers, before = set(), len(SAID)
        g.look, g.run = look, run
        over = m.watch(400)
        ended.set()
        free = subprocess.run(["flock", "--nonblock", g.SWITCH_LOCK, "true"]).returncode == 0
        check(f"{early=}: it goes back, and the service does not end before", over == "over" and m.system() == GOOD and not [s for s in SAID[before:] if "ended" in s], (over, m.system(), SAID[before:]))
        check(f"agos-activate has the lock, {early=}", got == [os.getpid()], got)
        check("afterwards another program gets the lock", free)


def who_came_while_it_waited():
    """It takes time to get the lock, and somebody logs in meanwhile."""
    m = Machine(refuses=[BAD])
    trial_of(m, BAD)
    real, waits = g.take_switch_lock, []

    def slow(*a):
        waits.append(m.now)
        m.sleep(2)
        if len(waits) == 1:
            m.enter()
        return real(*a)

    g.take_switch_lock = slow
    try:
        m.watch(1000)
    finally:
        g.take_switch_lock = real
    check("then it looks again", len(waits) > 1 and waits[1] - waits[0] >= 24 and m.system() == GOOD, waits)


def always_with_the_lock():
    """Nobody can switch while it repairs or restarts."""
    seen = []
    m = Machine(refuses=[BAD])
    trial_of(m, BAD)
    m.dead = True
    real, real_restart = g.repair, g.restart

    def held(name, answer):
        with g.lock(g.SWITCH_LOCK, wait=False) as free:
            seen.append((name, bool(free)))
        return answer

    g.repair, g.restart = lambda *a: held("repair", None), lambda *a: held("restart", False)
    try:
        m.watch(300)
    finally:
        g.repair, g.restart = real, real_restart
    check("nobody else can have it", {n for n, _ in seen} == {"repair", "restart"} and not any(free for _, free in seen), seen[:6])


def cut_off():
    for by, want, default, goal in (("apply", BAD, GOOD, GOOD), ("undo", GOOD, GOOD, GOOD), ("undo", OTHER, OTHER, OTHER)):
        for fault in faults():
            m = Machine()
            trial_of(m, BAD)
            if by == "undo":
                m.begin(want, by)
            # It was killed before the switch, and the default can be new already.
            m.link(g.CURRENT, BAD)
            m.link(g.DEFAULT, default)
            m.calls, m.fail, m.how = 0, fault.get("fail"), fault.get("how")
            end = m.watch(1500)
            check("what was cut off ends", m.system() == goal == os.path.realpath(g.DEFAULT) and end == "over", (by, want, fault, end, m.system()))
    m = Machine()
    trial_of(m, BAD)
    m.link(g.CURRENT, OTHER)
    m.start_again()
    m.link(g.CURRENT, OTHER)
    m.watch(1000)
    check("an unexpected system after a start is not the good one", m.system() == GOOD, m.system())


def installer_decides():
    """Its file is there until the install is confirmed, and the other one as soon as somebody has reached this start."""
    def start(current=GOOD, **more):
        m = Machine(**more)
        m.until = m.now + 5000
        g.INSTALLER.write_text("")
        return m

    # Nobody has reached it. Each test login would count as somebody.
    m = start(refuses=[BAD])
    sys.argv[1:] = ["look"]
    g.look, g.os.geteuid, real = real_look, lambda: 0, os.geteuid
    try:
        g.main()
    finally:
        g.os.geteuid = real
    m.begin(BAD)
    m.switch(BAD)
    check("it says what it cannot see", any("not confirmed yet" in s for s in SAID[-3:]), SAID[-3:])
    end = m.watch(900)
    asked = [c for c in m.ran if "ssh" in c or "netns" in c]
    check("no login, and nothing happens", not asked and not g.WAYS.exists() and end == "goes on" and m.system() == BAD and not m.activations, (asked[:2], end, m.system()))
    # Now somebody has, and the file stays, maybe for days.
    g.look = m.look
    g.REACHED.write_text("")
    begins, m.lost_at = m.now, None
    end = m.watch(1000)
    check("then the clocks start new", m.system() == GOOD and end == "over" and 20 <= m.back_at - begins <= 45, (m.system(), end, m.back_at and m.back_at - begins))
    m = start(refuses=[BAD])
    g.REACHED.write_text("")
    trial_of(m, BAD)
    m.watch(1000)
    check("with both files it works as always", m.system() == GOOD and m.looks > 1, (m.system(), m.looks))
    # A good change, and a start in the middle of its trial.
    m = start()
    g.REACHED.write_text("")
    trial_of(m, BAD)
    m.watch(100)
    g.REACHED.unlink()
    m.start_again()
    looks = m.looks
    m.watch(600)
    check("after a start, it waits again", m.looks == looks and g.STATE.exists(), (looks, m.looks))
    g.REACHED.write_text("")
    begins = m.now
    end = m.watch(1000)
    check("and then the five minutes begin", m.system() == BAD and end == "over" and m.now - begins >= 295, (m.system(), end, m.now - begins))
    # The install ends in the middle.
    m = start(refuses=[BAD])
    trial_of(m, BAD)
    g.INSTALLER.unlink()
    m.watch(1000)
    check("a change by hand during an install has a trial too", m.system() == GOOD, m.system())


def no_change_without_a_watcher():
    for old in (False, True):
        for n in range(1, 30):
            m = Machine()
            m.until = m.now + 1000
            if old:
                m.begin(OTHER)
                m.switch(OTHER)
            before = g.read(g.STATE)
            m.calls, m.fail = 0, n
            # A start of the service that fails is tried again, so all of them fail here.
            real, m.run = m.run, None
            g.run = lambda *c, **k: subprocess.CompletedProcess(c, 1, "", "no") if c[0] == "systemd-run" else real(*c, **k)
            try:
                m.begin(BAD)
                check("begin fails when nobody watches", False, (old, n))
            except SystemExit as error:
                check("begin says so", error.code not in (0, None), error.code)
            check("the trial from before stays as it was", g.read(g.STATE) == before or old and json.loads(before) == g.load(), (old, n))
            check("nothing is left of a new one", old or not g.COPY.exists() and not g.RESERVE.exists(), (old, n))
    m = Machine()
    m.until = m.now + 100
    g.os.posix_fallocate, real = lambda *a: (_ for _ in ()).throw(OSError("full")), g.os.posix_fallocate
    try:
        m.begin(BAD)
        check("no space for the way back: no change", False)
    except SystemExit:
        check("and no trial", not g.STATE.exists())
    finally:
        g.os.posix_fallocate = real
    m = Machine(dead=True)
    m.until = m.now + 100
    m.begin(BAD)
    check("a repair is possible when nobody can log in", not g.STATE.exists() and "nobody can log in here now" in SAID[-1], SAID[-1])


def not_measured():
    """The test itself fails. That is no login, and no "nobody can log in" either."""
    broken = {"measured": False, "why": "no netns", "at": 0, "own": None, "cards": {}, "others": {}, "keys": []}
    for good_looks, skip, want in ((0, False, "refused"), (1, False, "trial"), (0, True, "no trial")):
        m = Machine()
        m.until, left, real = m.now + 1000, [0], m.look
        g.look = lambda before=None: broken if left.append(0) or good_looks == 0 or len(left) == 2 else real(before)
        if skip:
            g.SKIP.write_text("")
        try:
            m.begin(BAD)
            got = "trial" if g.STATE.exists() else "no trial"
        except SystemExit as error:
            got = "refused" if "no netns" in error.code and "agos guard skip" in error.code else error.code
        check("before a change", got == want and not g.SKIP.exists(), (good_looks, skip, got))
    # In the trial. For some looks it says nothing, and until the deadline it goes back.
    for bad_looks, stays in ((6, True), (1000, False)):
        m = Machine()
        trial_of(m, BAD)
        left, real = [], m.look
        g.look = lambda before=None, real=real, left=left, bad_looks=bad_looks, m=m: (m.sleep(2), broken)[1] if left.append(0) or len(left) <= bad_looks and m.system() == BAD else real(before)
        start = m.now
        end = m.watch(1000)
        check("in the trial", m.system() == (BAD if stays else GOOD) and end == "over" and (stays or 52 <= m.now - start), (bad_looks, m.system(), end, m.now - start))
    # No file in the memory can be written, for the whole trial.
    m = Machine(refuses=[BAD])
    trial_of(m, BAD)
    m.full = g.RUN
    end = m.watch(1000)
    check("/run is full", m.system() == GOOD == os.path.realpath(g.DEFAULT) and m.back_at - m.lost_at <= 90, (m.system(), end, SAID[-5:]))


def parts_of_a_look():
    """The real look, and some of its commands fail."""
    cards = [{"ifname": name, "flags": ["UP", "LOWER_UP"], "addr_info": [{"family": "inet", "scope": "global", "local": address}]} for name, address in (("eth0", "192.0.2.5"), ("eth1", "203.0.113.5"))]
    routes = [{"dst": "default", "gateway": "192.0.2.1", "dev": name, "flags": []} for name in ("eth0", "eth1")]

    def look(fails=lambda command: False, before=None, ends={}):
        Machine()
        g.look, g.logins = real_look, lambda cursor: ([], "c")
        filters = []

        def run(*c, seconds=6, always=False, **more):
            if fails(c):
                return subprocess.CompletedProcess(c, 2, "", "it failed")
            if c[:2] == ("tc", "filter") and "add" in c:
                filters.append(c[c.index("dst_ip") + 1])
            said = {("ip", "-j", "addr"): json.dumps(cards), ("ip", "-j", "-4"): json.dumps(routes), ("tc", "filter", "show"): " ".join(f"dst_ip {f}" for f in filters)}.get(c[:3], "")
            return subprocess.CompletedProcess(c, ends.get(c[:3], 0), g.SPACE if "ssh" in c else said, "")

        g.run = run
        return g.look(before)

    fine = look()
    levels = lambda ways: {name: card["logins"].get("4", "none") for name, card in ways["cards"].items()}
    check("all works", fine["measured"] and fine["own"] == 2 and levels(fine) == {"eth0": 2, "eth1": 2} and fine["default"] == ["4"] and len(fine["routers"]) == 2, fine)
    one = look(lambda c: c[:3] == ("tc", "filter", "add") and "203.0.113.5" in c)
    check("no redirect for one card", levels(one) == {"eth0": 2, "eth1": None} and one["own"] == 2, one)
    for name, fails in (("no redirect at all", lambda c: c[0] == "tc"), ("only the list of them fails", lambda c: c[:3] == ("tc", "filter", "show"))):
        check(name, levels(look(fails)) == {"eth0": None, "eth1": None}, name)
    check("in the trial, that is not a login", g.judge(fine, one)[1] == "network", g.judge(fine, one))
    for status, want in ((0, "192.0.2.9"), (2, ""), (124, None), (127, None)):
        ways = look(lambda c: False, {**fine, "client": "192.0.2.9", "others": {}}, {("ip", "route", "get"): status})
        check("the way to the last client", ways["client"] == want, (status, ways["client"]))
    for name, fails in (("no network for the test", lambda c: "netns" in c and "add" in c), ("no key", lambda c: c[0] == "ssh-keygen")):
        ways = look(fails)
        check(name, not ways["measured"] and "it failed" in ways["why"] and not g.works(ways), ways)
    Machine()
    g.look, g.write = real_look, lambda *a: (_ for _ in ()).throw(OSError("no space"))
    ways = g.look()
    check("/run is full", not ways["measured"] and "no space" in ways["why"], ways)
    for said, error, status, want in ((g.SPACE, "", 0, 2), ("entered\n", "", 1, -1), ("", "agent@x: Permission denied (publickey).", 255, 1), ("", "Connection refused", 255, 0),
                                      ("", "no answer", 124, 0), ("", g.LATE, 124, None), ("", "", 127, None), ("", 'nsenter: cannot open network namespace', 1, None)):
        g.run = lambda *c, **k: subprocess.CompletedProcess(c, status, said, error)
        check("a login", g.login(g.RUN, "x") == want, (said, error, status, g.login(g.RUN, "x")))


def system_outside_the_store():
    """dev/tests/firewall.sh makes one below /run. The cleanup of the store cannot delete it."""
    m = Machine(current="/run/agos-test")
    m.until = m.now + 100
    m.begin(BAD)
    check("it has a trial", (g.load() or {}).get("good") == "/run/agos-test", SAID[-1:])
    names = sorted(os.readlink(path) for path in g.ROOTS.iterdir())
    check("and the new one is kept", BAD in names and not any(name.startswith("/run") for name in names), names)


def changes_go_back_together():
    m = Machine(refuses=[OTHER])
    trial_of(m, BAD)
    m.watch(200)
    m.until = m.now + 100
    m.begin(OTHER)
    m.switch(OTHER)
    check("the way back stays", g.load()["good"] == GOOD and g.load()["changes"] == [BAD, OTHER], g.load()["changes"])
    m.watch(1000)
    check("both go back", m.system() == GOOD and g.read(g.REASON).startswith(f"{BAD} {OTHER} went back to {GOOD}: "), g.read(g.REASON))


def who_can_log_in():
    card = lambda four=None, six=None, up=True, carrier=True: {"up": up, "carrier": carrier, "addresses": {k: "a" for k, v in (("4", four), ("6", six)) if v is not None},
                                                              "logins": {k: v for k, v in (("4", four), ("6", six)) if v is not None and up and carrier}}
    ways = lambda cards, own=2, others=None, routers=(), keys=("k",), proven=None, knows=True, default=("4",), client="", **more: {
        "cards": cards, "own": own, "others": others or {}, "routers": list(routers), "keys": list(keys), "proven": list(keys if proven is None else proven), "knows": knows, "default": list(default), "client": client, "measured": True, "why": "", **more}
    wrong, silent, key, fine = "machine", "network", "key", ""
    for name, before, now, want in (
        ("all works", ways({"a": card(2)}), ways({"a": card(2)}), fine),
        ("the address of the card is closed", ways({"a": card(2)}), ways({"a": card(0)}), wrong),
        ("only IPv6, and that is closed", ways({"a": card(six=2)}), ways({"a": card(six=0)}), wrong),
        ("IPv6 is closed, and IPv4 works", ways({"a": card(2, 2)}), ways({"a": card(2, 0)}), wrong),
        ("the router gives no IPv6 any more", ways({"a": card(2, 2)}), ways({"a": card(2)}), fine),
        ("IPv4 is gone", ways({"a": card(2, 2)}), ways({"a": card(six=2)}), silent),
        ("a card without a cable does not answer for another", ways({"a": card(2), "b": card(2, carrier=False)}), ways({"a": card(0), "b": card(2, carrier=False)}), wrong),
        ("a second card gets its cable in the trial, and does not answer for the first", ways({"a": card(2), "b": card(2, carrier=False)}), ways({"a": card(0), "b": card(2)}), wrong),
        ("a second card gets its cable in the trial, and refuses", ways({"a": card(2), "b": card(2, carrier=False)}), ways({"a": card(2), "b": card(0)}), fine),
        ("one of two cards loses its cable", ways({"a": card(2), "b": card(2)}), ways({"a": card(2, carrier=False), "b": card(2)}), fine),
        ("one of two cards is unplugged", ways({"a": card(2), "b": card(2)}), ways({"b": card(2)}), fine),
        ("one of two cards is turned off", ways({"a": card(2), "b": card(2)}), ways({"a": card(2, up=False), "b": card(2)}), wrong),
        ("one of two cards refuses", ways({"a": card(2), "b": card(2)}), ways({"a": card(0), "b": card(2)}), wrong),
        ("no cable any more", ways({"a": card(2)}), ways({"a": card(2, carrier=False)}), silent),
        ("the card is off", ways({"a": card(2)}), ways({"a": card(2, up=False)}), wrong),
        ("a new card does not count", ways({"a": card(2)}), ways({"a": card(2), "b": card(0)}), fine),
        ("alone, without a network", ways({}), ways({}), fine),
        ("alone, and SSH stops", ways({}), ways({}, own=0), wrong),
        ("only asks for a key", ways({"a": card(2)}), ways({"a": card(1)}, own=1), wrong),
        ("an older release only asks for a key", ways({"a": card(2)}), ways({"a": card(1)}, own=1, knows=False, older=True), fine),
        ("a release with agos-guard drops its key folder and only asks for a key", ways({"a": card(2)}), ways({"a": card(1)}, own=1, knows=False, older=False), wrong),
        ("the router is away", ways({"a": card(2)}, routers=["r"]), ways({"a": card(2)}), silent),
        ("another machine can", ways({"a": card(2)}, others={"b": []}), ways({"a": card(0)}, others={"b": (2, [])}), fine),
        ("another machine is there and cannot", ways({"a": card(2)}, others={"b": []}), ways({"a": card(2)}, others={"b": (0, [])}), wrong),
        ("another machine is off", ways({"a": card(2)}, others={"b": []}), ways({"a": card(2)}, others={"b": (None, [])}), fine),
        ("one is off, and one cannot", ways({"a": card(2)}, others={"b": [], "c": []}), ways({"a": card(2)}, others={"b": (None, []), "c": (0, [])}), wrong),
        ("the IPv6 address that worked is gone, and IPv4 never worked", ways({"a": card(0, 2)}), ways({"a": card(0)}), silent),
        ("all keys are new", ways({"a": card(2)}), ways({"a": card(2)}, keys=["new"]), key),
        ("another machine has only an old key", ways({"a": card(2)}, others={"b": []}), ways({"a": card(2)}, others={"b": (1, [])}), key),
        ("nobody could test one card", ways({"a": card(2)}), ways({"a": {**card(2), "logins": {"4": None}}}), silent),
        ("nobody could test a card that never let in", ways({"a": card(0)}), ways({"a": {**card(2), "logins": {"4": None}}}), fine),
        ("nobody could test anything", ways({"a": card(2)}), ways({}, own=None, measured=False), silent),
        ("the shell does not work", ways({"a": card(2)}), ways({"a": card(-1)}, own=-1), wrong),
        ("the default route is gone", ways({"a": card(2)}, routers=["r"]), ways({"a": card(2)}, default=()), wrong),
        ("it went with the address", ways({"a": card(2)}, routers=["r"]), ways({"a": card(2, carrier=False)}, default=()), silent),
        ("no default route before", ways({"a": card(2)}, default=()), ways({"a": card(2)}, default=()), fine),
        ("only the one of IPv6 is gone", ways({"a": card(2, 2)}, default="46"), ways({"a": card(2, 2)}, default="4"), fine),
        ("only the one of IPv4 is gone", ways({"a": card(2, 2)}, default="46"), ways({"a": card(2, 2)}, default="6"), wrong),
        ("another router answers", ways({"a": card(2)}, routers=[["a", "r"]]), ways({"a": card(2)}, routers=[["a", "s"]]), fine),
        ("no way to the last client", ways({"a": card(2)}, client="192.0.2.9"), ways({"a": card(2)}), wrong),
        ("the cable is out, and the way to the last client went with it", ways({"a": card(2)}, client="192.0.2.9"), ways({"a": card(2, carrier=False)}, default=()), silent),
        ("the change turned the card off", ways({"a": card(2)}, client="192.0.2.9"), ways({"a": card(2, up=False)}, default=()), wrong),
        ("the cable of the card with the routes is out, and another card works", ways({"a": card(2), "b": card(2)}, client="192.0.2.9"),
         ways({"a": card(2, carrier=False), "b": card(2)}, default=()), silent),
        ("nobody could test the way to the last client", ways({"a": card(2)}, client="192.0.2.9"), ways({"a": card(2)}, client=None), silent),
        ("after an install, any card is enough", ways({"a": card(2), "b": card(2)}, guessed=True), ways({"a": card(2), "b": card(0)}), fine),
        ("after an install, no card", ways({"a": card(2), "b": card(2)}, guessed=True), ways({"a": card(0), "b": card(0)}), wrong),
        ("one key is new", ways({"a": card(2)}, keys=["k", "l"]), ways({"a": card(2)}, keys=["l", "new"]), fine),
    ):
        why, got = g.judge(before, now)
        check(name, got == want and bool(why) == bool(got), (got, why))
    before, now = ways({"a": card(2)}, others={"b": []}), ways({"a": card(2)}, others={"b": (1, [])}, keys=["new"])
    check("somebody has used the new key", g.judge(before, now, ["new"], True)[1] == fine and g.judge(before, now, ["new"])[1] == key)
    now["others"]["b"] = (0, [])
    check("no connection is not about keys", g.judge(before, now, ["new"], True)[1] == wrong)


def other_machine_brings_the_number():
    Machine()
    real_write(g.NONCE, "number")
    seen_cmds = []
    for said, status, want in (("asked\ngot number\n", 0, 2), ("asked\ngot number\n", 255, 0), ("asked\nyes\ngot \n", 0, 0), ("asked\n", 124, None), ("asked\ngot ssh: connect to host 192.0.2.5 port 22: Connection timed out\n", 0, 0), ("", 255, None), ("", 124, None), ("yes", 0, None),
                               ("asked\ngot agent@192.0.2.5: Permission denied (publickey).\n", 0, 1), ("asked\ngot agent@a: Permission denied (publickey).\ngot number\n", 0, 2)):
        g.run = lambda *c, **k: (seen_cmds.append(c), subprocess.CompletedProcess(c, status, said, ""))[1]
        check("another machine", g.ask("b", ["a"])[0] is want, (said, status, want))
    ask_cmd = seen_cmds[0]
    check("outbound peer ssh disables ControlMaster and ControlPath", "ControlMaster=no" in ask_cmd and "ControlPath=none" in ask_cmd, ask_cmd)
    check("peer callback ssh disables ControlMaster and ControlPath", "-o ControlMaster=no" in ask_cmd[-1] and "-o ControlPath=none" in ask_cmd[-1], ask_cmd[-1])
    own_cmds = []
    g.run = lambda *c, **k: (own_cmds.append(c), subprocess.CompletedProcess(c, 0, g.SPACE, ""))[1]
    g.login(g.RUN, "198.51.100.1")
    check("own login ssh disables ControlMaster and ControlPath", "ControlMaster=no" in own_cmds[0] and "ControlPath=none" in own_cmds[0], own_cmds[0])


def firewall():
    Machine()
    done = []
    before = {"policy": "ACCEPT", "lines": ["-A INPUT -j nixos-fw", "-A INPUT -p udp -j ACCEPT"], "chains": ["nixos-fw", "old"]}
    now = "-P INPUT DROP\n-P FORWARD ACCEPT\n-N nixos-fw\n-N old\n-N ts-input\n" + "\n".join((
        '-A INPUT -p tcp -m comment --comment "a b" -j DROP', "-A INPUT -j ts-input", "-A INPUT -j old", "-A INPUT -j nixos-fw"))

    def run(*command, **more):
        if command[-1] == "-S":
            return subprocess.CompletedProcess(command, 0, now if command[0] == "iptables" else "", "")
        done.append(" ".join(command[3:]))
        return subprocess.CompletedProcess(command, 0, "", "")

    g.run = run
    g.restore_firewall({"input": {"iptables": before, "ip6tables": {"policy": None, "lines": [], "chains": []}}})
    check("only our lines", [d for d in done if d] == ["-D INPUT -p tcp -m comment --comment a b -j DROP", "-A INPUT -p udp -j ACCEPT", "-P INPUT ACCEPT"], done)
    done.clear()
    g.restore_firewall({"input": {"iptables": before}}, jumps=True)
    check("the last step takes away a jump to a new chain", "-D INPUT -j ts-input" in done and "-D INPUT -j old" not in done, done)


def interrupted_publication():
    """Cut each runtime write between filling and publishing its spare."""
    Machine()
    before = lambda: set(g.RUN.rglob("*"))
    for path in (g.NONCE, g.RUN / "keys/agent", g.SEEN, g.COPY, g.WAYS):
        real_write(path, "one")
        names = before()

        def cut(fd):
            check("no new name during the write", names == before(), path.name)
            raise Crash

        sync, g.os.fsync = g.os.fsync, cut
        try:
            with contextlib.suppress(Crash):
                real_write(path, "two")
        finally:
            g.os.fsync = sync
        check("the previous value survived", g.read(path) == "one", path.name)
        real_write(path, "three")
        check("the next exchange works", g.read(path) == "three" and names == before(), path.name)


def older_guard():
    """Keep the trusted tools even on upgrade. A killed older guard may have left its named key and grant."""
    m = Machine()
    good = m.folder / "old"
    tools = good / "sw/bin"
    tools.mkdir(parents=True)
    for name in ("agos-guard", "agos-activate"):
        (tools / name).touch(mode=0o700)
    g.pin(good)
    check("the trusted pair stays pinned", all((g.TOOLS / tool.name).samefile(tool) for tool in tools.iterdir()))
    grant = g.RUN / "keys/agent"
    for command in ("watch", "accept", "look", "begin"):
        for path in (grant, g.NONCE, g.RUN / "key", g.RUN / "key.pub"):
            real_write(path, "old")
        # begin can use a cached measurement and look can be skipped during an install.
        real_write(g.WAYS, json.dumps(m.ways(True)))
        if command == "look":
            g.INSTALLER.touch()
        else:
            g.INSTALLER.unlink(missing_ok=True)
        sys.argv[1:] = [command, BAD, "apply"] if command == "begin" else [command]
        real, g.os.geteuid = g.os.geteuid, lambda: 0
        try:
            g.main()
        finally:
            g.os.geteuid = real
        check(command + " cleans up a killed older look", not g.read(grant) and not g.read(g.NONCE) and
              not (g.RUN / "key").exists() and not (g.RUN / "key.pub").exists())


def interrupted_look():
    """A late or failed command revokes even after the grant went live."""
    for late in (True, False):
        m = Machine()
        grant = g.RUN / "keys/agent"
        with contextlib.suppress(Crash):
            with g.within(1), g.outside():
                real_write(grant, "live")
                real_write(g.NONCE, "fresh")
                if not late:
                    raise Crash
                m.sleep(2)
                check("out of time", g.run("ssh").stderr == g.LATE)
        check("grant and challenge gone", not g.read(grant) and not g.read(g.NONCE))

    # Even a failed local network setup must let another machine prove a login.
    m = Machine()
    def unavailable(held):
        raise OSError("no private network")
    g.network = unavailable
    g.ask = lambda *args: (2 if g.read(g.NONCE) else 0, [])
    ways = real_look({**m.ways(True), "others": {"second": []}})
    check("another machine could log in", ways["measured"] and ways["own"] is None and ways["others"]["second"][0] == 2, ways)


def nothing_stays_when_it_ends():
    """The network of a look goes away after the look, also when the trial is over and the service ends at once."""
    work = Path(tempfile.mkdtemp())
    script = """
import importlib.util, subprocess, sys, time
from pathlib import Path
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("guard", sys.argv[1])
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)
g.RUN = g.LOCKS = Path(sys.argv[2])
g.NONCE = g.RUN / "nonce"
def run(*command, **more):
    time.sleep(0.3)
    with open(g.RUN / "done", "a") as done:
        print(*command, file=done)
    return subprocess.CompletedProcess(command, 0, "", "")
g.run = run
def look():
    with g.outside():
        pass
g.together(look)
"""
    try:
        subprocess.run([sys.executable, "-c", script, g.__file__, str(work)], check=True, timeout=30)
        done = (work / "done").read_text() if (work / "done").exists() else ""
        check("its network is gone", "ip link del agos-guard" in done, done)
    finally:
        shutil.rmtree(work)


def accepted_trial_does_not_come_back():
    """A restarting watcher must not republish COPY after accept removed the trial and its tools."""
    m = Machine(refuses=[OTHER])
    trial_of(m, BAD)
    # Simulate a watcher restart: accept runs between watch()'s initial load() and writing COPY.
    accepted = False
    real_load = g.load

    def accept_after_first_load():
        nonlocal accepted
        trial = real_load()
        if trial and not accepted:
            accepted = True
            with g.lock(g.SWITCH_LOCK):
                g.end()
        return trial

    g.load = accept_after_first_load
    try:
        end = m.watch(100)
    finally:
        g.load = real_load
    check("accept ended the trial cleanly", end == "over" and not g.STATE.exists() and not g.COPY.exists(), (end, g.STATE.exists(), g.COPY.exists()))
    # The next apply must see no leftover trial, pin its tools, and roll back OTHER to BAD.
    m.until = m.now + 1000
    m.begin(OTHER)
    m.switch(OTHER)
    check("the new trial pinned its tools", (g.TOOLS / "agos-activate").is_symlink() and g.load()["good"] == BAD, (list(g.TOOLS.iterdir()), g.load()))
    end = m.watch(1000)
    check("the new trial rolls back", end == "over" and m.system() == BAD, (end, m.system()))
    # Starting the watcher while SWITCH_LOCK is held (as in begin()) must not deadlock before ready().
    m = Machine()
    trial_of(m, BAD)
    ready_seen = False
    old_ready = g.ready
    g.ready = lambda: nonlocal_ready()

    def nonlocal_ready():
        nonlocal ready_seen
        ready_seen = True

    try:
        with g.lock(g.SWITCH_LOCK):
            m.watch(1)
    finally:
        g.ready = old_ready
    check("watcher becomes ready while switch holds lock", ready_seen)


def restricted_keys_do_not_count():
    """Shell-removing options never count; from=/future expiry-time stay valid while unchanged and need a login when changed."""
    Machine()
    system = Path(root) / "restricted-system"
    (system / "etc/ssh/authorized_keys.d").mkdir(parents=True, exist_ok=True)
    (system / "etc/ssh/sshd_config").write_text("AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u\n")
    key = KEYS["old"]
    cases = [
        (f'restrict,command="/run/current-system/sw/bin/nix-daemon --stdio" {key} builder', False),
        (f'command="echo hi" {key} forced', False),
        (f'restrict {key} no-pty-implicit', False),
        (f'no-pty {key} explicit-no-pty', False),
        (f'from="" {key} empty-from', False),
        (f'expiry-time="20200101" {key} expired-local', False),
        (f'expiry-time="202001010000Z" {key} expired-utc', False),
        (f'expiry-time="notadate" {key} bad-expiry', False),
        (f'cert-authority {key} ca', False),
        (f'unknown-restriction {key} unknown', False),
        (f'restrict,pty,command="nethack" {key} still-command', False),
        (f'no-port-forwarding,no-X11-forwarding,no-agent-forwarding,no-user-rc {key} normal', True),
        (f'restrict,pty {key} pty-allowed', True),
        (f'from="*" {key} any-host', True),
        (f'from="192.0.2.1" {key} narrowed', True),
        (f'expiry-time="20990101Z" {key} future', True),
        (f'from="192.0.2.0/24",expiry-time="20990101Z" {key} scoped', True),
    ]
    for line, want in cases:
        (system / "etc/ssh/authorized_keys.d/agent").write_text(line + "\n")
        found = g.named_keys(str(system))
        got = bool(found) and all(g.fingerprint(k) == g.fingerprint(key) for k in found)
        check(f"key option: {line.split()[0]}", got is want, (line, found))

    def make_sys(folder, auth):
        (folder / "etc/ssh/authorized_keys.d").mkdir(parents=True, exist_ok=True)
        (folder / "etc/ssh/sshd_config").write_text("AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u\n")
        (folder / "etc/ssh/authorized_keys.d/agent").write_text(auth)
        return str(folder)

    def run_key_case(name, good_auth, bad_auth, login_after=False):
        case_dir = Path(tempfile.mkdtemp(dir=root))
        good_sys = make_sys(case_dir / "good", good_auth)
        bad_sys = make_sys(case_dir / "bad", bad_auth)
        mc = Machine(current=good_sys, default=good_sys)
        mc.keys = {good_sys: sorted(g.named_keys(good_sys)), bad_sys: sorted(g.named_keys(bad_sys))}
        mc.enter("old")
        mc.now += 10
        SAID.clear()
        trial_of(mc, bad_sys)
        said_at_begin = list(SAID)
        if login_after:
            mc.events.append((mc.now + 20, lambda mc=mc: mc.enter("old")))
        end = mc.watch(1000)
        return mc, good_sys, bad_sys, end, said_at_begin

    # 1. command= added to plain key: goes back.
    mc, gs, bs, end, said = run_key_case("command-added", f"{key} laptop\n", f'restrict,command="/run/current-system/sw/bin/nix-daemon --stdio" {key} builder\n')
    check("warned before switching to restricted key", any("within 39 seconds after this change" in s for s in said), said)
    check("command= added goes back", end == "over" and mc.system() == gs and mc.activations >= 1, (end, mc.system(), mc.activations))
    # 2. All keys with from=, replaced by a wrong key: goes back.
    mc, gs, bs, end, said = run_key_case("from-replaced-by-wrong", f'from="192.0.2.0/24" {key} laptop\n', f"{KEYS['wrong']} wrong\n")
    check("all keys with from=, replaced by wrong key: goes back", end == "over" and mc.system() == gs and mc.activations >= 1, (end, mc.system(), mc.activations, said))
    # 3. Same from= key stays: stays without a new login.
    mc, gs, bs, end, said = run_key_case("same-from-stays", f'from="192.0.2.0/24" {key} laptop\n', f'from="192.0.2.0/24" {key} laptop\n')
    check("same from= key stays", end == "over" and mc.system() == bs and not mc.activations, (end, mc.system(), mc.activations, said))
    # 4. from= narrowed without new login: goes back; with new login: stays.
    mc, gs, bs, end, said = run_key_case("from-narrowed-no-login", f'from="192.0.2.0/24" {key} laptop\n', f'from="192.0.2.1" {key} laptop\n', login_after=False)
    check("from= narrowed without login goes back", end == "over" and mc.system() == gs and mc.activations >= 1 and any("within 39 seconds after this change" in s for s in said), (end, mc.system(), mc.activations, said))
    mc, gs, bs, end, said = run_key_case("from-narrowed-with-login", f'from="192.0.2.0/24" {key} laptop\n', f'from="192.0.2.1" {key} laptop\n', login_after=True)
    check("from= narrowed with login stays", end == "over" and mc.system() == bs and not mc.activations, (end, mc.system(), mc.activations, said))
    # 5. Same future expiry-time stays; changed expiry-time needs a login.
    mc, gs, bs, end, said = run_key_case("same-expiry-stays", f'expiry-time="20990101Z" {key} laptop\n', f'expiry-time="20990101Z" {key} laptop\n')
    check("same future expiry-time stays", end == "over" and mc.system() == bs and not mc.activations, (end, mc.system(), mc.activations))
    mc, gs, bs, end, said = run_key_case("expiry-changed-no-login", f'expiry-time="20990101Z" {key} laptop\n', f'expiry-time="20980101Z" {key} laptop\n')
    check("changed expiry-time without login goes back", end == "over" and mc.system() == gs and mc.activations >= 1, (end, mc.system(), mc.activations))
    # 6. Machine with only unjudgeable keys: begin() must warn, not stay silent.
    mc, gs, bs, end, said = run_key_case("only-unjudgeable", f'command="echo hi" {key} forced\n', f"{KEYS['wrong']} wrong\n")
    check("begin warns when no SSH key can be judged", any("no SSH key here can be judged" in s for s in said), said)


def sshd_config_cannot_bypass_guard():
    """Dropping the guard key folder from sshd_config must not bypass level-2 login checks on a system that brings agos-guard."""
    m = Machine()
    good_sys, bad_sys, old_sys = m.folder / "good-sys", m.folder / "bad-sys", m.folder / "old-sys"
    for folder, has_guard, cfg in (
        (good_sys, True, f"AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u {g.RUN}/keys/%u\n"),
        (bad_sys, True, "AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u\nPubkeyAcceptedAlgorithms ecdsa-sha2-nistp521\n"),
        (old_sys, False, "AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u\n"),
    ):
        (folder / "etc/ssh/authorized_keys.d").mkdir(parents=True, exist_ok=True)
        (folder / "etc/ssh/sshd_config").write_text(cfg)
        (folder / "etc/ssh/authorized_keys.d/agent").write_text(f"{KEYS['old']} laptop\n")
        if has_guard:
            (folder / "sw/bin").mkdir(parents=True, exist_ok=True)
            (folder / "sw/bin/agos-guard").touch(mode=0o755)

    def probe(target, level):
        m.link(g.CURRENT, str(target))
        real_read, real_login = g.read, g.login
        g.read = lambda path: real_read(target / "etc/ssh/sshd_config") if str(path) == "/etc/ssh/sshd_config" else real_read(path)
        g.login = lambda proc, addr: level
        g.run = lambda *c, **k: subprocess.CompletedProcess(c, 0, '[{"ifname":"eth0","flags":["UP","LOWER_UP"],"addr_info":[{"family":"inet","local":"192.0.2.1","scope":"global"}]}]' if c[:2] == ("ip", "-j") and c[2] == "addr" else ("192.0.2.1" if c[:3] == ("tc", "filter", "show") else ""), "")
        g.cards = lambda: {"eth0": {"up": True, "carrier": True, "addresses": {"4": "192.0.2.1"}}}
        g.defaults = lambda: {"4": [["eth0", "192.0.2.254"]]}
        g.router = lambda *a: True
        try:
            return real_look()
        finally:
            g.read, g.login = real_read, real_login

    real_cards, real_defaults, real_router = g.cards, g.defaults, g.router
    try:
        before = probe(good_sys, 2)
        bad_now = probe(bad_sys, 1)
        old_now = probe(old_sys, 1)
    finally:
        g.cards, g.defaults, g.router = real_cards, real_defaults, real_router
    check("system with agos-guard refusing our key is a machine refusal", g.judge(before, bad_now)[1] == "machine", (bad_now.get("knows"), bad_now.get("older"), g.judge(before, bad_now)))
    check("real older release without agos-guard may accept level 1", g.judge(before, old_now)[1] == "", (old_now.get("knows"), old_now.get("older"), g.judge(before, old_now)))
    # Full model run: candidate with agos-guard refusing our key (level 1, knows=False) must roll back.
    m = Machine(current=str(good_sys), default=str(good_sys))
    orig_ways = m.ways
    m.ways = lambda can: {**orig_ways(can), "knows": m.system() != str(bad_sys), "older": False,
                          "own": 1 if m.system() == str(bad_sys) else 2,
                          "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": 1 if m.system() == str(bad_sys) else 2}}}}
    trial_of(m, str(bad_sys))
    end = m.watch(1000)
    check("bad sshd_config rolls back in model", end == "over" and m.system() == str(good_sys) and m.activations >= 1, (end, m.system(), m.activations))


def successive_applies_do_not_extend_lockout():
    """Successive applies without a proven login must not move the deadline of an ongoing loss past 90 s."""
    m = Machine(refuses=[BAD, OTHER], fault="key", keys={GOOD: [KEYS["old"]], BAD: [KEYS["wrong"]], OTHER: [KEYS["wrong"]]})
    real_named = g.named_keys
    g.named_keys = lambda system="", *_: dict.fromkeys(m.keys[system or m.system()], "laptop")
    try:
        m.enter()
        trial_of(m, BAD)
        t = m.now

        def change(to):
            m.begin(to)
            m.switch(to)

        m.events = [(t + 32, lambda: change(OTHER)), (t + 64, lambda: change(BAD)), (t + 96, lambda: change(OTHER))]
        end = m.watch(500)
    finally:
        g.named_keys = real_named
    took = (m.back_at - m.lost_at) if (m.back_at is not None and m.lost_at is not None) else 999
    check("repeated applies during key lockout still return within 90 s", end == "over" and m.system() == GOOD and took <= 90, (end, m.system(), took))


def repair_is_not_taken_back():
    """When connected cards refuse SSH and no peer can log in, private own=2 must not start a trial that undoes a repair."""
    m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["new"]]})
    orig_ways = m.ways

    def broken_outside(can):
        w = orig_ways(can)
        if m.system() == GOOD:
            w["own"] = 2
            w["cards"]["eth0"]["logins"] = {"4": 0}
        return w

    m.ways = broken_outside
    m.enter()
    SAID.clear()
    m.until = m.now + 1000
    m.begin(BAD)
    m.switch(BAD)
    check("no trial starts when connected card refuses SSH", not g.STATE.exists() and any("nobody can log in here now" in s for s in SAID), (g.STATE.exists(), SAID[-3:]))
    end = m.watch(200)
    check("repair stays live without a human login", end == "over" and m.system() == BAD and not m.activations, (end, m.system(), m.activations))
    # Without any connected card, own=2 still counts; with a working peer, works() is also True.
    no_cards = {**orig_ways(True), "cards": {}, "own": 2, "others": {}}
    no_carrier = {**orig_ways(True), "cards": {"eth0": {"up": True, "carrier": False, "addresses": {"4": "a"}, "logins": {}}}, "own": 2, "others": {}}
    with_peer = {**orig_ways(True), "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": 0}}}, "own": 2, "others": {"second": []}}
    unmeasured_card = {**orig_ways(True), "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": None}}}, "own": 2, "others": {}}
    empty_logins = {**orig_ways(True), "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {}}}, "own": 2, "others": {}}
    unmeasured_own_off = {**unmeasured_card, "own": 0}
    refused_shell = {**orig_ways(True), "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": -1}}}, "own": 2, "others": {}}
    mixed_refused_unmeasured = {**orig_ways(True), "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": 0}}, "eth1": {"up": True, "carrier": True, "addresses": {"4": "b"}, "logins": {"4": None}}}, "own": 2, "others": {}}
    check("machine without connected cards still tests itself", g.works(no_cards) and g.works(no_carrier))
    check("peer access still counts", g.works(with_peer))
    check("unmeasured connected card does not overrule own login", g.works(unmeasured_card) and g.works(empty_logins) and not g.works(unmeasured_own_off))
    check("measured refusal overrules own login even with another unmeasured card", not g.works(refused_shell) and not g.works(mixed_refused_unmeasured))
    # Full begin() flow: when all connected cards are unmeasured (None) and own == 2, begin() still starts a trial.
    m2 = Machine(refuses=[BAD])
    orig_ways2 = m2.ways
    m2.ways = lambda can: {**orig_ways2(can), "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": None}}}} if m2.system() == GOOD else orig_ways2(can)
    SAID.clear()
    m2.until = m2.now + 1000
    m2.begin(BAD)
    check("unmeasured card still starts a trial with own=2", g.STATE.exists() and any("no login through eth0 can be tested" in s for s in SAID), (g.STATE.exists(), SAID[-3:]))


def watcher_restarts_on_sigterm_and_pings_watchdog():
    """Both watcher units must restart on SIGTERM and enable a watchdog; watch() must ping WATCHDOG=1 during slow looks, naps, and long activations."""
    m = Machine()
    m.until = m.now + 100
    m.ran.clear()
    g.start_watcher()
    cmd = next((c for c in m.ran if c and c[0] == "systemd-run"), ())
    check("systemd-run restarts on SIGTERM", any(a.startswith("--property=RestartForceExitStatus=") and "SIGTERM" in a for a in cmd), cmd)
    check("systemd-run sets WatchdogSec", any(a.startswith("--property=WatchdogSec=") for a in cmd), cmd)
    unit_nix = (Path(__file__).parents[2] / "nix/machine.nix").read_text()
    block = unit_nix.split("systemd.services.agos-guard = {", 1)[1].split("networking.dhcpcd.denyInterfaces", 1)[0]
    check("machine.nix restarts on SIGTERM", "RestartForceExitStatus" in block and "SIGTERM" in block, block)
    check("machine.nix sets WatchdogSec", "WatchdogSec" in block, block)
    # Real AF_UNIX SOCK_DGRAM notify socket: verify READY=1 and periodic WATCHDOG=1 pings without missing a slow healthy look or long subprocess.
    sock_path = m.folder / "notify.sock"
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as srv:
        srv.bind(str(sock_path))
        srv.setblocking(False)
        os.environ["NOTIFY_SOCKET"] = str(sock_path)
        os.environ["WATCHDOG_USEC"] = "18000000"  # 18 s -> ping every ~6 s
        os.environ["WATCHDOG_PID"] = str(os.getpid())
        m.slow = True
        trial_of(m, BAD)
        m.watch(30)
        got = []
        while True:
            try:
                got.append(srv.recv(64).decode())
            except BlockingIOError:
                break
        check("ready sent READY=1 and cleared env", "READY=1" in got and "NOTIFY_SOCKET" not in os.environ and "WATCHDOG_USEC" not in os.environ, got)
        check("watch sent WATCHDOG=1 pings during slow looks", got.count("WATCHDOG=1") >= 2, got)
        # Also verify real_run() pings during a long-running subprocess (e.g. slow agos-activate --back).
        os.environ["NOTIFY_SOCKET"] = str(sock_path)
        os.environ["WATCHDOG_USEC"] = "300000"  # 0.3 s -> ping every 0.1 s
        os.environ["WATCHDOG_PID"] = str(os.getpid())
        g.uptime = time.monotonic
        g.ready()
        got.clear()
        while True:
            try:
                srv.recv(64)
            except BlockingIOError:
                break
        done = real_run(sys.executable, "-c", "import time; time.sleep(0.35)", seconds=5)
        while True:
            try:
                got.append(srv.recv(64).decode())
            except BlockingIOError:
                break
        check("long subprocess keeps watchdog alive", done.returncode == 0 and got.count("WATCHDOG=1") >= 2, (done.returncode, got))
        # Reset watchdog state for any later code in this process.
        g.ready()


def status_shows_all_changes_and_unfinished_rollback():
    """Status must name every change in the trial and report an unfinished rollback instead of 'nothing is on trial'."""
    def capture():
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            g.status()
        return buf.getvalue()

    m = Machine(refuses=[BAD, OTHER], hangs=10)
    trial_of(m, BAD)
    m.begin(OTHER)
    m.switch(OTHER)
    out = capture()
    check("status names all changes in the trial", BAD in out and OTHER in out and GOOD in out and "nothing is on trial" not in out, out)
    # Trigger rollback that cannot finish (hangs=10 keeps OTHER live while want == GOOD).
    m.watch(45)
    trial = g.load()
    check("rollback started and is not finished", trial is not None and trial["want"] == GOOD and m.system() == OTHER, (trial, m.system()))
    out = capture()
    check("status reports unfinished rollback", "nothing is on trial" not in out and GOOD in out and "not finished" in out and BAD in out and OTHER in out, out)
    g.end()
    out = capture()
    check("status after end says nothing is on trial and keeps reason", "nothing is on trial" in out and "The last time:" in out, out)


def sticky_repair_and_restart_budget():
    """Proposal A: durable restarted note via fsync(file)+fsync(dir), firewall-first <=10 s repair reusing its own look,
    no second restore right after go(), bounded sync/reboot, and ours=False unchanged."""
    # 1. Verify write() fsyncs the temp file before rename and the parent directory after rename.
    m = Machine()
    synced = []
    real_fsync = os.fsync

    def record_fsync(fd):
        target = os.readlink(f"/proc/self/fd/{fd}")
        synced.append((target, g.STATE.exists(), g.read(g.STATE)))

    g.os.fsync = record_fsync
    try:
        real_write(g.STATE, json.dumps({"restarted": "boot-1"}))
    finally:
        g.os.fsync = real_fsync
    check("write() fsyncs temp file before rename and dir after rename",
          len(synced) == 2 and synced[0][0].endswith("trial.json.new") and not synced[0][1]
          and synced[1][0] == str(g.STATE.parent) and "boot-1" in synced[1][2], synced)

    # 2. Slow sticky machine refusal (ours=True): firewall runs in repair, no second restore right after go,
    # repair <= 10 s, repair's look is reused before restart, sync<=2 s, reboot<=5 s.
    for slow in (True, False):
        m = Machine(refuses=[BAD], ours=True, sticky=True, slow=False)
        m.until = m.now + 1000
        trial_of(m, BAD)
        m.slow = slow
        commands, repair_span, looks_at_repair, looks_at_restart = [], [], [], []
        real_run_m, real_repair, real_restart = m.run, g.repair, g.restart

        def spy_run(*cmd, seconds=6, **more):
            commands.append((m.now, cmd, seconds))
            return real_run_m(*cmd, seconds=seconds, **more)

        def spy_repair(*a):
            start = m.now
            b_looks = m.looks
            res = real_repair(*a)
            repair_span.append((start, m.now, m.now - start))
            looks_at_repair.append((b_looks, m.looks))
            return res

        def spy_restart(trial):
            looks_at_restart.append(m.looks)
            return real_restart(trial)

        g.run, g.repair, g.restart = spy_run, spy_repair, spy_restart
        try:
            end = m.watch(1000)
        finally:
            g.repair, g.restart = real_repair, real_restart
        took = m.back_at - m.lost_at
        check(f"{slow=}: sticky machine recovers with one restart", end == "over" and m.system() == GOOD and m.restarts == 1, (slow, end, m.system(), m.restarts))
        check(f"{slow=}: repair ran at most 10 s", len(repair_span) == 1 and repair_span[0][2] <= 10.1, (slow, repair_span))
        r_start, r_end, _ = repair_span[0]
        during_repair = [cmd for at, cmd, _ in commands if r_start <= at < r_end]
        check(f"{slow=}: firewall got its turn first in repair", any(cmd[:3] == ("systemctl", "restart", "firewall.service") for cmd in during_repair), (slow, during_repair))
        check(f"{slow=}: no second restore() right after go()", not any(cmd[0] == "ip" or cmd[:2] == ("systemctl", "show") for cmd in during_repair), (slow, during_repair))
        if slow:
            check("slow=True: repair look reused (no extra look before restart)", looks_at_restart == [looks_at_repair[0][1]], (looks_at_repair, looks_at_restart))
        sync_sec = next((sec for _, cmd, sec in commands if cmd[:2] == ("sync", "-f")), None)
        reboot_sec = next((sec for _, cmd, sec in commands if cmd[:2] == ("systemctl", "reboot")), None)
        check(f"{slow=}: sync<=2 s and reboot<=5 s", sync_sec is not None and sync_sec <= 2 and reboot_sec is not None and reboot_sec <= 5, (slow, sync_sec, reboot_sec))
        print(f"     sticky ours=True {slow=}: back in {took:.1f} s (repair {repair_span[0][2]:.1f} s)")
        check(f"{slow=}: sticky recovery within budget", took <= (115 if slow else 85), (slow, took))

    # 3. When repair() itself fixes SSH (e.g. firewall rule removed), its own look ends the trial with no extra look.
    m = Machine(refuses=[BAD], ours=True, sticky=True, slow=False)
    trial_of(m, BAD)
    real_fw = g.restore_firewall
    looks_after_repair = []

    def fix_on_fw(before, jumps=False):
        if not jumps:
            m.stuck = False
        return real_fw(before, jumps=jumps)

    real_repair = g.repair

    def track_repair(*a):
        res = real_repair(*a)
        looks_after_repair.append(m.looks)
        return res

    g.restore_firewall, g.repair = fix_on_fw, track_repair
    try:
        end = m.watch(1000)
    finally:
        g.restore_firewall, g.repair = real_fw, real_repair
    check("repair that fixes SSH ends trial using repair's own look", end == "over" and m.system() == GOOD and not m.restarts and looks_after_repair == [m.looks], (end, m.restarts, looks_after_repair, m.looks))

    # 4. ours=False sticky stays unchanged (waits TRIAL=300 s before restarting).
    m = Machine(refuses=[BAD], ours=False, sticky=True, slow=False)
    trial_of(m, BAD)
    end = m.watch(1000)
    took = m.back_at - m.lost_at
    print(f"     sticky ours=False slow=False: back in {took:.1f} s")
    check("ours=False sticky still waits TRIAL before restarting", end == "over" and m.system() == GOOD and m.restarts == 1 and took >= g.TRIAL, (end, m.restarts, took))


def first_upgrade_from_older_release():
    """Level 1 before is not proof by itself; a candidate with agos-guard must reach level 2; normal v0.2.0 upgrade with real logins gets a trial and stays when healthy."""
    # 1. Upgrade from v0.2.0 (older=True, knows=False, level 1, real login in journal) to a broken candidate (older=False, level 1): must roll back.
    m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["old"]]})
    orig = m.ways
    m.ways = lambda can: {**orig(can), "older": m.system() == GOOD, "knows": False, "own": 1,
                          "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": 1}}}}
    m.enter("old")
    trial_of(m, BAD)
    check("v0.2.0 with real login starts a trial", g.STATE.exists())
    end = m.watch(1000)
    check("broken candidate scoring level 1 rolls back to v0.2.0", end == "over" and m.system() == GOOD and m.activations >= 1, (end, m.system(), m.activations))

    # 2. Opposite fault: normal first upgrade from v0.2.0 (level 1 + real login) to a healthy release with agos-guard (level 2): gets a trial and stays.
    m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["old"]]})
    orig = m.ways
    m.ways = lambda can: {**orig(can), "older": m.system() == GOOD, "knows": m.system() != GOOD,
                          "own": 1 if m.system() == GOOD else 2,
                          "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": 1 if m.system() == GOOD else 2}}}}
    m.enter("old")
    trial_of(m, BAD)
    check("normal v0.2.0 upgrade starts a trial", g.STATE.exists())
    end = m.watch(1000)
    check("healthy upgrade from v0.2.0 stays", end == "over" and m.system() == BAD and not m.activations, (end, m.system(), m.activations))

    # 3. Already broken machine refusing every key (level 1, no real login of a key that is there): no trial, repair replacing keys stays.
    for older in (True, False):
        m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["new"]]})
        orig = m.ways
        m.ways = lambda can, orig=orig, m=m, older=older: {**orig(can), "older": older and m.system() == GOOD, "knows": not older,
                              "own": 1 if m.system() == GOOD else 2,
                              "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": 1 if m.system() == GOOD else 2}}}}
        if not older:
            # Even with an older journal login, a system that already has agos-guard refusing our key (level 1) is broken now.
            m.enter("old")
        SAID.clear()
        m.until = m.now + 1000
        m.begin(BAD)
        m.switch(BAD)
        check(f"level-1 refusal without proof starts no trial ({older=})", not g.STATE.exists() and any("nothing proves" in s for s in SAID), (older, g.STATE.exists(), SAID[-3:]))
        end = m.watch(200)
        check(f"repair replacing keys is not rolled back ({older=})", end == "over" and m.system() == BAD and not m.activations, (older, end, m.system(), m.activations))


def sshd_policy_filters_owner_keys():
    """Owner keys count only when sshd -T accepts their algorithm and user/group/method policy for the client address."""
    sshd = shutil.which("sshd") or ("/usr/sbin/sshd" if os.access("/usr/sbin/sshd", os.X_OK) else None)
    check("sshd binary available for policy test", bool(sshd), sshd)
    if not sshd:
        return
    case_dir = Path(tempfile.mkdtemp(dir=root))
    host_key = case_dir / "host_ed25519"
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(host_key)], check=True)
    ecdsa_key = "ecdsa-sha2-nistp256 " + base64.b64encode(b"ecdsa-owner").decode()
    rsa_key_file = case_dir / "rsa_owner"
    subprocess.run(["ssh-keygen", "-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", str(rsa_key_file)], check=True)
    rsa_key = " ".join(Path(f"{rsa_key_file}.pub").read_text().split()[:2])
    ed_key = KEYS["old"]

    def make_sys(name, cfg_extra, auth_text):
        folder = case_dir / name
        (folder / "etc/ssh/authorized_keys.d").mkdir(parents=True, exist_ok=True)
        auth_line = "" if "AuthorizedKeysFile" in cfg_extra else "AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u\n"
        (folder / "etc/ssh/sshd_config").write_text(f"HostKey {host_key}\n{auth_line}{cfg_extra}\n")
        (folder / "etc/ssh/authorized_keys.d/agent").write_text(auth_text)
        return str(folder)

    # Use real_run so sshd -T actually executes.
    Machine()
    g.run = real_run
    # 1. PubkeyAcceptedAlgorithms ssh-ed25519 excludes ECDSA owner key.
    s_ecdsa_ok = make_sys("ecdsa-ok", "", f"{ecdsa_key} laptop\n")
    s_ecdsa_bad = make_sys("ecdsa-bad", "PubkeyAcceptedAlgorithms ssh-ed25519", f"{ecdsa_key} laptop\n")
    check("default sshd accepts ECDSA owner key", ecdsa_key in g.named_keys(s_ecdsa_ok), g.named_keys(s_ecdsa_ok))
    check("PubkeyAcceptedAlgorithms ssh-ed25519 excludes ECDSA owner key", ecdsa_key not in g.named_keys(s_ecdsa_bad), g.named_keys(s_ecdsa_bad))
    # 2. Opposite fault: RSA key signs with rsa-sha2-256/512 and stays accepted under default OpenSSH, excluded when only ed25519 is allowed.
    s_rsa_ok = make_sys("rsa-ok", "", f"{rsa_key} rsa\n")
    s_rsa_bad = make_sys("rsa-bad", "PubkeyAcceptedAlgorithms ssh-ed25519", f"{rsa_key} rsa\n")
    check("default sshd accepts ssh-rsa via rsa-sha2-*", rsa_key in g.named_keys(s_rsa_ok), g.named_keys(s_rsa_ok))
    check("PubkeyAcceptedAlgorithms ssh-ed25519 excludes ssh-rsa", rsa_key not in g.named_keys(s_rsa_bad), g.named_keys(s_rsa_bad))
    # 3. PubkeyAuthentication no, AuthenticationMethods publickey,password, AllowUsers/DenyUsers, AuthorizedKeysFile none.
    for label, extra, addr, want in (
        ("PubkeyAuthentication no", "PubkeyAuthentication no", "192.0.2.9", False),
        ("AuthenticationMethods publickey,password", "AuthenticationMethods publickey,password", "192.0.2.9", False),
        ("AuthenticationMethods publickey", "AuthenticationMethods publickey", "192.0.2.9", True),
        ("DenyUsers agent", "DenyUsers agent", "192.0.2.9", False),
        ("AllowUsers root", "AllowUsers root", "192.0.2.9", False),
        ("AllowUsers agent@192.0.2.0/24 match", "AllowUsers agent@192.0.2.0/24", "192.0.2.9", True),
        ("AllowUsers agent@192.0.2.0/24 miss", "AllowUsers agent@192.0.2.0/24", "198.51.100.9", False),
        ("AuthorizedKeysFile none", "AuthorizedKeysFile none", "192.0.2.9", False),
        ("Match Address denies pubkey", "Match Address 192.0.2.9\n  PubkeyAuthentication no", "192.0.2.9", False),
        ("Match Address allows other addr", "Match Address 192.0.2.9\n  PubkeyAuthentication no", "198.51.100.9", True),
    ):
        s = make_sys("pol-" + "".join(c if c.isalnum() else "-" for c in label), extra, f"{ed_key} laptop\n")
        got = ed_key in g.named_keys(s, addr)
        check(f"sshd -T {label}", got is want, (label, got))
    real_groups = g.agent_groups
    g.agent_groups = lambda: {"users", "wheel"}
    try:
        for label, extra, want in (
            ("DenyGroups wheel", "DenyGroups wheel", False),
            ("AllowGroups wheel", "AllowGroups wheel", True),
            ("AllowGroups admins", "AllowGroups admins", False),
        ):
            s = make_sys("grp-" + "".join(c if c.isalnum() else "-" for c in label), extra, f"{ed_key} laptop\n")
            check(f"sshd -T {label}", (ed_key in g.named_keys(s, "192.0.2.9")) is want, label)
    finally:
        g.agent_groups = real_groups
    # 4. Fallback when sshd -T fails: logs warning and falls back to reading file (no silent pass).
    s_broken = case_dir / "broken-sshd"
    (s_broken / "etc/ssh/authorized_keys.d").mkdir(parents=True, exist_ok=True)
    (s_broken / "etc/ssh/sshd_config").write_text("AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u\nNoSuchOption yes\n")
    (s_broken / "etc/ssh/authorized_keys.d/agent").write_text(f"{ed_key} laptop\n")
    SAID.clear()
    got = g.named_keys(str(s_broken))
    check("sshd -T failure warns and falls back", ed_key in got and any("sshd -T" in s for s in SAID), (got, SAID[-3:]))
    # 5. Full model sequence (Finding 2 repro): guard's Ed25519 probe gets level 2, but candidate rejects owner's ECDSA key -> must roll back!
    m = Machine(current=s_ecdsa_ok, default=s_ecdsa_ok)
    m.run = lambda *c, **k: real_run(*c, **k) if c and os.path.basename(c[0]) == "sshd" else Machine.run(m, *c, **k)
    g.run = m.run
    m.keys = {s_ecdsa_ok: sorted(g.named_keys(s_ecdsa_ok)), s_ecdsa_bad: sorted(g.named_keys(s_ecdsa_bad))}
    m.logins_.append((m.time(), g.fingerprint(ecdsa_key), "192.0.2.9"))
    trial_of(m, s_ecdsa_bad)
    end = m.watch(1000)
    check("candidate refusing owner ECDSA key rolls back even when guard probe passes", end == "over" and m.system() == s_ecdsa_ok and m.activations >= 1, (end, m.system(), m.activations))
    # 6. Opposite fault in model: RSA owner key under default config stays live.
    m = Machine(current=s_rsa_ok, default=s_rsa_ok)
    m.run = lambda *c, **k: real_run(*c, **k) if c and os.path.basename(c[0]) == "sshd" else Machine.run(m, *c, **k)
    g.run = m.run
    s_rsa_ok2 = make_sys("rsa-ok2", "", f"{rsa_key} rsa\n")
    m.keys = {s_rsa_ok: sorted(g.named_keys(s_rsa_ok)), s_rsa_ok2: sorted(g.named_keys(s_rsa_ok2))}
    m.logins_.append((m.time(), g.fingerprint(rsa_key), "192.0.2.9"))
    trial_of(m, s_rsa_ok2)
    end = m.watch(1000)
    check("healthy RSA owner key stays live", end == "over" and m.system() == s_rsa_ok2 and not m.activations, (end, m.system(), m.activations))


def restricted_logins_do_not_defer_rollback():
    """Repeated logins with a restricted (non-interactive) key or unnamed login must not advance seen and defer rollback."""
    # 1. Exact review repro: restricted key ("wrong", excluded from BAD's interactive keys) logs in every 20 s.
    m = Machine(refuses=[BAD], fault="key", keys={GOOD: [KEYS["old"]], BAD: [KEYS["new"]]})
    m.enter("old")
    trial_of(m, BAD)
    m.events = [(m.now + i, lambda m=m: m.enter("wrong")) for i in range(10, 410, 20)]
    end = m.watch(350)
    check("restricted key logins do not postpone rollback", end == "over" and m.system() == GOOD and m.activations >= 1, (end, m.system(), m.activations))

    # 2. Unnamed key login (e.g. password / no fingerprint) also must not postpone rollback.
    m = Machine(refuses=[BAD], fault="key", keys={GOOD: [KEYS["old"]], BAD: [KEYS["new"]]})
    m.enter("old")
    trial_of(m, BAD)
    m.events = [(m.now + i, lambda m=m: m.logins_.append((m.time(), "", "192.0.2.9"))) for i in range(10, 410, 20)]
    end = m.watch(350)
    check("unnamed logins do not postpone rollback", end == "over" and m.system() == GOOD and m.activations >= 1, (end, m.system(), m.activations))

    # 3. Opposite fault: a real login with the new interactive key keeps the good change live.
    m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["new"]]})
    m.enter("old")
    trial_of(m, BAD)
    m.events = [(m.now + 15, lambda m=m: m.enter("new"))]
    end = m.watch(500)
    check("interactive key login keeps good change", end == "over" and m.system() == BAD and not m.activations, (end, m.system(), m.activations))


def shared_lock_holder_and_unlocked_fallback():
    """Shared (LOCK_SH) holders must be found and ended like exclusive ones, and take_switch_lock() must never return an unlocked fd."""
    # 1. Real child holding LOCK_SH and stopped with SIGSTOP.
    m = Machine(refuses=[BAD])
    m.until = m.now + 1000
    holder = subprocess.Popen(
        [sys.executable, "-c", "import fcntl,sys,time; f=open(sys.argv[1],'r+'); fcntl.flock(f, fcntl.LOCK_SH); print(1, flush=True); time.sleep(60)", g.SWITCH_LOCK.as_posix()],
        stdout=subprocess.PIPE,
    )
    holder.stdout.readline()
    os.kill(holder.pid, g.signal.SIGSTOP)
    try:
        trial_of(m, BAD)
        trial = g.load()
        check("shared lock holder is found by holders()", g.holders() == {holder.pid: holder.pid}, g.holders())
        g.holders, real_h = lambda: {holder.pid: holder.pid} if holder.poll() is None else {}, g.holders
        slept = m.sleep
        m.sleep = lambda seconds: (real_sleep(0.01), slept(seconds))
        try:
            file = g.take_switch_lock(trial, m.now + 3)
        finally:
            g.holders, m.sleep = real_h, slept
        with contextlib.suppress(subprocess.TimeoutExpired):
            holder.wait(0.5)
        check("stopped shared lock holder was killed", holder.poll() is not None, holder.poll())
        check("take_switch_lock returned a real file", bool(file) and hasattr(file, "fileno"), file)
        if file and hasattr(file, "fileno"):
            fdinfo = Path(f"/proc/{os.getpid()}/fdinfo/{file.fileno()}").read_text()
            check("returned fd really holds exclusive FLOCK WRITE", "FLOCK" in fdinfo and "WRITE" in fdinfo, fdinfo)
            file.close()
    finally:
        with contextlib.suppress(ProcessLookupError):
            os.kill(holder.pid, g.signal.SIGKILL)
        holder.wait()

    # 2. Unkillable holder (simulated by g.holders = dict while a real fd holds LOCK_SH):
    # take_switch_lock must NOT return an unlocked fd, and go() must pass --unlocked without AGOS_LOCKED.
    m = Machine(refuses=[BAD])
    m.until = m.now + 1000
    trial_of(m, BAD)
    trial = g.load()
    with open(g.SWITCH_LOCK, "r+") as held_fd:
        g.fcntl.flock(held_fd, g.fcntl.LOCK_SH)
        real_h = g.holders
        g.holders = dict
        try:
            res = g.take_switch_lock(trial, m.now + 1)
        finally:
            g.holders = real_h
        check("unkillable lock does not return an unlocked file object", res is False, repr(res))
        seen = []
        m.run = lambda *c, **k: (seen.append((c, k.get("env", {}), k.get("pass_fds"))), Machine.run(m, *c, **k))[1]
        g.run = m.run
        g.go("back", trial, res, "no login", 0, True)
        act = next((item for item in seen if item[0] and item[0][0].endswith("agos-activate")), None)
        check("go() uses --back <want> --unlocked without AGOS_LOCKED when lock unavailable",
              act is not None and act[0][1:] == ("--back", GOOD, "--unlocked") and "AGOS_LOCKED" not in act[1] and not act[2],
              (act[0], "AGOS_LOCKED" in act[1], act[2]) if act else None)


def confirmed_key_survives_reboot():
    """A key confirmed by a real login during the trial must survive a reboot; an unconfirmed key must still roll back."""
    # 1. Exact review repro: replace only key, log in with new key, reboot before 5-min trial ends -> must stay on BAD.
    m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["new"]]})
    real_named = g.named_keys
    g.named_keys = lambda system="", *_: dict.fromkeys(m.keys[system or m.system()], "owner")
    try:
        m.enter("old")
        trial_of(m, BAD)
        m.events = [(m.now + 10, lambda m=m: m.enter("new"))]
        m.watch(45)
        m.start_again()
        end = m.watch(500)
        check("confirmed key rotation survives reboot", end == "over" and m.system() == BAD and not m.activations, (end, m.system(), m.activations))

        # 2. Opposite fault: unconfirmed key rotation rebooted before 45 s -> must still roll back to GOOD.
        m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["wrong"]]})
        m.enter("old")
        trial_of(m, BAD)
        m.watch(20)
        m.start_again()
        end = m.watch(500)
        check("unconfirmed key rotation still rolls back after reboot", end == "over" and m.system() == GOOD and m.activations >= 1, (end, m.system(), m.activations))

        # 3. Confirmed key on BAD, then second change OTHER with DIFFERENT keys, then reboot -> must still roll back without login on OTHER.
        m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["new"]], OTHER: [KEYS["wrong"]]})
        m.enter("old")
        trial_of(m, BAD)
        m.events = [(m.now + 10, lambda m=m: m.enter("new"))]
        m.watch(45)
        m.until = m.now + 2000
        m.begin(OTHER)
        m.switch(OTHER)
        m.watch(20)
        m.start_again()
        end = m.watch(500)
        check("second change with different keys clears confirmed key", end == "over" and m.system() == GOOD and m.activations >= 1, (end, m.system(), m.activations))
    finally:
        g.named_keys = real_named


def sshd_rsa_size_strict_modes_and_revoked():
    """named_keys() drops RSA keys below RequiredRSASize and files rejected by StrictModes; live.py refuses RevokedKeys."""
    sshd = shutil.which("sshd") or ("/usr/sbin/sshd" if os.access("/usr/sbin/sshd", os.X_OK) else None)
    check("sshd binary available", bool(sshd), sshd)
    if not sshd:
        return
    case_dir = Path(tempfile.mkdtemp(dir=root))
    host_key = case_dir / "host_ed25519"
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(host_key)], check=True)
    rsa2048_f, rsa3072_f = case_dir / "rsa2048", case_dir / "rsa3072"
    subprocess.run(["ssh-keygen", "-q", "-t", "rsa", "-b", "2048", "-N", "", "-f", str(rsa2048_f)], check=True)
    subprocess.run(["ssh-keygen", "-q", "-t", "rsa", "-b", "3072", "-N", "", "-f", str(rsa3072_f)], check=True)
    rsa2048 = " ".join(Path(f"{rsa2048_f}.pub").read_text().split()[:2])
    rsa3072 = " ".join(Path(f"{rsa3072_f}.pub").read_text().split()[:2])

    def make_sys(name, cfg_extra, auth_text, mode=0o644):
        folder = case_dir / name
        (folder / "etc/ssh/authorized_keys.d").mkdir(parents=True, exist_ok=True)
        (folder / "etc/ssh/sshd_config").write_text(
            f"HostKey {host_key}\nAuthorizedKeysFile /etc/ssh/authorized_keys.d/%u\n{cfg_extra}\n"
        )
        keyfile = folder / "etc/ssh/authorized_keys.d/agent"
        keyfile.write_text(auth_text)
        os.chmod(keyfile, mode)
        return str(folder)

    Machine()
    g.run = real_run
    # 1. RequiredRSASize 3072 drops 2048-bit RSA key and keeps 3072-bit RSA key.
    s_ok = make_sys("rsa-default", "", f"{rsa2048} old2048\n")
    s_high = make_sys("rsa-3072", "RequiredRSASize 3072", f"{rsa2048} old2048\n{rsa3072} ok3072\n")
    s_only_small = make_sys("rsa-only-2048", "RequiredRSASize 3072", f"{rsa2048} old2048\n")
    check("default RequiredRSASize accepts 2048-bit RSA", rsa2048 in g.named_keys(s_ok), g.named_keys(s_ok))
    got_high = g.named_keys(s_high)
    check("RequiredRSASize 3072 rejects 2048 and keeps 3072", rsa2048 not in got_high and rsa3072 in got_high, got_high)
    # Full model rollback when RequiredRSASize 3072 disqualifies the only 2048-bit owner key.
    m = Machine(current=s_ok, default=s_ok)
    m.run = lambda *c, **k: real_run(*c, **k) if c and os.path.basename(c[0]) == "sshd" else Machine.run(m, *c, **k)
    g.run = m.run
    m.keys = {s_ok: sorted(g.named_keys(s_ok)), s_only_small: sorted(g.named_keys(s_only_small))}
    m.logins_.append((m.time(), g.fingerprint(rsa2048), "192.0.2.9"))
    trial_of(m, s_only_small)
    end = m.watch(1000)
    check("raising RequiredRSASize above owner RSA key rolls back", end == "over" and m.system() == s_ok and m.activations >= 1, (end, m.system(), m.activations))

    # 2. StrictModes rejects group/world-writable file or parent folder up to home, and wrong owner; StrictModes no allows writable.
    Machine()
    g.run = real_run
    fake_home = case_dir / "home_agent"
    dot_ssh = fake_home / ".ssh"
    dot_ssh.mkdir(parents=True, mode=0o700)
    os.chmod(fake_home, 0o755)
    ak = dot_ssh / "authorized_keys"
    ak.write_text(f"{KEYS['old']} homekey\n")
    os.chmod(ak, 0o600)
    s_strict = case_dir / "strict-sys"
    (s_strict / "etc/ssh").mkdir(parents=True, exist_ok=True)
    (s_strict / "etc/ssh/sshd_config").write_text(f"HostKey {host_key}\nStrictModes yes\nAuthorizedKeysFile {ak}\n")
    s_nostrict = case_dir / "nostrict-sys"
    (s_nostrict / "etc/ssh").mkdir(parents=True, exist_ok=True)
    (s_nostrict / "etc/ssh/sshd_config").write_text(f"HostKey {host_key}\nStrictModes no\nAuthorizedKeysFile {ak}\n")
    real_home = getattr(g, "AGENT_HOME", Path("/home/agent"))
    g.AGENT_HOME = fake_home
    try:
        check("StrictModes yes accepts 0600 file in 0700 .ssh", KEYS["old"] in g.named_keys(str(s_strict)), g.named_keys(str(s_strict)))
        os.chmod(ak, 0o666)
        check("StrictModes yes rejects 0666 authorized_keys", KEYS["old"] not in g.named_keys(str(s_strict)), g.named_keys(str(s_strict)))
        check("StrictModes no accepts 0666 authorized_keys", KEYS["old"] in g.named_keys(str(s_nostrict)), g.named_keys(str(s_nostrict)))
        os.chmod(ak, 0o600)
        os.chmod(dot_ssh, 0o775)
        check("StrictModes yes rejects group-writable .ssh", KEYS["old"] not in g.named_keys(str(s_strict)), g.named_keys(str(s_strict)))
        os.chmod(dot_ssh, 0o700)
        os.chmod(fake_home, 0o775)
        check("StrictModes yes rejects group-writable home", KEYS["old"] not in g.named_keys(str(s_strict)), g.named_keys(str(s_strict)))
        os.chmod(fake_home, 0o755)
        real_uids = getattr(g, "strict_uids", None)
        if real_uids is not None:
            g.strict_uids = lambda: {0}  # current non-root test user is not root/agent
            try:
                check("StrictModes yes rejects wrong owner", KEYS["old"] not in g.named_keys(str(s_strict)), g.named_keys(str(s_strict)))
            finally:
                g.strict_uids = real_uids
    finally:
        g.AGENT_HOME = real_home

    # 3. live.py sshd validator accepts clean config and refuses RevokedKeys.
    live_base = (
        f"HostKey {host_key}\nPort 22\nListenAddress 0.0.0.0:22\nListenAddress [::]:22\n"
        f"UsePAM yes\nPubkeyAuthentication yes\nAuthenticationMethods any\n"
        f"AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u /run/agos-guard/keys/%u\n"
    )
    live_ok = case_dir / "live-ok"
    (live_ok / "etc/ssh").mkdir(parents=True, exist_ok=True)
    (live_ok / "etc/ssh/sshd_config").write_text(live_base)
    res_ok = subprocess.run(
        [sys.executable, "-IS", str(Path(__file__).parents[2] / "nix/agos/live.py"), "check", "sshd", str(live_ok)],
        env={**os.environ, "SSHD": sshd, "LIVE_SECONDS": "10"}, capture_output=True, text=True,
    )
    check("live.py accepts clean sshd_config", res_ok.returncode == 0, (res_ok.returncode, res_ok.stderr))
    live_sys = case_dir / "live-revoked"
    (live_sys / "etc/ssh").mkdir(parents=True, exist_ok=True)
    revoked_file = case_dir / "revoked"
    revoked_file.write_text("")
    (live_sys / "etc/ssh/sshd_config").write_text(live_base + f"RevokedKeys {revoked_file}\n")
    res = subprocess.run(
        [sys.executable, "-IS", str(Path(__file__).parents[2] / "nix/agos/live.py"), "check", "sshd", str(live_sys)],
        env={**os.environ, "SSHD": sshd, "LIVE_SECONDS": "10"}, capture_output=True, text=True,
    )
    check("live.py refuses RevokedKeys", res.returncode != 0 and "revokedkeys" in res.stderr.lower(), (res.returncode, res.stderr))
    # Some OpenSSH builds omit revokedkeys from `sshd -T` when unset; live.py must still accept clean configs.
    sshd_omit = case_dir / "sshd-omit-revoked"
    sshd_omit.write_text(f"#!/bin/sh\nexec {shlex.quote(sshd)} \"$@\" | grep -vi '^revokedkeys none$'\n")
    os.chmod(sshd_omit, 0o755)
    res_omit = subprocess.run(
        [sys.executable, "-IS", str(Path(__file__).parents[2] / "nix/agos/live.py"), "check", "sshd", str(live_ok)],
        env={**os.environ, "SSHD": str(sshd_omit), "LIVE_SECONDS": "10"}, capture_output=True, text=True,
    )
    check("live.py accepts sshd -T output that omits revokedkeys when unset", res_omit.returncode == 0, (res_omit.returncode, res_omit.stderr))


def peer_only_silent_is_network_fault():
    """When only other machines could log in before and now none answers, judge() must report a network fault."""
    m = Machine(refuses=[BAD])
    original = m.ways

    def peer_only(can):
        w = original(can)
        w["own"] = w["cards"]["eth0"]["logins"]["4"] = 0
        w["others"] = {"b": (2 if can else None, [])}
        return w

    before, now = peer_only(True), peer_only(False)
    why, fault = g.judge(before, now)
    check("peer-only silent is network fault", fault == "network" and bool(why), (fault, why))
    # Opposite: when a local way worked before and still works, a silent peer is still fine.
    local_before = {**original(True), "others": {"b": (2, [])}}
    local_now = {**original(True), "others": {"b": (None, [])}}
    check("local way still works when peer is silent", g.judge(local_before, local_now) == (None, ""), g.judge(local_before, local_now))
    # Full model reproducer from review finding 3: must roll back via the network limit.
    m.ways = peer_only
    m.enter()
    started = m.now
    trial_of(m, BAD)
    end = m.watch(500)
    check("peer-only loss rolls back", end == "over" and m.system() == GOOD and m.lets_in() and m.activations == 1, (end, m.system(), m.lets_in(), m.activations))
    check("peer-only loss uses network limit", m.back_at is not None and m.back_at - started >= g.NETWORK, (m.back_at, started))


def umask_077_preserves_readable_runtime_paths():
    """Under umask 077, RUN and RUN/keys must be 0755 (even if pre-existing 0700) and shared files 0644."""
    Machine()
    old_umask = os.umask(0o077)
    try:
        # Fresh directories created under umask 077.
        shutil.rmtree(g.RUN)
        g.folders()
        check("fresh RUN is 0755 under umask 077", (g.RUN.stat().st_mode & 0o777) == 0o755, oct(g.RUN.stat().st_mode & 0o777))
        check("fresh RUN/keys exists and is 0755 under umask 077", (g.RUN / "keys").is_dir() and ((g.RUN / "keys").stat().st_mode & 0o777) == 0o755,
              oct((g.RUN / "keys").stat().st_mode & 0o777) if (g.RUN / "keys").exists() else "missing")
        check("HOME and LOCKS stay 0700", (g.HOME.stat().st_mode & 0o777) == 0o700 and (g.LOCKS.stat().st_mode & 0o777) == 0o700,
              (oct(g.HOME.stat().st_mode & 0o777), oct(g.LOCKS.stat().st_mode & 0o777)))
        # Pre-existing 0700 directories must be repaired to 0755.
        (g.RUN / "keys").mkdir(mode=0o700, exist_ok=True)
        os.chmod(g.RUN / "keys", 0o700)
        os.chmod(g.RUN, 0o700)
        g.folders()
        check("existing 0700 RUN repaired to 0755", (g.RUN.stat().st_mode & 0o777) == 0o755, oct(g.RUN.stat().st_mode & 0o777))
        check("existing 0700 RUN/keys repaired to 0755", ((g.RUN / "keys").stat().st_mode & 0o777) == 0o755, oct((g.RUN / "keys").stat().st_mode & 0o777))
        # Every file sshd or agent reads must be 0644 under umask 077.
        for label, path in (("keys/agent", g.RUN / "keys/agent"), ("nonce", g.NONCE), ("first", g.FIRST), ("failed-release", g.FAILED_RELEASE)):
            real_write(path, "x\n", 0o644)
            mode = path.stat().st_mode & 0o777
            check(f"{label} is 0644 under umask 077", mode == 0o644, oct(mode))
    finally:
        os.umask(old_umask)


def initial_seen_matches_key_since():
    """The initial SEEN written by begin() must not be later than key_since even when writes take a few ms."""
    m = Machine(refuses=[BAD, OTHER], fault="key", keys={GOOD: [KEYS["old"]], BAD: [KEYS["wrong"]], OTHER: [KEYS["wrong"]]})
    orig_write = m.write

    def slow_write(path, text, mode=0o600):
        m.now += 0.01
        orig_write(path, text, mode)

    m.write = g.write = slow_write
    real_named = g.named_keys
    g.named_keys = lambda system="", *_: dict.fromkeys(m.keys[system or m.system()], "laptop")
    try:
        m.enter()
        trial_of(m, BAD)
        first_trial = g.load()
        first_seen = float(g.read(g.SEEN))
        check("initial SEEN is not later than key_since", first_seen <= first_trial["key_since"], (first_seen, first_trial["key_since"]))
        m.watch(50)
        m.until = m.now + 500
        m.begin(OTHER)
        m.switch(OTHER)
        check("second begin keeps original key_since", g.load()["key_since"] == first_trial["key_since"], (g.load()["key_since"], first_trial["key_since"]))
        end = m.watch(500)
    finally:
        g.named_keys = real_named
    took = (m.back_at - m.lost_at) if (m.back_at is not None and m.lost_at is not None) else 999
    check("watcher restart + second apply still returns within 90 s", end == "over" and m.system() == GOOD and took <= 90, (end, m.system(), took))


def firewall_restores_rule_order():
    """restore_firewall() must put missing INPUT rules back at their original position, preserving order with surviving new jumps."""
    Machine()
    restrict = "-A INPUT -s 192.0.2.0/24 -p tcp --dport 8080 -j DROP"
    nixos_fw = "-A INPUT -j nixos-fw"
    udp = "-A INPUT -p udp -j ACCEPT"
    bad_drop = '-A INPUT -p tcp -m comment --comment "a b" --dport 22 -j DROP'
    ts = "-A INPUT -j ts-input"
    docker = "-A INPUT -j DOCKER-USER"
    old_jump = "-A INPUT -j old"

    def simulate(before_lines, before_chains, start_lines, start_chains, jumps=False):
        state = {"policy": "DROP", "lines": list(start_lines), "chains": list(start_chains)}
        emitted = []

        def run(*command, **more):
            if command[0] == "systemctl":
                return subprocess.CompletedProcess(command, 0, "", "")
            if command[-1] == "-S":
                if command[0] != "iptables":
                    return subprocess.CompletedProcess(command, 0, "", "")
                out = "\n".join([f"-P INPUT {state['policy']}", *(f"-N {c}" for c in state["chains"]), *state["lines"]])
                return subprocess.CompletedProcess(command, 0, out, "")
            args = list(command[3:])
            emitted.append(args)
            op = args[0]
            if op == "-D":
                match = next(i for i, line in enumerate(state["lines"]) if shlex.split(line)[1:] == args[1:])
                state["lines"].pop(match)
            elif op == "-I":
                pos = int(args[2]) - 1
                check("insert index within bounds", 0 <= pos <= len(state["lines"]), (pos, len(state["lines"]), args))
                state["lines"].insert(pos, "-A INPUT " + shlex.join(args[3:]))
            elif op == "-A":
                state["lines"].append(shlex.join(args))
            elif op == "-P":
                state["policy"] = args[2]
            else:
                check("unexpected iptables op", False, args)
            return subprocess.CompletedProcess(command, 0, "", "")

        g.run = run
        before = {"input": {"iptables": {"policy": "ACCEPT", "lines": list(before_lines), "chains": list(before_chains)},
                            "ip6tables": {"policy": None, "lines": [], "chains": []}}}
        changed = g.restore_firewall(before, jumps=jumps)
        return state, emitted, changed

    # Case 1: restriction before nixos-fw and udp after nixos-fw removed; bad rule + Tailscale + Docker jumps added.
    state, emitted, changed = simulate(
        [restrict, nixos_fw, udp], ["nixos-fw", "old"],
        [ts, bad_drop, old_jump, nixos_fw, docker], ["nixos-fw", "old", "ts-input", "DOCKER-USER"],
    )
    rel = [line for line in state["lines"] if line in (restrict, nixos_fw, udp)]
    check("restriction stays before nixos-fw and udp after", rel == [restrict, nixos_fw, udp], (state["lines"], emitted))
    check("bad rule removed and new/old jumps kept", bad_drop not in state["lines"] and ts in state["lines"] and docker in state["lines"] and old_jump in state["lines"], state["lines"])
    check("uses -I INPUT n to restore earlier rule", any(a[:2] == ["-I", "INPUT"] and a[2].isdigit() for a in emitted), emitted)
    check("policy restored", state["policy"] == "ACCEPT" and changed, (state["policy"], changed))

    # Case 2: jumps=True removes only new jumps (Tailscale, Docker) while keeping old jump and restored order.
    state2, _, changed2 = simulate(
        [restrict, nixos_fw, udp], ["nixos-fw", "old"],
        state["lines"], ["nixos-fw", "old", "ts-input", "DOCKER-USER"], jumps=True,
    )
    check("jumps=True removes Tailscale and Docker jumps only", ts not in state2["lines"] and docker not in state2["lines"] and old_jump in state2["lines"] and changed2, state2["lines"])
    check("order intact after jumps=True", [l for l in state2["lines"] if l in (restrict, nixos_fw, udp)] == [restrict, nixos_fw, udp], state2["lines"])

    # Case 3: middle rule missing with a trailing Docker jump still lands between its neighbors.
    mid = "-A INPUT -s 198.51.100.0/24 -j ACCEPT"
    state3, _, _ = simulate(
        [restrict, mid, nixos_fw], ["nixos-fw"],
        [restrict, nixos_fw, docker], ["nixos-fw", "DOCKER-USER"],
    )
    check("middle rule inserted between neighbors", state3["lines"] == [restrict, mid, nixos_fw, docker], state3["lines"])


def live_sshd_requires_guard_keys_file():
    """live.py sshd validator must require /run/agos-guard/keys/%u in AuthorizedKeysFile alongside /etc/ssh/authorized_keys.d/%u."""
    sshd = shutil.which("sshd") or ("/usr/sbin/sshd" if os.access("/usr/sbin/sshd", os.X_OK) else None)
    check("sshd binary available", bool(sshd), sshd)
    if not sshd:
        return
    case_dir = Path(tempfile.mkdtemp(dir=root))
    host_key = case_dir / "host_ed25519"
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(host_key)], check=True)
    common = (
        f"HostKey {host_key}\nPort 22\nListenAddress 0.0.0.0:22\nListenAddress [::]:22\n"
        f"UsePAM yes\nPubkeyAuthentication yes\nAuthenticationMethods any\n"
    )

    def run_check(name, auth_line):
        sys_dir = case_dir / name
        (sys_dir / "etc/ssh").mkdir(parents=True, exist_ok=True)
        (sys_dir / "etc/ssh/sshd_config").write_text(common + f"AuthorizedKeysFile {auth_line}\n")
        return subprocess.run(
            [sys.executable, "-IS", str(Path(__file__).parents[2] / "nix/agos/live.py"), "check", "sshd", str(sys_dir)],
            env={**os.environ, "SSHD": sshd, "LIVE_SECONDS": "10"}, capture_output=True, text=True,
        )

    ok_res = run_check("both", "/etc/ssh/authorized_keys.d/%u /run/agos-guard/keys/%u")
    check("accepts AuthorizedKeysFile with both paths", ok_res.returncode == 0, (ok_res.returncode, ok_res.stderr))
    no_guard = run_check("no-guard", "/etc/ssh/authorized_keys.d/%u")
    check("refuses AuthorizedKeysFile missing /run/agos-guard/keys/%u with clear message",
          no_guard.returncode != 0 and "/run/agos-guard/keys/%u" in no_guard.stderr, (no_guard.returncode, no_guard.stderr))
    no_owner = run_check("no-owner", "/run/agos-guard/keys/%u")
    check("refuses AuthorizedKeysFile missing /etc/ssh/authorized_keys.d/%u",
          no_owner.returncode != 0 and "/etc/ssh/authorized_keys.d/%u" in no_owner.stderr, (no_owner.returncode, no_owner.stderr))


def silent_peer_uses_works_without_others():
    """With own=2 and all measured cards 0, a silent sole peer must be a network fault (same rule as works() without peers)."""
    m = Machine(refuses=[BAD])
    original = m.ways

    def peer_with_own_only(can):
        w = original(can)
        w["own"] = 2
        w["cards"]["eth0"]["logins"]["4"] = 0
        w["others"] = {"b": (2 if can else None, [])}
        return w

    why, fault = g.judge(peer_with_own_only(True), peer_with_own_only(False))
    check("own=2 + card=0 + silent peer is network fault", fault == "network" and bool(why), (fault, why))
    # Opposite: local card worked before and still works -> silent peer stays fine.
    local_before = {**original(True), "others": {"b": (2, [])}}
    local_now = {**original(True), "others": {"b": (None, [])}}
    check("working local card ignores silent peer", g.judge(local_before, local_now) == (None, ""), g.judge(local_before, local_now))
    # Full model reproducer from fourth review finding 1.
    m.ways = peer_with_own_only
    m.enter()
    trial_of(m, BAD)
    end = m.watch(500)
    check("own=2 + card=0 + silent peer rolls back", end == "over" and m.system() == GOOD and m.activations == 1, (end, m.system(), m.activations))
    # Level 1 before and level 1 now with silent sole peer: must be a network fault, never a machine fault or restart.
    m1 = Machine(refuses=[BAD])
    orig1 = m1.ways

    def peer_with_level1(can):
        w = orig1(can)
        w["own"] = w["cards"]["eth0"]["logins"]["4"] = 1
        w["others"] = {"b": (2 if can else None, [])}
        return w

    why1, fault1 = g.judge(peer_with_level1(True), peer_with_level1(False))
    check("own=1 + card=1 + silent peer is network fault, not machine", fault1 == "network" and bool(why1), (fault1, why1))
    m1.ways = peer_with_level1
    m1.enter()
    started1 = m1.now
    trial_of(m1, BAD)
    end1 = m1.watch(500)
    check("own=1 + card=1 + silent peer uses network limit without restart",
          end1 == "over" and m1.system() == GOOD and m1.restarts == 0 and m1.back_at is not None and m1.back_at - started1 >= g.NETWORK,
          (end1, m1.system(), m1.restarts, m1.back_at and m1.back_at - started1))


def agent_unreadable_key_file_does_not_count():
    """Key files or parent folders that agent cannot read/traverse must not count, regardless of StrictModes."""
    sshd = shutil.which("sshd") or ("/usr/sbin/sshd" if os.access("/usr/sbin/sshd", os.X_OK) else None)
    check("sshd binary available", bool(sshd), sshd)
    if not sshd:
        return
    os.chmod(root, 0o755)
    case_dir = Path(tempfile.mkdtemp(dir=root))
    os.chmod(case_dir, 0o755)
    host_key = case_dir / "host_ed25519"
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(host_key)], check=True)
    other_uid, other_gid = os.geteuid() + 1, os.getegid() + 1

    def make_sys(name, strict, dir_mode, file_mode):
        folder = case_dir / name
        team = folder / "etc/ssh/team"
        team.mkdir(parents=True, exist_ok=True)
        for d in (folder, folder / "etc", folder / "etc/ssh"):
            os.chmod(d, 0o755)
        os.chmod(team, dir_mode)
        (folder / "etc/ssh/sshd_config").write_text(
            f"HostKey {host_key}\nStrictModes {'yes' if strict else 'no'}\n"
            f"AuthorizedKeysFile /etc/ssh/team/%u\n"
        )
        kf = team / "agent"
        kf.write_text(f"{KEYS['old']} teamkey\n")
        os.chmod(kf, file_mode)
        return str(folder)

    Machine()
    g.run = real_run
    # File is owned by current test user (acting as root); agent has a different UID.
    g.strict_uids = lambda: {0, os.geteuid(), other_uid}
    g.agent_ids = lambda: (other_uid, {other_gid})

    s_0644 = make_sys("ok-0644", True, 0o755, 0o644)
    s_0600_strict = make_sys("bad-0600-strict", True, 0o755, 0o600)
    s_0600_nostrict = make_sys("bad-0600-nostrict", False, 0o755, 0o600)
    s_0640 = make_sys("grp-0640", True, 0o755, 0o640)
    s_dir0700 = make_sys("bad-dir-0700", False, 0o700, 0o644)
    s_dir0711 = make_sys("ok-dir-0711", True, 0o711, 0o644)

    check("0644 root-owned key in 0755 dir counts", KEYS["old"] in g.named_keys(s_0644), g.named_keys(s_0644))
    check("0600 root-owned key rejected (StrictModes yes)", KEYS["old"] not in g.named_keys(s_0600_strict), g.named_keys(s_0600_strict))
    check("0600 root-owned key rejected (StrictModes no)", KEYS["old"] not in g.named_keys(s_0600_nostrict), g.named_keys(s_0600_nostrict))
    check("0640 root-owned key rejected when agent not in file group", KEYS["old"] not in g.named_keys(s_0640), g.named_keys(s_0640))
    g.agent_ids = lambda: (other_uid, {os.getegid()})
    check("0640 root-owned key accepted when agent is in file group", KEYS["old"] in g.named_keys(s_0640), g.named_keys(s_0640))
    g.agent_ids = lambda: (other_uid, {other_gid})
    check("0644 key inside 0700 root-owned dir rejected (StrictModes no)", KEYS["old"] not in g.named_keys(s_dir0700), g.named_keys(s_dir0700))
    check("0644 key inside 0711 root-owned dir accepted (+x traversal)", KEYS["old"] in g.named_keys(s_dir0711), g.named_keys(s_dir0711))

    # Non-/etc live path: unreadable intermediate parent dir above it (up to /) must reject it.
    ext_parent = case_dir / "ext_parent"
    ext_sub = ext_parent / "sub"
    ext_sub.mkdir(parents=True)
    os.chmod(ext_parent, 0o700)
    os.chmod(ext_sub, 0o755)
    ext_file = ext_sub / "agent"
    ext_file.write_text(f"{KEYS['old']} extkey\n")
    os.chmod(ext_file, 0o644)
    s_ext = case_dir / "ext-sys"
    (s_ext / "etc/ssh").mkdir(parents=True)
    (s_ext / "etc/ssh/sshd_config").write_text(f"HostKey {host_key}\nStrictModes no\nAuthorizedKeysFile {ext_file}\n")
    check("non-/etc key under 0700 ancestor dir rejected", KEYS["old"] not in g.named_keys(str(s_ext)), g.named_keys(str(s_ext)))
    os.chmod(ext_parent, 0o755)
    check("non-/etc key under 0755 ancestor dir accepted", KEYS["old"] in g.named_keys(str(s_ext)), g.named_keys(str(s_ext)))

    # Full model rollback: changing /etc/ssh/team/agent from 0644 to 0600 rolls back.
    m = Machine(current=s_0644, default=s_0644)
    m.run = lambda *c, **k: real_run(*c, **k) if c and os.path.basename(c[0]) == "sshd" else Machine.run(m, *c, **k)
    g.run = m.run
    g.strict_uids = lambda: {0, os.geteuid(), other_uid}
    g.agent_ids = lambda: (other_uid, {other_gid})
    m.keys = {s_0644: sorted(g.named_keys(s_0644)), s_0600_strict: sorted(g.named_keys(s_0600_strict))}
    m.logins_.append((m.time(), g.fingerprint(KEYS["old"]), "192.0.2.9"))
    trial_of(m, s_0600_strict)
    end = m.watch(1000)
    check("tightening root-owned key file to 0600 rolls back", end == "over" and m.system() == s_0644 and m.activations >= 1, (end, m.system(), m.activations))


def timely_key_login_never_rolls_back():
    """A login with the new key inside the promised window (39 s after switch, 52 s from start when switch > 13 s) must never be undone."""
    promise = g.KEY - g.STEP
    check("promised key window is 39 s", promise == 39, promise)
    for done, slow in itertools.product((1, 5, 13, 20), (False, True)):
        m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["new"]]})
        m.until = m.now + 1000
        m.enter()
        SAID.clear()
        m.begin(BAD)
        check("begin promises exact window", any(f"within {promise} seconds after this change" in s for s in SAID), SAID)
        start = g.load()["since"]
        lock = open(g.SWITCH_LOCK, "r+")
        g.fcntl.flock(lock, g.fcntl.LOCK_EX)
        m.live(f"{GOOD}\n{BAD}")
        login_at = start + min(done, g.BEGINS) + promise
        m.events += [
            (start + min(1, done), lambda m=m: m.link(g.CURRENT, BAD)),
            (start + done, lambda m=m, lock=lock: (m.switch(BAD), lock.close())),
            (login_at, lambda m=m: m.enter("new")),
        ]
        m.slow = slow
        end = m.watch(500)
        check(f"login at promised boundary stays (done={done}, slow={slow})",
              end == "over" and m.system() == BAD and m.activations == 0, (done, slow, end, m.system(), m.activations, SAID[-4:]))
    # Second apply during an existing trial (seen earlier than new key_since) with a 13 s switch must still honor the full 39 s window.
    m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["old"]], OTHER: [KEYS["new"]]})
    m.until = m.now + 1000
    m.enter()
    trial_of(m, BAD)
    m.slow = True
    m.watch(25)
    m.until = m.now + 1000
    m.begin(OTHER)
    start = g.load()["since"]
    lock = open(g.SWITCH_LOCK, "r+")
    g.fcntl.flock(lock, g.fcntl.LOCK_EX)
    m.live(f"{BAD}\n{OTHER}")
    m.events += [
        (start + 1, lambda: m.link(g.CURRENT, OTHER)),
        (start + 13, lambda: (m.switch(OTHER), lock.close())),
        (start + 13 + promise, lambda: m.enter("new")),
    ]
    end = m.watch(500)
    check("second apply with slow switch honors full promised window",
          end == "over" and m.system() == OTHER and m.activations == 0, (end, m.system(), m.activations, SAID[-4:]))


def confirmed_key_survives_adding_or_removing_other_keys():
    """A confirmed key that stays in the new system stays confirmed when other keys come or go, and suppresses the false warning."""
    sys_b, sys_b2, sys_bc, sys_c = (f"/nix/store/{n}-agos-vm" for n in ("b", "b2", "bc", "c"))
    key_c = "ssh-ed25519 " + base64.b64encode(b"third").decode()
    # 1. Rotate A -> B, confirm B, then add C (B -> B+C): B stays confirmed, no false warning, both stay.
    m = Machine(keys={GOOD: [KEYS["old"]], sys_b: [KEYS["new"]], sys_b2: [KEYS["new"]], sys_bc: [KEYS["new"], key_c], sys_c: [key_c]})
    real_named = g.named_keys
    g.named_keys = lambda system="", *_: dict.fromkeys(m.keys[system or m.system()], "owner")
    try:
        m.enter()
        trial_of(m, sys_b)
        m.events.append((m.now + 10, lambda: m.enter("new")))
        m.watch(35)
        check("B confirmed on sys_b", g.fingerprint(KEYS["new"]) in (g.load().get("confirmed") or {}), g.load().get("confirmed"))
        # 1a. Unchanged keys (B -> B2): must not print false warning.
        SAID.clear()
        m.until = m.now + 1000
        m.begin(sys_b2)
        check("unchanged confirmed key prints no warning", not any("none was used here in 7 days" in s for s in SAID), SAID)
        m.switch(sys_b2)
        # 1b. Add key C (B2 -> B+C): B stays confirmed, no warning, and B+C stays.
        SAID.clear()
        m.begin(sys_bc)
        check("B stays confirmed when C is added", g.fingerprint(KEYS["new"]) in (g.load().get("confirmed") or {}), g.load().get("confirmed"))
        check("adding C beside confirmed B prints no warning", not any("none was used here in 7 days" in s for s in SAID), SAID)
        m.switch(sys_bc)
        # 1c. Remove key C (B+C -> B): B still stays confirmed, no warning, and stays.
        SAID.clear()
        m.begin(sys_b)
        check("B stays confirmed when C is removed", g.fingerprint(KEYS["new"]) in (g.load().get("confirmed") or {}), g.load().get("confirmed"))
        check("removing C while confirmed B stays prints no warning", not any("none was used here in 7 days" in s for s in SAID), SAID)
        m.switch(sys_b)
        end = m.watch(500)
        check("confirmed B keeps changes across add/remove of C", end == "over" and m.system() == sys_b and m.activations == 0, (end, m.system(), m.activations))

        # 2. Opposite: removing confirmed B (B -> C) drops confirmation, warns, and rolls back without a login with C.
        m2 = Machine(keys={GOOD: [KEYS["old"]], sys_b: [KEYS["new"]], sys_c: [key_c]})
        g.named_keys = lambda system="", *_: dict.fromkeys(m2.keys[system or m2.system()], "owner")
        m2.enter()
        trial_of(m2, sys_b)
        m2.events.append((m2.now + 10, lambda: m2.enter("new")))
        m2.watch(35)
        SAID.clear()
        m2.until = m2.now + 1000
        m2.begin(sys_c)
        check("removing confirmed B drops confirmation", not (g.load().get("confirmed") or {}), g.load().get("confirmed"))
        check("removing confirmed B prints warning", any("none was used here in 7 days" in s for s in SAID), SAID)
        m2.switch(sys_c)
        end2 = m2.watch(500)
        check("removing confirmed B without C login rolls back", end2 == "over" and m2.system() == GOOD and m2.activations >= 1, (end2, m2.system(), m2.activations))
    finally:
        g.named_keys = real_named


def unproven_keys_require_login_and_sshd_logging_validated():
    """Without a proven login (empty/failed/truncated journal or missing fingerprint), removing any key must require login; live.py must enforce LogLevel and FingerprintHash sha256."""
    # 1. No login in journal (e.g. >7 days quiet, journal failed, or no fingerprint): removing A (leaving B) must warn and roll back.
    key_c = "ssh-ed25519 " + base64.b64encode(b"third").decode()
    m = Machine(keys={GOOD: [KEYS["old"], KEYS["wrong"]], BAD: [KEYS["wrong"]]})
    real_named = g.named_keys
    g.named_keys = lambda system="", *_: dict.fromkeys(m.keys[system or m.system()], "owner")
    try:
        SAID.clear()
        trial_of(m, BAD)
        check("removing a key with no proven logins warns", any("within 39 seconds after this change" in s for s in SAID), SAID)
        end = m.watch(500)
        check("removing a key with no proven logins rolls back", end == "over" and m.system() == GOOD and m.activations >= 1, (end, m.system(), m.activations))

        # Opposite 1a: adding key C without removing any key stays even when no key is proven.
        m_add = Machine(keys={GOOD: [KEYS["old"], KEYS["wrong"]], BAD: [KEYS["old"], KEYS["wrong"], key_c]})
        g.named_keys = lambda system="", *_: dict.fromkeys(m_add.keys[system or m_add.system()], "owner")
        SAID.clear()
        trial_of(m_add, BAD)
        check("adding a key with no proven logins does not warn", not any("within 39 seconds" in s for s in SAID), SAID)
        end_add = m_add.watch(500)
        check("adding a key with no proven logins stays", end_add == "over" and m_add.system() == BAD and m_add.activations == 0, (end_add, m_add.system(), m_add.activations))

        # Opposite 1b: login without SHA256 fingerprint proves nothing -> removing A still rolls back.
        m_nofp = Machine(keys={GOOD: [KEYS["old"], KEYS["wrong"]], BAD: [KEYS["wrong"]]})
        g.named_keys = lambda system="", *_: dict.fromkeys(m_nofp.keys[system or m_nofp.system()], "owner")
        m_nofp.logins_.append((m_nofp.time(), "", "192.0.2.9"))
        trial_of(m_nofp, BAD)
        end_nofp = m_nofp.watch(500)
        check("login without fingerprint proves nothing", end_nofp == "over" and m_nofp.system() == GOOD and m_nofp.activations >= 1, (end_nofp, m_nofp.system(), m_nofp.activations))

        # Opposite 1c: when A is proven, removing B (leaving A) stays without warning.
        m_ok = Machine(keys={GOOD: [KEYS["old"], KEYS["wrong"]], BAD: [KEYS["old"]]})
        g.named_keys = lambda system="", *_: dict.fromkeys(m_ok.keys[system or m_ok.system()], "owner")
        m_ok.enter("old")
        SAID.clear()
        trial_of(m_ok, BAD)
        check("keeping proven key A prints no warning", not any("within 39 seconds" in s for s in SAID), SAID)
        end_ok = m_ok.watch(500)
        check("keeping proven key A stays", end_ok == "over" and m_ok.system() == BAD and m_ok.activations == 0, (end_ok, m_ok.system(), m_ok.activations))
    finally:
        g.named_keys = real_named

    # 2. logins() filters for accepted logins via journalctl --grep so refused spam cannot fill 20000 lines.
    Machine()
    seen_cmds = []

    def fake_run(*cmd, **more):
        seen_cmds.append(cmd)
        if cmd[0] == "ip":
            return subprocess.CompletedProcess(cmd, 0, '[{"ifname":"eth0","addr_info":[{"local":"192.0.2.1"}]}]', "")
        return subprocess.CompletedProcess(cmd, 1, "-- cursor: c1\n", "")

    g.run = fake_run
    got_logins, got_cursor = real_logins(None)
    jcmd = next(c for c in seen_cmds if c[0] == "journalctl")
    check("journalctl filters accepted logins with --grep", any(a.startswith("--grep=") and "Accepted" in a for a in jcmd), jcmd)
    check("zero-match exit 1 still preserves cursor", got_logins == [] and got_cursor == "c1", (got_logins, got_cursor))

    # 3. live.py enforces LogLevel >= INFO and FingerprintHash sha256.
    sshd = shutil.which("sshd") or ("/usr/sbin/sshd" if os.access("/usr/sbin/sshd", os.X_OK) else None)
    check("sshd binary available", bool(sshd), sshd)
    if not sshd:
        return
    case_dir = Path(tempfile.mkdtemp(dir=root))
    host_key = case_dir / "host_ed25519"
    subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(host_key)], check=True)
    base_cfg = (
        f"HostKey {host_key}\nPort 22\nListenAddress 0.0.0.0:22\nListenAddress [::]:22\n"
        f"UsePAM yes\nPubkeyAuthentication yes\nAuthenticationMethods any\n"
        f"AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u /run/agos-guard/keys/%u\n"
    )

    def check_live(name, extra):
        d = case_dir / name
        (d / "etc/ssh").mkdir(parents=True, exist_ok=True)
        (d / "etc/ssh/sshd_config").write_text(base_cfg + extra)
        return subprocess.run(
            [sys.executable, "-IS", str(Path(__file__).parents[2] / "nix/agos/live.py"), "check", "sshd", str(d)],
            env={**os.environ, "SSHD": sshd, "LIVE_SECONDS": "10"}, capture_output=True, text=True,
        )

    for bad_name, directive, needle in (
        ("log-error", "LogLevel ERROR\n", "loglevel"),
        ("log-quiet", "LogLevel QUIET\n", "loglevel"),
        ("log-fatal", "LogLevel FATAL\n", "loglevel"),
        ("fp-md5", "FingerprintHash md5\n", "fingerprinthash"),
    ):
        res = check_live(bad_name, directive)
        check(f"live.py refuses {directive.strip()}", res.returncode != 0 and needle in res.stderr.lower(), (res.returncode, res.stderr))
    for ok_name, directive in (("log-info", "LogLevel INFO\n"), ("log-verbose", "LogLevel VERBOSE\n"), ("fp-sha256", "FingerprintHash sha256\n")):
        res = check_live(ok_name, directive)
        check(f"live.py accepts {directive.strip()}", res.returncode == 0, (res.returncode, res.stderr))


def second_apply_reports_remaining_key_time():
    """During an ongoing key lockout, a second apply must print the true remaining time and never extend the deadline."""
    for at_sec, max_left in ((38, 14), (46, 6)):
        m = Machine(keys={GOOD: [KEYS["old"]], BAD: [KEYS["wrong"]], OTHER: [KEYS["new"]]})
        real_named = g.named_keys
        g.named_keys = lambda system="", *_: dict.fromkeys(m.keys[system or m.system()], "owner")
        try:
            m.enter("old")
            trial_of(m, BAD)
            m.watch(at_sec)
            SAID.clear()
            m.until = m.now + 500
            m.begin(OTHER)
            msg = next((s for s in SAID if "seconds" in s), "")
            found = g.re.search(r"within (\d+) seconds", msg)
            left = int(found[1]) if found else 999
            check(f"at {at_sec}s prints real remaining time <= {max_left}s",
                  bool(found) and left <= max_left and "from now" in msg, (at_sec, left, msg))
            m.switch(OTHER)
            # Logging in within the reported remaining time (strictly after switch) keeps OTHER.
            m.events.append((m.now + max(0.5, left), lambda m=m: m.enter("new")))
            end = m.watch(500)
            check(f"login within reported {left}s keeps OTHER", end == "over" and m.system() == OTHER and m.activations == 0, (at_sec, left, end, m.system(), m.activations))
        finally:
            g.named_keys = real_named


def quick_second_apply_keeps_unsaved_login():
    """Applying again 1, 2, or 3 s after logging in with a new key (before the watcher saves it) must keep confirmation for keys in both systems."""
    sys_b, sys_bc, sys_c = (f"/nix/store/{n}-agos-vm" for n in ("qb", "qbc", "qc"))
    key_c = "ssh-ed25519 " + base64.b64encode(b"third").decode()
    real_named = g.named_keys
    try:
        for delay in (1, 2, 3):
            m = Machine(keys={GOOD: [KEYS["old"]], sys_b: [KEYS["new"]], sys_bc: [KEYS["new"], key_c]})
            g.named_keys = lambda system="", *_, m=m: dict.fromkeys(m.keys[system or m.system()], "owner")
            m.enter("old")
            trial_of(m, sys_b)
            m.now += 5
            m.enter("new")
            m.now += delay
            SAID.clear()
            m.until = m.now + 500
            m.begin(sys_bc)
            check(f"delay={delay}s keeps unsaved B confirmation", g.fingerprint(KEYS["new"]) in (g.load().get("confirmed") or {}), (delay, g.load().get("confirmed")))
            check(f"delay={delay}s prints no false warning", not any("none was used here in 7 days" in s for s in SAID), (delay, SAID))
            m.switch(sys_bc)
            end = m.watch(500)
            check(f"delay={delay}s stays on sys_bc", end == "over" and m.system() == sys_bc and m.activations == 0, (delay, end, m.system(), m.activations))
        # Opposite: removing B 1 s after logging in with B does NOT keep B confirmed and rolls back.
        m2 = Machine(keys={GOOD: [KEYS["old"]], sys_b: [KEYS["new"]], sys_c: [key_c]})
        g.named_keys = lambda system="", *_, m2=m2: dict.fromkeys(m2.keys[system or m2.system()], "owner")
        m2.enter("old")
        trial_of(m2, sys_b)
        m2.now += 5
        m2.enter("new")
        m2.now += 1
        m2.until = m2.now + 500
        m2.begin(sys_c)
        check("removing B does not carry unsaved B confirmation", not (g.load().get("confirmed") or {}), g.load().get("confirmed"))
        m2.switch(sys_c)
        end2 = m2.watch(500)
        check("removing B rolls back without C login", end2 == "over" and m2.system() == GOOD and m2.activations >= 1, (end2, m2.system(), m2.activations))
    finally:
        g.named_keys = real_named


def logins_forward_order_and_newest_cursor():
    """logins() must return forward order and the newest cursor, so look_now(), guess(), and --after-cursor use the latest login."""
    Machine()
    fp_old, fp_new = g.fingerprint(KEYS["old"]), g.fingerprint(KEYS["new"])
    entries = [
        (1700000100.0, "c-old", f"1700000100.000000 vm sshd-session[1]: Accepted publickey for agent from 192.0.2.10 port 50001 ssh2: ED25519 {fp_old}"),
        (1700000200.0, "c-new", f"1700000200.000000 vm sshd-session[2]: Accepted publickey for agent from 198.51.100.20 port 50002 ssh2: ED25519 {fp_new}"),
    ]

    def fake_journalctl(cmd):
        rows = list(entries)
        after = next((a.split("=", 1)[1] for a in cmd if a.startswith("--after-cursor=")), None)
        if after is not None:
            idx = next((i for i, (_, cur, _) in enumerate(rows) if cur == after), -1)
            rows = rows[idx + 1:] if idx >= 0 else rows
        since = next((a.split("=@", 1)[1] for a in cmd if a.startswith("--since=@")), None)
        if since is not None:
            rows = [r for r in rows if r[0] >= float(since)]
        pat = next((a.split("=", 1)[1] for a in cmd if a.startswith("--grep=")), None)
        if pat is not None:
            rows = [r for r in rows if g.re.search(pat, r[2].split(": ", 1)[1])]
        lines_arg = next((a.split("=", 1)[1] for a in cmd if a.startswith("--lines=")), None)
        reverse = "--reverse" in cmd or "-r" in cmd
        if lines_arg is not None and lines_arg != "all":
            if lines_arg.startswith("+"):
                rows = rows[:int(lines_arg[1:])]
            else:
                rows = rows[-int(lines_arg):]
                # man journalctl: --grep with --lines=N (without '+') implies --reverse.
                if pat is not None:
                    reverse = True
        if reverse:
            rows = list(reversed(rows))
        out = [line for _, _, line in rows]
        if "--show-cursor" in cmd:
            cur = rows[-1][1] if rows else entries[-1][1]
            out.append(f"-- cursor: {cur}")
        return subprocess.CompletedProcess(cmd, 0 if rows else 1, "\n".join(out) + ("\n" if out else ""), "")

    def fake_run(*cmd, **more):
        if cmd[0] == "journalctl":
            return fake_journalctl(cmd)
        if cmd[:3] == ("ip", "-j", "addr"):
            return subprocess.CompletedProcess(cmd, 0, json.dumps([{"ifname": "eth0", "flags": ["UP", "LOWER_UP"], "addr_info": [{"family": "inet", "local": "192.0.2.1", "scope": "global"}]}]), "")
        if cmd[:3] == ("ip", "-j", "-4") and "default" in cmd:
            return subprocess.CompletedProcess(cmd, 0, json.dumps([{"dev": "eth0", "type": "unicast", "gateway": "192.0.2.254"}]), "")
        if cmd[:3] == ("ip", "-j", "-6") and "default" in cmd:
            return subprocess.CompletedProcess(cmd, 0, "[]", "")
        if cmd[0] == "ip" and "route" in cmd:
            return subprocess.CompletedProcess(cmd, 0, "", "")
        if cmd[0] == "tc":
            return subprocess.CompletedProcess(cmd, 0, "192.0.2.1", "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    real_named, real_login_fn = g.named_keys, g.login
    seen_addrs = []
    g.logins, g.run = real_logins, fake_run
    g.login = lambda *_: 2
    g.named_keys = lambda system="", addr="": (seen_addrs.append(addr), {KEYS["old"]: "old", KEYS["new"]: "new"})[1]
    try:
        got, cur = g.logins(None)
        check("logins() returns newest entry last", len(got) == 2 and got[-1][2] == "198.51.100.20", got)
        check("logins() returns cursor of newest entry", cur == "c-new", cur)
        again, cur2 = g.logins(cur)
        check("follow-up logins(cursor) does not replay newer entry", again == [] and cur2 == "c-new", (again, cur2))

        seen_addrs.clear()
        ways = g.look_now(None, None)
        check("look_now() sets ways['client'] to newer address", ways["client"] == "198.51.100.20", ways["client"])
        check("look_now() passes newer address to named_keys()", seen_addrs == ["198.51.100.20"], seen_addrs)

        seen_addrs.clear()
        g.guess()
        check("guess() passes newer address to named_keys()", seen_addrs == ["198.51.100.20"], seen_addrs)
    finally:
        g.named_keys, g.login = real_named, real_login_fn


def begin_reads_logins_only_since_keyed():
    """On a second apply/undo during a trial, begin() must bound journalctl with --since=@SECONDS (rounded down) and within(1)."""
    sys_b, sys_bc = (f"/nix/store/{n}-agos-vm" for n in ("sb", "sbc"))
    key_c = "ssh-ed25519 " + base64.b64encode(b"third").decode()
    m = Machine(keys={GOOD: [KEYS["old"]], sys_b: [KEYS["new"]], sys_bc: [KEYS["new"], key_c]})
    real_named = g.named_keys
    g.named_keys = lambda system="", *_: dict.fromkeys(m.keys[system or m.system()], "owner")
    try:
        m.enter("old")
        trial_of(m, sys_b)
        since_key = int(m.time()) + 0.7
        os.utime(g.CURRENT, (since_key, since_key), follow_symlinks=False)
        fp_new = g.fingerprint(KEYS["new"])
        login_at = since_key + 0.2
        jline = f"{login_at:.6f} vm sshd-session[3]: Accepted publickey for agent from 198.51.100.20 port 50003 ssh2: ED25519 {fp_new}\n-- cursor: c3\n"
        jcmds, jbounds = [], []

        def fake_run(*cmd, **more):
            if cmd[0] == "journalctl":
                jcmds.append(cmd)
                jbounds.append(g.allowed(6))
                since = next((a.split("=@", 1)[1] for a in cmd if a.startswith("--since=@")), None)
                out = jline if since is None or login_at >= float(since) else "-- cursor: c3\n"
                return subprocess.CompletedProcess(cmd, 0, out, "")
            if cmd[:3] == ("ip", "-j", "addr"):
                return subprocess.CompletedProcess(cmd, 0, json.dumps([{"ifname": "eth0", "addr_info": [{"local": "192.0.2.1"}]}]), "")
            return Machine.run(m, *cmd, **more)

        g.logins, g.run = real_logins, fake_run
        m.until = m.now + 500
        m.begin(sys_bc)
        check("begin() called journalctl once", len(jcmds) == 1, jcmds)
        if jcmds:
            want_since = f"--since=@{int(since_key)}"
            check("begin() passes --since=@SECONDS rounded down instead of --since=-7d",
                  want_since in jcmds[0] and "--since=-7d" not in jcmds[0], jcmds[0])
            check("begin() keeps within(1) bound on journalctl", jbounds[0] <= 1.0, jbounds[0])
        check("login in the same integer second after since_key still confirms key",
              fp_new in (g.load().get("confirmed") or {}), g.load().get("confirmed"))

        # Unchanged already-proven key (no peers): undo/second apply must skip journalctl completely.
        m2 = Machine(keys={GOOD: [KEYS["old"]], sys_b: [KEYS["old"]]})
        g.named_keys = lambda system="", *_: dict.fromkeys(m2.keys[system or m2.system()], "owner")
        m2.enter("old")
        trial_of(m2, sys_b)
        jcmds2 = []
        g.logins = real_logins
        g.run = lambda *c, **k: (jcmds2.append(c), subprocess.CompletedProcess(c, 0, "-- cursor: c0\n", ""))[1] if c[0] == "journalctl" else Machine.run(m2, *c, **k)
        m2.until = m2.now + 500
        m2.begin(GOOD, "undo")
        check("undo with already-proven unchanged key skips journalctl", jcmds2 == [], jcmds2)

        # Narrowed from= on a previously proven key is a distinct key string and must still check journalctl.
        wide = f'from="192.0.2.0/24" {KEYS["old"]}'
        narrow = f'from="192.0.2.9" {KEYS["old"]}'
        m3 = Machine(keys={GOOD: [wide], sys_b: [narrow], sys_bc: [narrow, key_c]})
        g.named_keys = lambda system="", *_: dict.fromkeys(m3.keys[system or m3.system()], "owner")
        m3.enter("old")
        trial_of(m3, sys_b)
        jcmds3 = []
        g.logins = real_logins
        g.run = lambda *c, **k: (
            (jcmds3.append(c), subprocess.CompletedProcess(c, 0, "-- cursor: c0\n", ""))[1] if c[0] == "journalctl"
            else subprocess.CompletedProcess(c, 0, json.dumps([{"ifname": "eth0", "addr_info": [{"local": "192.0.2.1"}]}]), "") if c[:3] == ("ip", "-j", "addr")
            else Machine.run(m3, *c, **k)
        )
        m3.until = m3.now + 500
        m3.begin(sys_bc)
        check("narrowed from= on proven key still checks journalctl", len(jcmds3) == 1, jcmds3)
    finally:
        g.named_keys = real_named


TESTS = (every_decision, each_bad_state_ends, slowest, slow_way_back, router_takes_the_link, keys_of_a_fleet, not_measured, parts_of_a_look, a_login_proves_its_moment, only_a_key_that_was_used, who_has_the_lock, the_lock_is_number_9, who_came_while_it_waited,
         old_system_comes_back, restart_helps, never_restarts_for_ever, good_change_stays, cut_off, installer_decides,
         no_change_without_a_watcher, system_outside_the_store, evidence_is_of_this_switch, nobody_stays_blocked, sshd_starts_again_only_after_a_lockout, ssh_is_off_on_purpose, card_gets_its_seconds, who_came_long_ago, who_came_from_outside, quiet_while_it_switches, menu_of_the_boot_loader, look_has_an_end,
         always_with_the_lock, changes_go_back_together, who_can_log_in, other_machine_brings_the_number, firewall, interrupted_publication, older_guard, interrupted_look, nothing_stays_when_it_ends, accepted_trial_does_not_come_back, restricted_keys_do_not_count, sshd_config_cannot_bypass_guard, successive_applies_do_not_extend_lockout, repair_is_not_taken_back, watcher_restarts_on_sigterm_and_pings_watchdog, status_shows_all_changes_and_unfinished_rollback, sticky_repair_and_restart_budget, first_upgrade_from_older_release, sshd_policy_filters_owner_keys, restricted_logins_do_not_defer_rollback, shared_lock_holder_and_unlocked_fallback, confirmed_key_survives_reboot, sshd_rsa_size_strict_modes_and_revoked, peer_only_silent_is_network_fault, umask_077_preserves_readable_runtime_paths, initial_seen_matches_key_since, firewall_restores_rule_order, live_sshd_requires_guard_keys_file, silent_peer_uses_works_without_others, agent_unreadable_key_file_does_not_count, timely_key_login_never_rolls_back, confirmed_key_survives_adding_or_removing_other_keys, unproven_keys_require_login_and_sshd_logging_validated, second_apply_reports_remaining_key_time, quick_second_apply_keeps_unsaved_login, logins_forward_order_and_newest_cursor, begin_reads_logins_only_since_keyed)
if not WANTED:
    # They do not need each other.
    shutil.rmtree(root)
    running = [subprocess.Popen([sys.executable, __file__, test.__name__]) for test in TESTS]
    sys.exit(any([test.wait() for test in running]))
try:
    for test in TESTS:
        if test.__name__ in WANTED:
            began = time.time()
            test()
            print(f"{'FAIL' if failed else 'ok  '} {test.__name__} ({time.time() - began:.0f} s)", flush=True)
finally:
    shutil.rmtree(root)
sys.exit(failed > 0)
