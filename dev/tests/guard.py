"""The guard without a VM: every combination of its decision, and its service in a made-up machine with a clock of its
own, where each write, each command and the service itself fail once. dev/check runs this."""
import contextlib
import importlib.util
import itertools
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time

# No compiled files between the sources.
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("guard", Path(__file__).parents[2] / "nix/agos/guard.py")
g = importlib.util.module_from_spec(spec)
spec.loader.exec_module(g)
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
    does. "dead": nothing helps. "fail": the number of the write or command that fails."""

    def __init__(self, current=GOOD, default=GOOD, refuses=(), ours=True, sticky=False, dead=False, fail=None, how="error", full=False):
        Machine.last = self
        self.folder = Path(tempfile.mkdtemp(dir=root))
        self.refuses, self.ours, self.sticky, self.dead, self.full = set(refuses), ours, sticky, dead, full
        self.fail, self.how, self.calls = fail, how, 0
        self.now, self.restarts, self.boots, self.lost_at, self.back_at, self.activations = 1000.0, 0, 0, None, None, 0
        self.stuck = sticky
        f = self.folder
        g.HOME, g.RUN, g.ROOTS = f / "home", f / "run", f / "roots"
        g.STATE, g.REASON, g.RESERVE, g.TOOLS = (g.HOME / n for n in ("trial.json", "went-back", "reserve", "tools"))
        g.LOCKS, g.COPY, g.SEEN, g.FIRST, g.NONCE, g.WAYS = (g.RUN / n for n in ("locks", "trial.json", "seen", "first", "nonce", "ways.json"))
        g.SWITCH_LOCK, g.CURRENT, g.DEFAULT, g.LIVE = f / "switch.lock", f / "current", f / "default", f / "live"
        g.INSTALLER, g.BOOT, g.FAILED_RELEASE, g.RESERVED = f / "confirm", f / "boot", f / "failed-release", 4096
        g.GRUB, g.LOADER = f / "grub.cfg", f / "loader"
        g.GRUB.write_text(f"linux /kernel init={g.DEFAULT}/init\nlinux /kernel init={OTHER}/init\n")
        self.at_look, self.logins = None, []
        os.environ["AGOS_ACTIVATE"] = "/nix/store/tools-agos-activate/bin/agos-activate"
        sys.argv = ["/nix/store/tools-agos-guard/bin/agos-guard"]
        g.uptime, g.run, g.look, g.logged_in = lambda: self.now, self.run, self.look, self.logged_in
        g.time, g.SYSRQ = self, Sysrq()
        g.write, g.nap = self.write, self.nap
        g.end_at = None
        self.link(g.CURRENT, current)
        self.link(g.DEFAULT, default)
        g.BOOT.write_text("0")
        g.folders()

    def link(self, path, to):
        with contextlib.suppress(FileNotFoundError):
            path.unlink()
        path.symlink_to(to)

    def system(self):
        return os.path.realpath(g.CURRENT)

    def lets_in(self):
        return not self.dead and self.system() not in self.refuses and not (self.stuck and self.lost_at)

    def sleep(self, seconds):
        self.now += seconds
        if self.lets_in():
            if self.lost_at and self.back_at is None:
                self.back_at = self.now
        elif self.lost_at is None:
            self.lost_at = self.now
        if self.now > self.until:
            raise Late

    def time(self):
        return time.time()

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
        if self.fault() or self.full and g.HOME in path.parents:
            raise OSError("no space left")
        real_write(path, text, mode)

    def run(self, *command, seconds=6, **more):
        bad = self.fault()
        self.sleep(0.1)
        if command[0].endswith("agos-activate"):
            self.activations += 1
            check("the space is free before the switch", not g.RESERVE.exists())
            self.sleep(4)
            if not bad:
                self.link(g.CURRENT, command[2])
                self.link(g.DEFAULT, command[2])
                g.LIVE.write_text(command[2])
                g.GRUB.write_text(f"init={g.DEFAULT}/init\n")
        if command[:2] == ("systemctl", "reboot") and not bad:
            raise Restart
        return subprocess.CompletedProcess(command, int(bad), "", "it failed" if bad else "")

    def ways(self, can):
        level = 2 if can else 0
        return {"at": self.now, "boot": g.read(g.BOOT), "system": self.system(), "others": {}, "routers": [["eth0", "router"]], "keys": ["key"], "knows": True,
                "own": level if self.ours else 2, "cards": {"eth0": {"up": True, "carrier": True, "addresses": {"4": "a"}, "logins": {"4": level if self.ours else 2}}}}

    def look(self, before=None):
        now = self.seen_before(before)
        self.sleep(3)
        if self.at_look:
            self.at_look()
            return now
        now = self.ways(self.lets_in())
        if not self.lets_in() and not self.ours:
            now["routers"] = []
        return now

    def logged_in(self, cursor, after):
        """Each login is in the journal once."""
        new = self.logins[cursor or 0:]
        return any(at > after for at in new), len(self.logins)

    def seen_before(self, before):
        """A login that began now, and ends after a switch."""
        return self.ways(self.lets_in())

    def begin(self, new, by="apply"):
        g.begin(new, by)

    def switch(self, new, default=None):
        self.link(g.CURRENT, new)
        self.link(g.DEFAULT, default or new)
        g.LIVE.write_text(new)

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
        self.link(g.CURRENT, os.path.realpath(g.DEFAULT))
        g.LIVE.unlink(missing_ok=True)
        self.now += 30


real_write, real_look, real_run, real_logged_in = g.write, g.look, g.run, g.logged_in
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
    for home, by, wrong, ours, there, free, restarted in itertools.product((True, False), ("apply", "undo", "guard"), ("no login", None), *[(True, False)] * 4):
        for lost, age, whole, tried, repaired in itertools.product((0, 10, 24, 30, 55, 59, 90, 400), (0, 30, 299, 300, 600), (0, 29, 30), (None, 0, 6, 299, 300), (None, 0, 30)):
            at = 1000.0
            t = {"want": GOOD if home else BAD, "good": GOOD, "by": by, "since": at - age, "ours": 30, "network": 65, "boot": "b", "restarted": "a" if restarted else "b" if home else ""}
            args = (t, wrong, ours, there, free, at, at if not wrong else at - lost, at - whole, 0 if tried is None else at - tried, 0 if repaired is None else at - repaired)
            step = g.decide(*args)
            answers.add(step)
            case = (step, home, by, wrong, ours, there, free, restarted, lost, age, whole, tried, repaired)
            limit = 24 if ours else 59
            if step == "end":
                check("ends only when it is there", not wrong and there and free and (home or age >= 300), case)
            if step == "back":
                check("goes back only from a change", not home and (wrong and lost >= limit or not wrong and not there), case)
            if step == "restart":
                check("restarts once, and only the old system", home and wrong and not restarted and lost >= 45, case)
            if step == "repair":
                check("repairs only the old system", home and wrong and there, case)
            if wrong and not home and lost >= limit:
                check("no login: back", step == "back", case)
            if wrong and home and not there and free and tried is None:
                check("an undo that was cut off goes on at once", step == "go", case)
            if step == "repair":
                check("a card that was just turned on has 6 s to connect", tried is None or tried >= 6, case)
            if wrong and home and by == "guard":
                check("always does something for the old system", step != "wait" or tried in (0,) or repaired in (0,), case)
            if not wrong and not there and free and whole >= 30 and tried is None:
                check("a switch that was cut off ends", step == ("go" if home or by == "undo" else "back"), case)
            if not wrong and not there and not free and not home and age >= 600:
                check("a switch that hangs ends", step == "back", case)
    check("every answer happens", answers == {"end", "wait", "back", "go", "repair", "restart"}, answers)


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
    m = Machine(refuses=[GOOD])
    m.refuses = set()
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
    # Somebody who came from outside, before the switch and after it. The journal has both when the next look begins.
    for age, stays in ((5, True), (-1, False)):
        m = Machine()
        trial_of(m, BAD)
        m.until = m.now + 1000

        def undo():
            m.refuses = {GOOD}
            m.begin(GOOD, "undo")
            m.switch(GOOD)
            m.logins.append(time.time() - age)
            m.at_look = None

        def at_the_end(cursor, after, m=m):
            # Not the first one, which only looks where the journal ends.
            end = time.time() + 5
            while cursor is not None and m.at_look and time.time() < end:
                time.sleep(0.001)
            return m.logged_in(cursor, after)

        m.at_look, g.logged_in = undo, at_the_end
        m.watch(20)
        # Who came after it ends the trial at the next look, because that one counts.
        check("only who came after the switch counts", g.STATE.exists() == stays, (age, SAID[-4:]))


def nobody_stays_blocked():
    """sshd blocks who tried in vain."""
    m = Machine(refuses=[BAD])
    real, ran = m.run, []
    g.run = lambda *c, **k: ran.append((m.system(), c)) or (subprocess.CompletedProcess(c, 0, "sshd.service loaded active running\n", "") if c[:2] == ("systemctl", "list-units") else real(*c, **k))
    trial_of(m, BAD)
    m.watch(1000)
    check("sshd starts again in the old system", (GOOD, ("systemctl", "restart", "sshd.service")) in ran, [c for _, c in ran if c[0] == "systemctl"])


def who_came_long_ago():
    """The service was killed while nobody can log in, and its journal has somebody from before that."""
    m = Machine(refuses=[BAD])
    trial_of(m, BAD)
    os.utime(g.LIVE, (0, 0))
    os.utime(g.CURRENT, (0, 0), follow_symlinks=False)
    m.logins.append(time.time() - 1)
    real_write(g.SEEN, str(m.now - 20))
    m.watch(1000)
    check("that does not count again", m.system() == GOOD and m.back_at - m.lost_at <= 20, (m.system(), m.back_at - m.lost_at))


def who_came_from_outside():
    Machine()
    g.logged_in = real_logged_in
    said = []
    g.run = lambda *c, **k: subprocess.CompletedProcess(c, 0, said[0] if c[0] == "journalctl" else json.dumps([{"ifname": "eth0", "addr_info": [{"local": "192.0.2.1"}]}]), "")
    line = "{} vm sshd-session[7]: Accepted publickey for agent from {} port 5 ssh2: ED25519 x\n-- cursor: s=1;i=2\n"
    for at, who, want in ((100.5, "192.0.2.9", True), (99.5, "192.0.2.9", False), (100.5, "192.0.2.1", False), (100.5, g.THERE, False), (100.5, "2001:db8::9", True)):
        said[:] = [line.format(f"{at:.6f}", who)]
        check("a login", g.logged_in("c", 100.0) == (want, "s=1;i=2"), (at, who, g.logged_in("c", 100.0)))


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
    g.GRUB.write_text(f"init={GOOD}/init\n")
    check("by its own path is good too", g.arrived(GOOD))
    g.GRUB.unlink()
    (g.LOADER / "entries").mkdir(parents=True)
    (g.LOADER / "loader.conf").write_text("timeout 5\npreferred nixos-abc.conf\ndefault nixos-*\n")
    (g.LOADER / "entries/nixos-abc+2-1.conf").write_text(f"options init={BAD}/init quiet\n")
    check("also with UEFI", not g.arrived(GOOD))
    (g.LOADER / "entries/nixos-abc+2-1.conf").write_text(f"options init={g.DEFAULT}/init quiet\n")
    check("and there it can be right", g.arrived(GOOD))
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
        m.now += timeout
        raise subprocess.TimeoutExpired(command, timeout)

    real, g.subprocess.run = g.subprocess.run, hangs
    g.CURRENT.with_name("sshd").touch()
    try:
        ways = g.look()
    finally:
        g.subprocess.run = real
    check("the look ends", m.now - start <= 25, m.now - start)
    check("and nobody could log in", not g.works(ways), ways)


def keys_belong_to_a_system():
    m = Machine()
    of = {GOOD: ["old"], BAD: ["new"], OTHER: ["new"]}
    real = m.ways
    m.ways = lambda can: {**real(can), "keys": of[m.system()]}
    m.until = m.now + 1000
    trial_of(m, BAD)
    # Only once, and at once.
    m.logins.append(time.time() + 1)
    m.watch(60)
    check("somebody has the new key", m.system() == BAD and not m.activations, SAID[-3:])
    m.refuses = {OTHER}
    m.until = m.now + 1000
    m.begin(OTHER)
    m.switch(OTHER)
    SAID.clear()
    end = m.watch(1000)
    check("the old key works in the old system", m.system() == GOOD and end == "over" and not any("Repairing" in s for s in SAID) and not m.restarts, SAID[-5:])


def always_with_the_lock():
    """Nobody can switch while it repairs or restarts. Who never ends the switch gets ended."""
    seen = []
    m = Machine(refuses=[BAD], dead=True)
    m.dead = False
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


def no_restart_while_somebody_can_log_in():
    """The switch was cut off, and who has its lock cannot be ended. That alone is no reason to restart."""
    m = Machine()
    trial_of(m, BAD, default=GOOD)
    real, g.take_switch_lock = g.take_switch_lock, lambda seconds: None
    try:
        m.watch(400)
    finally:
        g.take_switch_lock = real
    check("no restart", m.restarts == 0, m.restarts)
    m = Machine(refuses=[BAD])
    trial_of(m, BAD, default=GOOD)
    g.take_switch_lock = lambda seconds: None
    try:
        m.watch(400)
    finally:
        g.take_switch_lock = real
    check("but when nobody can, one", m.restarts == 1 and m.system() == GOOD, (m.restarts, m.system()))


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
    m = Machine(refuses=[BAD])
    trial_of(m, BAD)
    g.INSTALLER.write_text("")
    m.fail = None
    looks = m.calls
    check("nothing happens during an install", m.watch(900) == "goes on" and m.system() == BAD and m.activations == 0, m.system())
    check("not even a look", not any("nobody can" in s for s in SAID[-3:]) or m.calls - looks < 2000, m.calls)
    g.INSTALLER.unlink()
    start = m.now
    m.lost_at = None
    m.watch(1000)
    check("then the clock starts new", m.system() == GOOD and 20 <= m.back_at - start <= 90, (m.system(), m.back_at))
    # Somebody repairs the config meanwhile, and the installer can be done in the middle of that.
    m = Machine(refuses=[BAD])
    g.INSTALLER.write_text("")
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
    ways = lambda cards, own=2, others=None, routers=(), keys=("k",), knows=True: {
        "cards": cards, "own": own, "others": others or {}, "routers": list(routers), "keys": list(keys), "knows": knows}
    wrong, silent, fine = "wrong", "silent", None
    for name, before, now, want in (
        ("all works", ways({"a": card(2)}), ways({"a": card(2)}), fine),
        ("the address of the card is closed", ways({"a": card(2)}), ways({"a": card(0)}), wrong),
        ("only IPv6, and that is closed", ways({"a": card(six=2)}), ways({"a": card(six=0)}), wrong),
        ("IPv6 is closed, and IPv4 works", ways({"a": card(2, 2)}), ways({"a": card(2, 0)}), wrong),
        ("the router gives no IPv6 any more", ways({"a": card(2, 2)}), ways({"a": card(2)}), fine),
        ("IPv4 is gone", ways({"a": card(2, 2)}), ways({"a": card(six=2)}), silent),
        ("a card without a cable does not answer for another", ways({"a": card(2), "b": card(2, carrier=False)}), ways({"a": card(0), "b": card(2, carrier=False)}), wrong),
        ("one of two cards loses its cable", ways({"a": card(2), "b": card(2)}), ways({"a": card(2, carrier=False), "b": card(2)}), fine),
        ("one of two cards refuses", ways({"a": card(2), "b": card(2)}), ways({"a": card(0), "b": card(2)}), wrong),
        ("no cable any more", ways({"a": card(2)}), ways({"a": card(2, carrier=False)}), silent),
        ("the card is off", ways({"a": card(2)}), ways({"a": card(2, up=False)}), wrong),
        ("a new card does not count", ways({"a": card(2)}), ways({"a": card(2), "b": card(0)}), fine),
        ("alone, without a network", ways({}), ways({}), fine),
        ("alone, and SSH stops", ways({}), ways({}, own=0), wrong),
        ("only asks for a key", ways({"a": card(2)}), ways({"a": card(1)}, own=1), wrong),
        ("an older release only asks for a key", ways({"a": card(2)}), ways({"a": card(1)}, own=1, knows=False), fine),
        ("the router is away", ways({"a": card(2)}, routers=["r"]), ways({"a": card(2)}), silent),
        ("another machine can", ways({"a": card(2)}, others={"b": []}), ways({"a": card(0)}, others={"b": (True, [])}), fine),
        ("another machine is there and cannot", ways({"a": card(2)}, others={"b": []}), ways({"a": card(2)}, others={"b": (False, [])}), wrong),
        ("another machine is off", ways({"a": card(2)}, others={"b": []}), ways({"a": card(2)}, others={"b": (None, [])}), fine),
        ("one is off, and one cannot", ways({"a": card(2)}, others={"b": [], "c": []}), ways({"a": card(2)}, others={"b": (None, []), "c": (False, [])}), wrong),
        ("the IPv6 address that worked is gone, and IPv4 never worked", ways({"a": card(0, 2)}), ways({"a": card(0)}), silent),
        ("all keys are new", ways({"a": card(2)}), ways({"a": card(2)}, keys=["new"]), silent),
        ("one key is new", ways({"a": card(2)}, keys=["k", "l"]), ways({"a": card(2)}, keys=["l", "new"]), fine),
    ):
        why, ours = g.judge(before, now)
        got = fine if not why else wrong if ours else silent
        check(name, got == want, (got, why))


def other_machine_brings_the_number():
    Machine()
    real_write(g.NONCE, "number")
    for said, status, want in (("asked\ngot number\n", 0, True), ("asked\ngot number\n", 255, False), ("asked\nyes\ngot \n", 0, False), ("asked\n", 124, False), ("", 255, None), ("", 124, None), ("yes", 0, None)):
        g.run = lambda *c, **k: subprocess.CompletedProcess(c, status, said, "")
        check("another machine", g.ask("b", ["a"])[0] is want, (said, status, want))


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


TESTS = (every_decision, old_system_comes_back, restart_helps, never_restarts_for_ever, good_change_stays, cut_off, installer_decides,
         no_change_without_a_watcher, system_outside_the_store, evidence_is_of_this_switch, nobody_stays_blocked, who_came_long_ago, who_came_from_outside, quiet_while_it_switches, menu_of_the_boot_loader, look_has_an_end,
         keys_belong_to_a_system, always_with_the_lock, no_restart_while_somebody_can_log_in, changes_go_back_together, who_can_log_in, other_machine_brings_the_number, firewall)
if not WANTED:
    # They do not need each other.
    shutil.rmtree(root)
    running = [subprocess.Popen([sys.executable, __file__, test.__name__]) for test in TESTS]
    sys.exit(any([test.wait() for test in running]))
try:
    for test in TESTS:
        if test.__name__ in WANTED:
            test()
            print(f"{'FAIL' if failed else 'ok  '} {test.__name__}", flush=True)
finally:
    shutil.rmtree(root)
sys.exit(failed > 0)
